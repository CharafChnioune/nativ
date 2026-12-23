import Foundation
import Network

// Knowledge for the phone app: the Mac's own libraries under `/mac/knowledge…`.
//
// Reading takes the kept key. What changes something on the Mac is signed: a new library, a file or a photo from
// the phone, and which libraries the chat that the door's engine looks at searches.
extension AmsiPhone {
    /// A source's state in the words of the Mac's own Knowledge page, whose functions are private to its file.
    static func knowledgeDetail(_ source: KnowledgeSource) -> String {
        switch source.state {
        case .pending: String(localized: "Waiting to be read")
        case .missing: String(localized: "No longer found; still searchable")
        case .ready:
            source.error == "no_speech_model"
                ? String(localized: "Pictures searchable; install a speech model to search what is said")
                : String(localized: "\(source.chunkCount) passages")
        case .failed: knowledgeReason(source.error)
        }
    }

    static func knowledgeReason(_ code: String) -> String {
        switch code {
        case "password": String(localized: "Protected with a password")
        case "empty": String(localized: "No text, speech or picture found")
        case "too_large": String(localized: "Too large")
        case "unsupported": String(localized: "This kind of file cannot be read")
        case "no_speech_model": String(localized: "Install a speech model to read audio")
        default: String(localized: "Could not be read")
        }
    }

    func knowledge(_ request: AmsiTaskServer.Request, _ parts: [String], device: String?, on connection: NWConnection) async {
        let missing = { [self] in send(["ok": false, "error": "Not found."], "404 Not Found", on: connection) }
        func refuse(_ message: String, _ status: String = "400 Bad Request") { send(["ok": false, "error": message], status, on: connection) }
        let hub = KnowledgeHub.shared
        guard let store = hub.store else { return refuse(String(localized: "Amsi Lab is not ready yet."), "503 Service Unavailable") }
        // An id from the phone is looked up among the libraries a chat can search. No path is built from it.
        let found = parts.count > 2 ? UUID(uuidString: parts[2]).flatMap { id in hub.searchable.first { $0.id == id } } : nil
        // Read once, and only where a body is used: a file makes it tens of megabytes.
        let body = request.method == "POST" ? (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]) ?? [:] : [:]

        switch (request.method, parts.count) {
        case ("GET", 2):
            // The chat the door's engine looks at: the one a phone opened last. Its own libraries can be chosen here.
            let chat = phoneChat, open = phoneChat?.currentSessionID
            let own = chat?.currentChatLibraryIDs ?? [], project = chat?.currentProjectLibraryIDs ?? []
            var rows: [[String: Any]] = []
            for library in hub.searchable {
                // Counted by the index: a library with a linked folder holds thousands of files.
                let progress = (try? await store.progress(of: library.id, textTag: "", imageTag: "")) ?? KnowledgeProgress()
                let waiting = progress.sources - progress.ready - progress.failed - progress.missing
                rows.append([
                    "id": library.id.uuidString, "name": library.name, "recordings": library.kind == .recordings,
                    "sources": progress.sources, "ready": progress.ready,
                    "state": waiting > 0 ? "indexing" : progress.failed > 0 ? "problem" : "ready",
                    "chosen": own.contains(library.id), "project": project.contains(library.id),
                ])
            }
            send(["ok": true, "libraries": rows, "chat": open?.uuidString ?? "",
                  "chatTitle": chat?.sessions.first { $0.id == open }?.title ?? ""], on: connection)

        case ("GET", 3):
            guard let found else { return missing() }
            let sources = (try? await store.sources(in: found.id)) ?? []
            // The newest first, and as many as a phone's list shows well. Where a file is on the Mac stays on the Mac.
            let rows = sources.suffix(500).reversed().map { source -> [String: String] in
                ["name": source.title, "kind": source.kind.rawValue, "detail": Self.knowledgeDetail(source),
                 "state": source.state == .pending ? "waiting" : source.state == .failed ? "problem" : "ready"]
            }
            send(["ok": true, "name": found.name, "count": sources.count, "sources": rows], on: connection)

        case ("POST", 2):
            guard let name = (body["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name.count <= 200 else {
                return refuse(#"Send {"name": "…"}."#)
            }
            guard let id = await hub.createLibrary(named: name) else {
                return refuse(String(localized: "The Mac could not make this library."), "507 Insufficient Storage")
            }
            send(["ok": true, "id": id.uuidString], on: connection)

        case ("POST", 3) where parts[2] == "choose":
            guard let library = (body["library"] as? String).flatMap({ UUID(uuidString: $0) }), hub.searchable.contains(where: { $0.id == library }),
                  let on = body["on"] as? Bool else { return missing() }
            // The phone names the chat it showed: a choice counts for the chat the owner saw.
            guard let chat = phoneChat, let open = chat.currentSessionID, body["chat"] as? String == open.uuidString else {
                return refuse(String(localized: "Another chat is open now. Look at the list again."), "409 Conflict")
            }
            let others = chat.currentChatLibraryIDs.filter { $0 != library }
            let wanted = on ? others + [library] : others
            chat.setKnowledgeLibraries(wanted)
            // It says nothing when it does not save: a chat that a window of the Mac holds, for one.
            guard chat.currentChatLibraryIDs == wanted else {
                return refuse(String(localized: "This chat is busy in a window on the Mac. Stop it there, or wait."), "409 Conflict")
            }
            send(["ok": true], on: connection)

        case ("POST", 4) where parts[3] == "add":
            // The recordings fill themselves: only the owner's own libraries take a file.
            guard let found, found.kind == .library else { return missing() }
            guard let data = (body["data"] as? String).flatMap({ Data(base64Encoded: $0) }), !data.isEmpty else {
                return refuse("Send the file as base64.")
            }
            // One request to the door holds 32 MB, and base64 makes a file a third larger.
            guard data.count <= 20_000_000 else {
                return refuse(String(localized: "A file from the phone holds 20 MB at most."), "413 Content Too Large")
            }
            // The name is the phone's word: only its last part, and no dot in front.
            let said = URL(fileURLWithPath: body["name"] as? String ?? "file").lastPathComponent
            let whole = String(said.drop { $0 == "." || $0 == "/" }) as NSString
            // A long name is cut in its first part, so the ending that says what the file is stays, and by bytes:
            // a file name holds 255 of them.
            var stem = String(whole.deletingPathExtension.prefix(120))
            while stem.utf8.count > 200 { stem.removeLast() }
            let ending = whole.pathExtension.count <= 16 ? whole.pathExtension : ""
            let name = ending.isEmpty ? stem : stem + "." + ending
            // The index links a file and does not copy it, so the file stays on the Mac: in the library's own folder,
            // which goes when the library is deleted. Each in a folder of its own: two photos may carry one name.
            // shortcut: a source removed on the Mac leaves its file here until the library goes; remove it with the source when that adds up.
            let folder = store.mediaDirectory(for: found.id).deletingLastPathComponent()
                .appendingPathComponent("phone", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
            let place = folder.appendingPathComponent(name.isEmpty ? "file" : name)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: place, options: .atomic)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                return refuse(error.localizedDescription, "507 Insufficient Storage")
            }
            // The hub's own door for files: it records the file and reads it in the background.
            _ = await hub.add([place], to: found.id)
            // The hub says nothing when the index refused: the file is in when the library knows it, under the hub's name for it.
            guard (try? await store.source(place.standardizedFileURL.path, in: found.id)) != nil else {
                try? FileManager.default.removeItem(at: folder)
                return refuse(String(localized: "The Mac could not add this file to the library."), "500 Internal Server Error")
            }
            send(["ok": true], on: connection)

        case ("DELETE", 3):
            // The owner's own libraries only. The hub deletes the index; the files a phone put in the library's folder go
            // with it, the files that were linked on the Mac stay where they are.
            guard let found, found.kind == .library else { return missing() }
            await hub.deleteLibrary(found.id)
            // The hub keeps a failure to itself: the answer is what the list says now.
            let gone = hub.collection(found.id) == nil
            send(["ok": gone], gone ? "200 OK" : "500 Internal Server Error", on: connection)

        default:
            missing()
        }
    }
}
