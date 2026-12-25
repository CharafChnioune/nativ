import AppKit
import CryptoKit
import Foundation
import NativServerKit
import Network

/// Lets another app on this Mac (Amsi XR) hand Amsi a computer task and read the answer.
/// Loopback only, behind a key in a file that only this account can read; a step that needs confirmation is asked
/// here, never by the other app.
/// That key is within reach of every program of this account, and Amsi Lab holds rights those programs lack
/// (Accessibility, screen recording). So a sender signs each task with a key of its own, and Amsi Lab shows the task
/// and asks until the user allows that sender for as long as Amsi Lab runs. A process id or a signature looked up
/// from it cannot decide this: a program can send a task and then turn itself into Amsi XR. Nor can a stored list:
/// every place this app can write, another program of the account can write too, the Keychain included.
@MainActor
final class AmsiTaskServer {
    static var file: URL { NativBuildIdentity.applicationSupportDirectory().appendingPathComponent("AmsiTask.json") }

    struct Request: Equatable {
        var method = "", path = "", query = "", host = "", key = ""
        /// Every header, by its name in lower case.
        var headers: [String: String] = [:]
        var body = Data()

        /// Nil until the header is in. `complete`: the body it announces has arrived too.
        static func parse(_ data: Data) -> (request: Request, complete: Bool)? {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let first = (lines.first ?? "").split(separator: " ")
            let target = (first.count > 1 ? String(first[1]) : "").split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            var request = Request(method: first.first.map(String.init) ?? "", path: target.first.map(String.init) ?? "",
                                  query: target.count > 1 ? String(target[1]) : "")
            var length = 0
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                request.headers[line[..<colon].lowercased()] = value
                switch line[..<colon].lowercased() {
                case "host": request.host = value
                case "authorization": request.key = value.hasPrefix("Bearer ") ? String(value.dropFirst(7)) : ""
                case "content-length": length = Int(value) ?? 0
                default: break
                }
            }
            let body = data[end.upperBound...]
            request.body = Data(body.prefix(max(0, length)))
            return (request, body.count >= length)
        }
    }

    /// The answer to a request that needs no task: nil means "run the task in `text`".
    nonisolated static func refusal(_ request: Request, port: UInt16, key: String, busy: Bool) -> (status: String, message: String)? {
        // A web page can reach a loopback port under another name; it cannot send this host and this key.
        guard request.host == "127.0.0.1:\(port)" else { return ("403 Forbidden", "Forbidden.") }
        guard !key.isEmpty, request.key == key else { return ("401 Unauthorized", "The key is missing or wrong.") }
        switch (request.method, request.path) {
        case ("GET", "/status"): return nil
        case ("POST", "/task"):
            guard !busy else { return ("409 Conflict", "Amsi is busy with another task.") }
            guard text(request) != nil else { return ("400 Bad Request", "Send {\"text\": \"…\"} with at most 4000 characters.") }
            return nil
        default: return ("404 Not Found", "Not found.")
        }
    }

    nonisolated static func text(_ request: Request) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let text = (object["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.count <= 4000 else { return nil }
        return text
    }

    /// Who signed this task: the sender's public key and the time it signed, when the signature over "<time>\n<text>"
    /// holds and is at most a minute old. Nil for anyone else.
    nonisolated static func sender(_ request: Request, now: Date = Date()) -> (key: String, time: Int)? {
        guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let text = object["text"] as? String, let time = object["time"] as? Int,
              let key = (object["key"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let signature = (object["signature"] as? String).flatMap({ Data(base64Encoded: $0) }),
              abs(now.timeIntervalSince1970 - Double(time)) <= 60,
              let signer = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              signer.isValidSignature(signature, for: Data("\(time)\n\(text)".utf8)) else { return nil }
        return (key.base64EncodedString(), time)
    }

    /// A sender's mark, to compare by eye with the one the sending app shows: 80 bits of its key's hash, too many to
    /// search for another key with the same mark.
    nonisolated static func mark(_ key: String) -> String {
        let hex = SHA256.hash(data: Data(base64Encoded: key) ?? Data()).prefix(10).map { String(format: "%02X", $0) }.joined()
        return stride(from: 0, to: 20, by: 4).map { String(hex.dropFirst($0).prefix(4)) }.joined(separator: "-")
    }

    private let model: NativModel
    private let descriptor: URL
    /// The senders the user allowed, each with the time of its last task: a signed task counts once, a copy of it is
    /// an unknown sender. Kept in memory only, so no other program can add itself.
    private var allowed: [String: Int] = [:]
    private var listener: NWListener?
    private let key = (0..<4).map { _ in String(UInt64.random(in: 0...UInt64.max), radix: 36) }.joined()
    private var running: Task<Void, Never>?
    /// From the question about an unknown sender until the task has answered. One for both doors: Amsi has one screen.
    static var busy = false

    init(model: NativModel, descriptor: URL? = nil) {
        self.model = model
        self.descriptor = descriptor ?? Self.file
    }

    func start() {
        // The host of the unit tests is a second copy of the app: its door would replace the file of the app the user runs.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil || descriptor != Self.file else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard listener == nil, let listener = try? NWListener(using: parameters) else { return }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self, connection] in
                guard let self else { connection.cancel(); return }
                connection.stateUpdateHandler = { [weak self, weak connection] state in
                    if case .failed = state { connection?.cancel() }
                    guard case .cancelled = state, let connection else { return }
                    Task { @MainActor [weak self] in self?.model.appAPI.finished(connection) }
                }
                connection.start(queue: .global(qos: .userInitiated))
                self.receive(connection, buffered: Data())
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard case .ready = state else { return }
            Task { @MainActor [weak self] in self?.publish() }
        }
        listener.start(queue: .global(qos: .userInitiated))
    }

    func stop() {
        running?.cancel()
        model.appAPI.close()
        guard listener != nil else { return }   // a copy that never opened a door leaves the file of the one that did
        listener?.cancel()
        listener = nil
        try? FileManager.default.removeItem(at: descriptor)
    }

    /// Where the other app finds the port and the key. Written for this account only.
    private func publish() {
        guard let port = listener?.port?.rawValue,
              let data = try? JSONSerialization.data(withJSONObject: ["port": Int(port), "key": key, "apps": AmsiAppAPI.prefix]) else { return }
        try? FileManager.default.removeItem(at: descriptor)
        FileManager.default.createFile(atPath: descriptor.path, contents: data, attributes: [.posixPermissions: 0o600])
    }

    private func receive(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            Task { @MainActor [weak self] in
                guard let self else { connection.cancel(); return }
                let all = buffered + (data ?? Data())
                guard let parsed = Request.parse(all) else {
                    if complete || error != nil || all.count >= 65_536 { connection.cancel() } else { self.receive(connection, buffered: all) }
                    return
                }
                let request = parsed.request
                let limit = request.path.hasPrefix(AmsiAppAPI.prefix) ? self.model.appAPI.limit(request) : 65_536
                guard let length = Int(request.headers["content-length"] ?? "0"), (0...limit).contains(length),
                      all.count - request.body.count <= 65_536, all.count <= limit else {
                    return self.send(["ok": false, "error": "Too large."], status: "413 Payload Too Large", on: connection)
                }
                if parsed.complete { return self.answer(request, on: connection) }
                guard !complete, error == nil else { connection.cancel(); return }
                let missing = length - request.body.count
                let head = request
                connection.receive(minimumIncompleteLength: missing, maximumLength: missing) { [weak self] rest, _, _, _ in
                    Task { @MainActor [weak self] in
                        guard let self, let rest, rest.count == missing else { connection.cancel(); return }
                        var request = head
                        request.body.append(rest)
                        self.answer(request, on: connection)
                    }
                }
            }
        }
    }

    private func answer(_ request: Request, on connection: NWConnection) {
        if request.path.hasPrefix(AmsiAppAPI.prefix) {
            return model.appAPI.handle(request, port: listener?.port?.rawValue ?? 0, bootstrap: key, model: model, on: connection)
        }
        if let refusal = Self.refusal(request, port: listener?.port?.rawValue ?? 0, key: key, busy: Self.busy) {
            return send(["ok": false, "error": refusal.message], status: refusal.status, on: connection)
        }
        guard request.path == "/task", let text = Self.text(request) else {
            let settings = model.clientSettings
            return send(["ok": true, "model": settings.languageModelID ?? "", "server": model.activeServerBaseURL?.absoluteString ?? "",
                         "busy": Self.busy], status: "200 OK", on: connection)
        }
        Self.busy = true   // also while the question below is open: more requests then hear "busy" and open no more windows
        var sender = Self.sender(request), known = false
        if let signed = sender, let last = allowed[signed.key] {
            known = signed.time > last
            // A copy of a task Amsi already took: asked as from anyone, and not to be remembered, so the time never goes back.
            if known { allowed[signed.key] = signed.time } else { sender = nil }
        }
        if !known {
            // Only a sender that signed can be remembered, and it shows its mark so the user can see which app it is.
            let detail = sender.map { text + "\n\n" + String(localized: "Sender's mark: \(Self.mark($0.key))") } ?? text
            let choice = ask(String(localized: "Another app wants to give Amsi this task."), detail,
                             [String(localized: "Deny"), String(localized: "Only This Task")] + (sender == nil ? [] : [String(localized: "Allow Until Amsi Lab Quits")]))
            if choice == 0 {
                Self.busy = false
                return send(["ok": false, "error": "The user declined this task in Amsi Lab."], status: "403 Forbidden", on: connection)
            }
            if choice == 2, let sender { allowed[sender.key] = sender.time }
        }
        AmsiScreen.shared.paused = false
        AmsiScreen.shared.stopped = false
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var reply: [String: Any]
            do {
                let answer = try await Self.run(text, model: self.model, isCurrent: { [weak self] in self?.running?.isCancelled == false }) { summary in
                    self.ask(String(localized: "Another app gave Amsi this task."), summary, [String(localized: "Deny"), String(localized: "Confirm")]) != 0
                }
                reply = ["ok": true, "answer": answer]
            }
            catch is CancellationError { reply = ["ok": false, "error": "Stopped."] }
            catch { reply = ["ok": false, "error": error.localizedDescription] }
            self.running = nil
            Self.busy = false
            AmsiScreen.shared.status = ""
            self.send(reply, status: "200 OK", on: connection)
        }
        running = task
        // The other app stops a task by closing the connection: nothing else arrives on it after the request.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in task.cancel() }
    }

    private func send(_ object: [String: Any], status: String, on connection: NWConnection) {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        let head = "HTTP/1.1 \(status)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    /// Amsi's own loop, as in the chat: the chosen chat model, the computer_use tool, a look at the screen before every
    /// request. The chat itself cannot be used: there computer_use runs only while that chat is on screen.
    /// One loop for every door; `confirm` is how that door asks the user about a step that needs the brake.
    static func run(_ text: String, photo: Data? = nil, model: NativModel, showScreen: Bool = true,
                    dialogue: AmsiPhone.Dialogue? = nil,
                    redirected: @escaping () -> Bool = { false }, directions: () -> String? = { nil },
                    isCurrent: @escaping () -> Bool,
                    confirm: (String) async -> Bool) async throws -> String {
        var settings = model.clientSettings
        guard let modelID = settings.languageModelID, !modelID.isEmpty else { throw AmsiError(String(localized: "Choose a chat model in Amsi Lab first.")) }
        let installed = (try? await LocalModelLibrary.availableModels(searchPaths: settings.localModelSearchPaths)) ?? []
        guard let local = installed.first(where: { $0.repoID == modelID }), local.capabilities.contains(.tools) else {
            throw AmsiError(String(localized: "The chat model chosen in Amsi Lab cannot call tools. Choose one that can."))
        }
        if !model.isRunning { model.startServer() }
        for _ in 0..<300 where model.activeServerBaseURL == nil { try await Task.sleep(for: .milliseconds(200)) }
        guard let baseURL = model.activeServerBaseURL else { throw AmsiError(String(localized: "The Amsi Lab server isn’t running.")) }
        settings = model.clientSettings
        if dialogue != nil { settings = ComputerChatVoice.spokenSettings(settings) }
        let generation = await ChatGeneration.load(settings: settings)
        let client = NativChatClient(baseURL: baseURL, apiKey: settings.serverAPIKey,
                                     idleTimeout: settings.chatResponseTimeout.idleTimeout,
                                     resourceTimeout: settings.chatResponseTimeout.resourceTimeout)
        let turn = ComputerChatTurn(vision: local.capabilities.contains(.vision), model: modelID, showScreen: showScreen,
                                    serverTask: true, isCurrent: isCurrent)
        turn.redirected = redirected
        let prompt = dialogue == nil ? ComputerChatTool.prompt : ComputerChatTool.prompt + "\n\n" + ComputerChatVoice.conversationPrompt
        var messages = [MLXChatMessage(role: "system", content: prompt)]
        messages.append(contentsOf: dialogue?.messages ?? [])
        if let photo {
            guard local.capabilities.contains(.vision) else { throw AmsiError(String(localized: "The chat model chosen in Amsi Lab cannot see pictures. Send the task without the photo.")) }
            messages.append(MLXChatMessage(role: "user", content: .parts([.init(text: text), .init(imageURL: "data:image/jpeg;base64," + photo.base64EncodedString())])))
        } else {
            messages.append(MLXChatMessage(role: "user", content: text))
        }
        for _ in 0..<ChatToolRoundGate.maximumComputerRounds {
            try Task.checkCancellation()
            while AmsiScreen.shared.paused {
                guard isCurrent(), !AmsiScreen.shared.stopped else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(100))
            }
            if let text = directions() { messages.append(MLXChatMessage(role: "user", content: text)) }
            var request = generation.request(settings: settings, modelID: modelID, messages: messages, tools: [ComputerChatTool.definition], stream: true)
            try turn.addObservation(to: &request)
            // Streamed for Stop: the server ends a generation only when a stream is dropped. An answer asked for in one
            // piece is computed to its end, and the next task is refused for lack of memory until then.
            let completion = try await client.streamChat(request, onDelta: { _ in })
            let calls = completion.toolCalls.enumerated().map { index, call in
                var call = call
                call.index = index
                if call.id?.isEmpty != false { call.id = "call_\(index)_\(messages.count)" }
                if call.type?.isEmpty != false { call.type = "function" }
                return call
            }
            if calls.isEmpty {
                if redirected() { continue }
                return completion.content
            }
            messages.append(MLXChatMessage(role: "assistant", content: completion.content, reasoningContent: completion.reasoningContent, toolCalls: calls))
            for call in calls {
                try Task.checkCancellation()
                var result: String
                do {
                    if redirected() { throw AmsiError("Superseded by a new user instruction.") }
                    guard call.function?.name == ComputerChatTool.name else { throw AmsiError("Unknown tool. Only computer_use exists here.") }
                    let summary = try await turn.prepare(call, fullAccess: false)
                    if redirected() { throw AmsiError("Superseded by a new user instruction.") }
                    if turn.asks, !(await confirm(summary)) {
                        turn.decline()
                        return String(localized: "The user declined this step, so Amsi stopped.")
                    }
                    result = try await turn.execute(ComputerChatTool.decode(call), confirmed: turn.asks ? true : nil)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    result = "ERR " + error.localizedDescription
                }
                messages.append(MLXChatMessage(role: "tool", content: result, toolCallID: call.id, name: call.function?.name))
            }
        }
        throw AmsiError("Amsi stopped after \(ChatToolRoundGate.maximumComputerRounds) rounds without an answer.")
    }

    /// Asked by Amsi Lab itself: the app that sent the task cannot answer this for the user. Returns the button's place;
    /// the first one, which Return presses, is always the refusal.
    private func ask(_ title: String, _ detail: String, _ buttons: [String]) -> Int {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        buttons.forEach { alert.addButton(withTitle: $0) }
        alert.window.level = .floating
        AmsiHands.giveFront(.current)
        return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }
}
