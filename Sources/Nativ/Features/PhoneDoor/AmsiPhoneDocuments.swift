import Foundation
import Network

/// The Documents page of the phone app: the owner's templates, the documents made from them, and a document that
/// the agents fill from the owner's words. The file itself goes out in `document(_:on:)`.
///
/// Reading takes the device's key. Making a document and adding words to one act on the Mac, so the phone signs
/// them: the door checks that before it comes here.
extension AmsiPhone {
    func documents(_ request: AmsiTaskServer.Request, _ parts: [String], device: String?, on connection: NWConnection) async {
        let missing = { [self] in send(["ok": false, "error": "Not found."], "404 Not Found", on: connection) }
        let store = DocumentStudioStore.shared
        let found = parts.count > 2 ? UUID(uuidString: parts[2]).flatMap { id in store.library.documents.first { $0.id == id } } : nil
        // The same choice as the Mac's own "New document": the owner's templates, and the questionnaire that is built in.
        let offered: [DocumentTemplate] = store.library.templates + [.questionnaire]

        /// The phone's words for the Writer, or nil when there are none or more than one message holds.
        func words() -> String? {
            guard let text = (AmsiPhone.field("text", request) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, text.count <= 100_000, text.utf8.count <= 400_000 else { return nil }
            return text
        }
        let refused = { [self] in
            send(["ok": false, "error": String(localized: "Give your words for the document: 100,000 characters at most.")], "400 Bad Request", on: connection)
        }
        /// Gives words to the Writer with the store's own `send`. That one writes to the document that is open on
        /// the Mac: the phone's one for the length of this call, then the owner's own again, so the Mac's window
        /// stays where it was.
        func write(_ text: String, in id: UUID) {
            let shown = store.selectedID
            store.selectedID = id
            // What the store says from here on is about what happened from here on: see `documentState`.
            store.errorMessage = nil
            store.send(text)
            store.selectedID = shown
        }

        switch (request.method, parts.count) {
        case ("GET", 2):
            let templates = offered.map {
                ["id": $0.id.uuidString, "name": $0.name, "format": $0.format.rawValue, "about": DocumentStudioView.summary(of: $0)]
            }
            let rows = store.library.documents.prefix(300).map { Self.documentRow($0, in: store) }
            send(["ok": true, "templates": templates, "documents": rows], on: connection)

        case ("GET", 3):
            guard let found else { return missing() }
            var answer = Self.documentRow(found, in: store)
            // In the words of the Mac's own page: which agent works, and how far its reply is.
            var activity = ""
            if store.busyDocument == found.id, let role = store.busy {
                activity = DocumentWorkspaceView.activity(of: role)
                if store.tokens > 0 { activity += " · " + String(localized: "\(store.tokens.formatted()) tokens") }
            }
            answer["ok"] = true
            answer["activity"] = activity
            answer["answer"] = found.messages.last(where: { $0.role == .assistant })?.text ?? ""
            answer["questions"] = found.questions.map { $0.text }
            answer["problem"] = answer["state"] as? String == "problem"
                ? store.errorMessage ?? String(localized: "This document was not filled in. Send your words again.") : ""
            send(answer, on: connection)

        case ("POST", 2):
            guard let template = (Self.field("template", request) as? String).flatMap({ UUID(uuidString: $0) }) else { return missing() }
            guard let text = words() else { return refused() }
            let name = offered.first(where: { $0.id == template })?.name ?? ""
            let asked = (Self.field("title", request) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                // The library's own function, which the store's `createDocument` calls: that one tells a failure in an
                // alert on the Mac, and the phone would not hear of it. Without a title the template's name and the day:
                // the file is named after it.
                let made = try store.library.createDocument(
                    templateID: template, title: asked.isEmpty ? "\(name) \(Date().formatted(date: .abbreviated, time: .omitted))" : asked)
                write(text, in: made.id)
                send(["ok": true, "id": made.id.uuidString], on: connection)
            } catch {
                send(["ok": false, "error": error.localizedDescription], "409 Conflict", on: connection)
            }

        case ("POST", 3):
            // More words for a document that is there: an answer to the Writer's questions, or a change.
            guard let found else { return missing() }
            guard let text = words() else { return refused() }
            write(text, in: found.id)
            send(["ok": true], on: connection)

        case ("DELETE", 3):
            guard let found else { return missing() }
            // The Mac's own "Delete document" stops the Writer, for every document that waits, and a recording that
            // the document listens to. A phone does neither: it waits until the Mac is done with the document.
            guard store.busyDocument != found.id, store.listening?.document != found.id else {
                return send(["ok": false, "error": String(localized: "The Mac is still working on this document.")], "409 Conflict", on: connection)
            }
            store.deleteDocument(found.id)
            send(["ok": true], on: connection)

        default: missing()
        }
    }

    /// A document as the phone's list shows it.
    static func documentRow(_ draft: DocumentDraft, in store: DocumentStudioStore) -> [String: Any] {
        ["id": draft.id.uuidString, "title": draft.title, "template": draft.templateName, "format": draft.format.rawValue,
         "date": draft.updatedAt.ISO8601Format(),
         "state": documentState(draft, busy: store.busyDocument, listening: store.listening?.document)]
    }

    /// A document's state for the phone. `filling`: an agent works on it, the Mac listens for it, or typed words wait
    /// for the Writer. `problem`: typed words got no answer and nothing works any more (the model failed, someone
    /// pressed Stop, or the app was closed). Else `ready`.
    // shortcut: the store's queue is private and it keeps one problem text for all documents, so a document that failed reads as "filling" while another one is being written; give the store a state for each document when that confuses.
    nonisolated static func documentState(_ draft: DocumentDraft, busy: UUID?, listening: UUID?) -> String {
        if busy == draft.id || listening == draft.id { return "filling" }
        // The Writer answers every typed message. What was heard in a meeting is written without an answer.
        guard let last = draft.messages.last(where: { $0.role != .activity }), last.role == .user, last.heard != true else { return "ready" }
        return busy == nil ? "problem" : "filling"
    }
}
