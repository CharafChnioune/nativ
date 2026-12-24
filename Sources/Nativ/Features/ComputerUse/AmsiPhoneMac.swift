import Foundation
import NativServerKit
import Network

// What Amsi Lab keeps and does on this Mac, for the phone app: routes under `/mac/…`.
//
// Reading takes the app's kept key, and so does a chat turn without tools: that is what a program on this Mac can
// do already, with the files and the model server. What acts on the Mac takes the phone's signature, which holds
// for one run of Amsi Lab: a turn that may use tools, a yes to a tool's question, a download.
extension AmsiPhone {
    /// True for the routes under `/mac/…` that the kept key opens. Every other one must be signed.
    nonisolated static func macOpen(_ method: String, _ path: String) -> Bool {
        let parts = path.split(separator: "/")
        // Reading, under the names that exist. A name that comes later is signed until this list says otherwise.
        if method == "GET" {
            return parts.count > 1 && ["chats", "models", "voice", "recordings", "documents", "routines", "teams", "files", "knowledge", "status"].contains(parts[1])
        }
        guard method == "POST" else { return false }
        // A new chat, a turn (it runs without tools when the phone did not sign it), Stop, and the model menu.
        return path == "/mac/chats" || path == "/mac/models/choose"
            || (parts.count == 4 && parts[1] == "chats" && ["send", "stop"].contains(parts[3]))
    }

    /// True when a turn may give the model the Mac's tools: the phone signed it, and the model takes tools.
    nonisolated static func offersTools(signed: Bool, to model: LocalModel) -> Bool { signed && model.capabilities.contains(.tools) }

    /// The door's own chat engine. It shares the app's stores, so open windows see what the phone does and a chat
    /// that is busy in a window stays that window's.
    private var chats: ChatViewModel? {
        if phoneChat == nil, let shared {
            let made = ControlPanelDependencies(shared: shared).chat
            made.mcpHost = shared.mcpHost
            // The phone is where this chat is looked at: Amsi's screen in a chat works only while someone watches.
            made.computerChatVisible = true
            made.presentsLocalWindows = !isLocalApp
            phoneChat = made
        }
        return phoneChat
    }

    /// True while the device that sent `request` is still paired and, for a signed request, still under the pairing
    /// that signed it. Asked again after every wait: **Disconnect** in between must stop what was on its way.
    private func holds(_ request: AmsiTaskServer.Request, device: String?, pairing: String?, signed: Bool) -> Bool {
        guard let device, appKeys.device(request.key) == device else { return false }
        return !signed || hands[device].map { $0.known && $0.pairing == pairing } == true
    }

    func mac(_ request: AmsiTaskServer.Request, device: String?, signed: Bool, on connection: NWConnection) {
        let parts = request.path.split(separator: "/").map(String.init)
        let pairing = device.flatMap { hands[$0]?.pairing }
        let gone = { [self] in send(["ok": false, "error": String(localized: "Scan the code on the Mac again.")], "401 Unauthorized", on: connection) }
        guard let model, let chat = chats else {
            return send(["ok": false, "error": String(localized: "Amsi Lab is not ready yet.")], "503 Service Unavailable", on: connection)
        }
        let missing = { [self] in send(["ok": false, "error": "Not found."], "404 Not Found", on: connection) }
        Task {
            // The chats load from disk when the engine is made.
            for _ in 0..<150 where chat.isLoadingSessions { try? await Task.sleep(for: .milliseconds(200)) }
            guard holds(request, device: device, pairing: pairing, signed: signed) else { return gone() }
            switch (request.method, parts.count > 1 ? parts[1] : "", parts.count) {
            case ("GET", "chats", 2):
                let chats = chat.sessions.filter { $0.messageCount > 0 }.sorted(by: ChatSessionSummary.recencySort).map {
                    // Busy here, or in a window of the Mac.
                    ["id": $0.id.uuidString, "title": $0.title, "updated": $0.updatedAt.timeIntervalSince1970,
                     "project": $0.projectID?.uuidString ?? "", "busy": chat.isSessionBusy($0.id) || !chat.canModifySession($0.id)] as [String: Any]
                }
                let projects = (shared?.projects.projects ?? []).sorted(by: ChatProject.sidebarSort).map { ["id": $0.id.uuidString, "name": $0.name] }
                send(["ok": true, "chats": chats, "projects": projects], on: connection)
            case ("POST", "chats", 2):
                // The engine looks at one chat. While it answers in one, it stays there.
                guard !chat.hasPendingRequests, !turning else { return busy(connection) }
                chat.createSession(projectID: (Self.field("project", request) as? String).flatMap { UUID(uuidString: $0) })
                send(["ok": true, "id": chat.currentSessionID?.uuidString ?? ""], on: connection)
            case ("GET", "chats", 3):
                guard let id = UUID(uuidString: parts[2]) else { return missing() }
                let query = URLComponents(string: "?" + request.query)?.queryItems ?? []
                // The engine goes to a chat when the phone opens it, not at every look: two devices would pull it to and fro.
                if query.contains(where: { $0.name == "open" }), chat.currentSessionID != id, !chat.hasPendingRequests, !turning { chat.selectSession(id) }
                // A chat the engine does not look at is read from its file.
                let live = chat.currentSessionID == id
                guard let messages = live ? chat.visibleMessages : ChatSessionStore().loadSession(id: id)?.messages else { return missing() }
                let asked = query.first { $0.name == "from" }?.value.flatMap { Int($0) } ?? 0
                let from = min(max(asked, 0), messages.count)
                let rows = messages[from...].map { Self.row($0, choices: chat.imageModelSelectionRequest(for: $0.id)) }
                let work = live ? chat.workState.items.map { ["id": $0.id.uuidString, "title": $0.title, "kind": $0.resolvedKind.rawValue] } : []
                // `before` names the messages the phone says it has. When it differs, the phone asks for all of them.
                send(["ok": true, "busy": chat.isSessionBusy(id) || !chat.canModifySession(id), "before": Self.before(messages.prefix(from).map(\.id)),
                      "messages": rows, "work": work,
                      "title": chat.sessions.first { $0.id == id }?.title ?? ""], on: connection)
            case ("GET", "chats", 5) where parts[3] == "work":
                guard UUID(uuidString: parts[2]) == chat.currentSessionID,
                      let item = chat.workState.items.first(where: { $0.id.uuidString == parts[4] }) else { return missing() }
                reply(Data(item.content.utf8), "text/plain; charset=utf-8", on: connection)
            case ("GET", "chats", 6) where parts[3] == "file":
                await file(parts[5], of: parts[4], in: parts[2], chat: chat, on: connection)
            case ("POST", "chats", 4) where parts[3] == "send":
                guard let id = UUID(uuidString: parts[2]) else { return missing() }
                await turn(request, in: id, signed: signed, chat: chat, model: model, on: connection) { [self] in
                    holds(request, device: device, pairing: pairing, signed: signed)
                }
            case ("POST", "chats", 4) where parts[3] == "stop":
                if UUID(uuidString: parts[2]).map(chat.isSessionBusy) == true { chat.cancel() }
                send(["ok": true], on: connection)
            case ("POST", "chats", 4) where parts[3] == "answer":
                // The phone says which words it showed: a yes counts for the question the user read.
                let asked = Self.field("message", request) as? String
                guard UUID(uuidString: parts[2]) == chat.currentSessionID, let ok = Self.field("ok", request) as? Bool,
                      let message = chat.messages.first(where: { $0.id.uuidString == asked }),
                      let question = Self.question(Self.row(message, choices: chat.imageModelSelectionRequest(for: message.id))),
                      Self.field("shown", request) as? String == question else {
                    return send(["ok": false, "error": String(localized: "That question is no longer open.")], "409 Conflict", on: connection)
                }
                if message.toolStatus == .awaitingConsent {
                    ok ? chat.confirmToolConsent(message.id) : chat.denyToolConsent(message.id)
                } else if ok, let chosen = Self.field("model", request) as? String,
                          chat.imageModelSelectionRequest(for: message.id)?.installedModels.contains(where: { $0.modelID == chosen }) == true {
                    chat.selectImageModel(message.id, chosen)
                } else {
                    chat.cancelImageModelSelection(message.id)
                }
                send(["ok": true], on: connection)
            case ("POST", "chats", 4) where parts[3] == "rename":
                guard let id = UUID(uuidString: parts[2]), let title = Self.field("title", request) as? String, title.count <= 200 else { return missing() }
                chat.renameSession(id, to: title)
                send(["ok": true], on: connection)
            case ("DELETE", "chats", 3):
                guard let id = UUID(uuidString: parts[2]) else { return missing() }
                do { send(["ok": try await chat.deleteSession(id)], on: connection) }
                catch { send(["ok": false, "error": error.localizedDescription], "409 Conflict", on: connection) }
            case ("GET", "models", 2):
                await models(model, on: connection)
            case ("POST", "models", 3) where parts[2] == "choose":
                // The same switch as the model menus on the Mac: one choice for the Mac and the phone.
                guard let slot = (Self.field("kind", request) as? String).flatMap({ ModelPreloadSlot(rawValue: $0) }), let id = Self.field("id", request) as? String,
                      await Self.installed(model).contains(where: { $0.repoID == id && Self.fits($0, slot) }) else { return missing() }
                model.selectModel(id, for: slot)
                send(["ok": true], on: connection)
            case ("POST", "models", 3) where parts[2] == "download":
                // A repository of Hugging Face by its name, into the Mac's own models folder.
                guard let repo = Self.field("id", request) as? String, repo.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,95}\/[A-Za-z0-9][A-Za-z0-9._-]{0,95}/) != nil else {
                    return send(["ok": false, "error": String(localized: "Give the model as owner/name, as on Hugging Face.")], "400 Bad Request", on: connection)
                }
                let settings = model.settings.normalized()
                HuggingFaceDownloadManager.shared.download(repoID: repo, sizeBytes: nil, cachePath: settings.modelSearchPath,
                                                           volumeIdentifier: settings.externalModelCache?.volumeIdentifier,
                                                           token: model.effectiveHuggingFaceToken) {}
                send(["ok": true], on: connection)
            case (_, "recordings", _):
                await recordings(request, parts, device: device, on: connection)
            case ("GET", "documents", 4) where parts[3] == "file":
                await document(parts[2], on: connection)
            case ("POST", "video", 3) where parts[2] == "input":
                await firstFrame(request, model: model, on: connection) { [self] in holds(request, device: device, pairing: pairing, signed: signed) }
            case (_, let name, _) where pages[name] != nil:
                await pages[name]?(request, parts, device, connection)
            case ("GET", "voice", _) where parts.count >= 3:
                await voice(parts[2], Array(parts.dropFirst(3)), model: model, on: connection)
            default:
                missing()
            }
        }
    }

    /// A picture from the phone as the first frame of a film. The Mac hands it to its video library, as the Mac's own
    /// video page does, and tells the phone the library's name for it: a job takes that name and no file. Signed.
    private func firstFrame(_ request: AmsiTaskServer.Request, model: NativModel, on connection: NWConnection, holds: () -> Bool) async {
        // Up to 32 MB of text becomes a picture: read and checked off the main actor.
        let body = request.body
        let sent: (data: Data, ending: String)? = await Task.detached {
            guard let data = ((try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["data"] as? String).flatMap({ Data(base64Encoded: $0) }),
                  data.count <= 20_971_520, let ending = AmsiPhoneRelay.ending(of: data) else { return nil }
            return (data, ending)
        }.value
        guard let (data, ending) = sent else {
            return send(["ok": false, "error": String(localized: "Send one picture, as JPEG or PNG, of 20 MB at most.")], "400 Bad Request", on: connection)
        }
        if !model.isRunning { model.startServer() }
        for _ in 0..<300 where model.generationConnection() == nil { try? await Task.sleep(for: .milliseconds(200)) }
        guard let server = model.generationConnection() else {
            return send(["ok": false, "error": String(localized: "The Amsi Lab server isn’t running.")], "503 Service Unavailable", on: connection)
        }
        // The device may have been disconnected while the server started.
        guard holds() else { return send(["ok": false, "error": String(localized: "Scan the code on the Mac again.")], "401 Unauthorized", on: connection) }
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("AmsiPhoneFrame-\(UUID().uuidString).\(ending)")
        defer { try? FileManager.default.removeItem(at: place) }
        do {
            try await Task.detached { try data.write(to: place) }.value
            // The library takes a change only from who names it: its name is read first, as the Mac's page does.
            let store = try await NativGenerationClient(modality: .video, connection: server).info().storeID
            guard holds() else { return send(["ok": false, "error": String(localized: "Scan the code on the Mac again.")], "401 Unauthorized", on: connection) }
            let made = try await NativGenerationClient(modality: .video, connection: server.bound(to: store)).uploadInput(file: place)
            guard let input = made["input_id"]?.stringValue else { throw GenerationAPIError(code: "invalid_input", message: String(localized: "The Mac did not take the picture.")) }
            send(["ok": true, "input": input], on: connection)
        } catch {
            send(["ok": false, "error": error.localizedDescription], "502 Bad Gateway", on: connection)
        }
    }

    private func busy(_ connection: NWConnection) {
        send(["ok": false, "error": String(localized: "The Mac is still answering in another chat from the phone.")], "409 Conflict", on: connection)
    }

    // MARK: A chat turn

    /// One turn of a chat of this Mac, run the way a window runs it. Not signed: the model gets no tools.
    private func turn(_ request: AmsiTaskServer.Request, in id: UUID, signed: Bool, chat: ChatViewModel, model: NativModel, on connection: NWConnection,
                      holds: () -> Bool) async {
        func refuse(_ message: String, _ status: String = "409 Conflict") { send(["ok": false, "error": message], status, on: connection) }
        guard let text = Self.field("text", request) as? String, text.count <= 100_000 else { return refuse(#"Send {"text": "…"}."#, "400 Bad Request") }
        let files = Self.field("files", request) as? [[String: Any]] ?? []
        guard files.count <= 8 else { return refuse(String(localized: "A message takes eight files at most."), "400 Bad Request") }
        // A signature that does not hold (Amsi Lab restarted) is told, not run without tools in silence. And the
        // command that searches public sources is a tool by another name.
        guard signed || (request.headers["x-amsi-sign"] == nil && PublicSourceTool.command(text) == nil) else {
            return send(["ok": false, "error": String(localized: "Scan the code on the Mac again."), "hands": false], "403 Forbidden", on: connection)
        }
        // One composer: what a second turn staged would go out with this one.
        guard !turning else { return busy(connection) }
        turning = true
        defer { turning = false }
        if chat.currentSessionID != id {
            guard !chat.hasPendingRequests else { return busy(connection) }
            chat.selectSession(id)
        }
        guard chat.currentSessionID == id else { return refuse("Not found.", "404 Not Found") }
        guard chat.canModifySession(id) else { return refuse(String(localized: "This chat is busy in a window on the Mac. Stop it there, or wait.")) }
        let settings = model.settings.normalized()
        guard let chosen = await Self.installed(model).first(where: { $0.isEligibleForLanguageModelPicker && $0.represents(settings.languageModelID) }) else {
            return refuse(String(localized: "Choose a chat model in Amsi Lab first."))
        }
        if !model.isRunning { model.startServer() }
        for _ in 0..<300 where !model.isRunning || model.isModelLoading { try? await Task.sleep(for: .milliseconds(200)) }

        // The files go through the Mac's own door for attachments: the same store and the same checks.
        var staged: [ChatImageAttachment] = []
        func drop() { staged.forEach { chat.removePendingImageAttachment($0.id) } }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AmsiPhone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        for file in files {
            guard let data = (file["data"] as? String).flatMap({ Data(base64Encoded: $0) }), !data.isEmpty else { drop(); return refuse("Send each file as base64.", "400 Bad Request") }
            // The name is the phone's word: only its last part, and no dot in front.
            let said = URL(fileURLWithPath: file["name"] as? String ?? "file").lastPathComponent
            let name = String(said.drop { $0 == "." }.prefix(120))
            let place = folder.appendingPathComponent(name.isEmpty ? "file" : name)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: place)
                let attachment = try ChatKnowledgeAttachments.mediaAttachment(at: place) ?? ChatImageAttachment(contentsOf: place)
                chat.stageAttachment(attachment)
                // The same file twice is staged once.
                if chat.pendingImageAttachments.contains(where: { $0.id == attachment.id }) { staged.append(attachment) }
            } catch { drop(); return refuse(error.localizedDescription, "400 Bad Request") }
        }
        for attachment in staged {
            for _ in 0..<600 {
                if case .processing? = chat.attachmentValidation(for: attachment.id) {} else if chat.attachmentValidation(for: attachment.id) != nil { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            if case .blocked(let message)? = chat.attachmentValidation(for: attachment.id) { drop(); return refuse(message, "400 Bad Request") }
        }
        let sees = chosen.capabilities.contains(.vision)
        guard sees || !staged.contains(where: { $0.chatAttachmentKind == .image }) else {
            drop()
            return refuse(String(localized: "This model cannot see pictures. Choose a model with vision, or remove the photo."))
        }
        // The phone may have left, or another turn may have started, while the Mac read the files.
        guard chat.currentSessionID == id, !chat.isSessionBusy(id) else { drop(); return busy(connection) }
        // Nor does the turn of a device that was disconnected meanwhile start, least of all with tools. No wait from here to `send`.
        guard holds() else {
            drop()
            return send(["ok": false, "error": String(localized: "Scan the code on the Mac again.")], "401 Unauthorized", on: connection)
        }
        let tools = Self.offersTools(signed: signed, to: chosen)
        if tools { shared?.mcpHost.reload(servers: model.settings.mcpServers) }
        chat.draft = text
        chat.send(using: model, languageModelSupportsTools: tools, languageModelSupportsVision: sees)
        guard chat.isSessionBusy(id) else {
            // `send` says nothing when it does not start; what is left in the composer is not for the next turn.
            chat.draft = ""
            drop()
            return refuse(chat.attachmentImportError ?? String(localized: "The Mac could not start this turn. Check that the model server runs."))
        }
        watch(chat, in: id)
        send(["ok": true, "tools": tools], on: connection)
    }

    /// A question of a tool that nobody answers within five minutes is a no, as with the brake.
    private func watch(_ chat: ChatViewModel, in id: UUID) {
        consentTimer?.cancel()
        consentTimer = Task {
            var since: [UUID: ContinuousClock.Instant] = [:]
            while chat.isSessionBusy(id), !Task.isCancelled {
                for message in chat.messages where chat.currentSessionID == id {
                    guard message.toolStatus == .awaitingConsent || message.toolStatus == .awaitingImageModelSelection else { continue }
                    guard since[message.id, default: .now].duration(to: .now) > .seconds(300) else {
                        if since[message.id] == nil { since[message.id] = .now }
                        continue
                    }
                    if message.toolStatus == .awaitingConsent { chat.denyToolConsent(message.id) } else { chat.cancelImageModelSelection(message.id) }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    // MARK: What the phone reads

    /// One message for the phone. Long tool output is cut: the phone shows a step, the Mac keeps the whole.
    static func row(_ message: ChatTranscriptMessage, choices: ChatImageModelSelectionRequest? = nil) -> [String: Any] {
        // A step is shown in short. A question goes whole: the yes is for every word of it, so the phone must show every word.
        let asks = message.toolStatus == .awaitingConsent || message.toolStatus == .awaitingImageModelSelection
        var row: [String: Any] = ["id": message.id.uuidString, "role": message.role.rawValue, "streaming": message.isStreaming,
                                  "text": message.role == .tool && !asks ? String(message.content.prefix(4_000)) : message.content,
                                  "thinking": String(message.reasoningContent.suffix(20_000))]
        if message.role == .tool {
            let arguments = message.toolArguments ?? ""
            row["tool"] = ["name": message.toolName ?? "", "status": message.toolStatus?.rawValue ?? "", "arguments": asks ? arguments : String(arguments.prefix(2_000))]
        }
        if message.toolStatus == .awaitingImageModelSelection, let choices {
            row["choices"] = choices.installedModels.map { ["id": $0.modelID, "name": $0.displayName] }
        }
        let files = message.imageAttachments + message.generationAssets.map(ChatImageAttachment.init(serviceReference:))
        if !files.isEmpty { row["files"] = files.map { ["id": $0.id.uuidString, "name": $0.filename, "type": $0.mimeType] } }
        if message.isInterrupted { row["stopped"] = true }
        return row
    }

    /// The name of an open question as the phone shows it: its words, hashed. Nil when the message asks nothing.
    static func question(_ row: [String: Any]) -> String? {
        guard let tool = row["tool"] as? [String: String], ["awaitingConsent", "awaitingImageModelSelection"].contains(tool["status"]) else { return nil }
        return digest([tool["name"] ?? "", tool["arguments"] ?? "", row["text"] as? String ?? ""].joined(separator: "\n"))
    }

    static func before(_ ids: [UUID]) -> String { digest(ids.map(\.uuidString).joined(separator: ",")) }

    /// A file of a chat: what the user sent along, or what a tool made.
    private func file(_ attachment: String, of message: String, in session: String, chat: ChatViewModel, on connection: NWConnection) async {
        guard let id = UUID(uuidString: session),
              let messages = chat.currentSessionID == id ? chat.messages : ChatSessionStore().loadSession(id: id)?.messages,
              let found = messages.first(where: { $0.id.uuidString == message }),
              let file = (found.imageAttachments + found.generationAssets.map(ChatImageAttachment.init(serviceReference:))).first(where: { $0.id.uuidString == attachment }) else {
            return send(["ok": false, "error": "Not found."], "404 Not Found", on: connection)
        }
        // Music and video live with the generation service; everything else in Amsi Lab's own store.
        var place = file.assetFileURL
        if let reference = file.serviceReference { place = try? await GenerationMediaAccess.file(for: reference) }
        // The type is the Mac's own record of the file, never the phone's word; "nosniff" goes with every answer.
        let type = file.mimeType.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 32 && $0 != ";" } ? file.mimeType : "application/octet-stream"
        if let place, reply(file: place, type, on: connection) { return }
        guard let data = file.imageData else { return send(["ok": false, "error": "Not found."], "404 Not Found", on: connection) }
        reply(data, type, on: connection)
    }

    // MARK: Amsi's voice for the phone itself

    /// The voices the phone may copy to speak without the Mac: the ones the owner installed here, by name.
    nonisolated static let voices = ["phonon-40m-nl": "gradium/phonon-40m-nl", "phonon-40m-en": "gradium/phonon-40m-en"]

    /// The files of a voice (no path), or one of them. The owner accepted the voice's licence for their own use;
    /// their own phone is that use.
    private func voice(_ name: String, _ path: [String], model: NativModel, on connection: NWConnection) async {
        let safe = path.allSatisfy { part in
            !part.hasPrefix(".") && part.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
        }
        guard let repo = Self.voices[name], safe, let folder = await Self.installed(model).first(where: { $0.repoID == repo })?.snapshotURL else {
            return send(["ok": false, "error": "Not found."], "404 Not Found", on: connection)
        }
        if path.isEmpty {
            let names = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)?.compactMap { $0 as? URL } ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false }
                .map { ["path": String($0.path.dropFirst(folder.path.count + 1)),
                        "bytes": (try? FileManager.default.attributesOfItem(atPath: $0.resolvingSymlinksInPath().path)[.size] as? Int) ?? 0] as [String: Any] }
            return send(["ok": true, "id": repo, "files": names], on: connection)
        }
        guard let data = try? Data(contentsOf: path.reduce(folder) { $0.appendingPathComponent($1) }, options: .mappedIfSafe) else {
            return send(["ok": false, "error": "Not found."], "404 Not Found", on: connection)
        }
        reply(data, "application/octet-stream", on: connection)
    }

    // MARK: Models

    private static func installed(_ model: NativModel) async -> [LocalModel] {
        (try? await LocalModelLibrary.availableModels(searchPaths: model.settings.normalized().localModelSearchPaths)) ?? []
    }

    /// True for a model that can take the place `slot` in the Mac's settings.
    static func fits(_ model: LocalModel, _ slot: ModelPreloadSlot) -> Bool {
        switch slot {
        case .language: model.isEligibleForLanguageModelPicker
        case .imageGeneration: model.capabilities.contains(.imageGeneration)
        case .textToSpeech: model.capabilities.contains(.textToSpeech)
        case .speechToText: model.capabilities.contains(.speechToText)
        case .embeddings: model.capabilities.contains(.embeddings)
        }
    }

    /// The models on this Mac by what they are for, the choice for each, and what is being downloaded.
    private func models(_ model: NativModel, on connection: NWConnection) async {
        let installed = await Self.installed(model), settings = model.settings.normalized()
        let kinds = ModelPreloadSlot.allCases.map { slot in
            ["kind": slot.rawValue, "name": slot.displayName, "chosen": settings.modelID(for: slot) ?? "",
             "models": installed.filter { Self.fits($0, slot) }.map { ["id": $0.repoID, "name": $0.displayName, "bytes": $0.sizeBytes ?? 0] }] as [String: Any]
        }
        let manager = HuggingFaceDownloadManager.shared
        let downloads = manager.downloads.map { ["id": $0.modelID, "progress": $0.progress] as [String: Any] }
            + manager.errorByModelID.map { ["id": $0.key, "error": $0.value.localizedDescription] }
        send(["ok": true, "kinds": kinds, "downloads": downloads], on: connection)
    }
}
