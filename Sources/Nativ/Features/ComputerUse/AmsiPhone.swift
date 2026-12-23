import AppKit
import CoreImage.CIFilterBuiltins
import CryptoKit
import Foundation
import NativServerKit
import Network
import SwiftUI

/// Lets the user's own phone give Amsi a task, watch the screens, answer the brake and stop Amsi.
/// The door listens on loopback; Tailscale forwards it with a real certificate to the user's own devices only
/// (`tailscale serve`, never Funnel). The phone never sends clicks or keys.
/// A phone is paired by a code that only a click in this Mac's menu puts on screen, and its key lives in memory:
/// the door exists only from that click until Amsi Lab quits or the user disconnects.
/// What this does not stop: a program that already runs under the user's account can point Tailscale's forward at
/// itself, as this app does, and so serve the page or read the phone's key. A web page cannot rule that out (whoever
/// serves the address owns the page), which is why the door is not open by itself and why the brake on the Mac's
/// own task door stays on the Mac. Docs/features/computer-use.md says this to the owner.
@MainActor
@Observable
final class AmsiPhone {
    static let shared = AmsiPhone()
    /// The port of Tailscale Serve that carries the door.
    nonisolated static let port = 8443

    /// Who may come in. Holds hashes only, never a code or a key.
    struct Pairing {
        private var offer: (hash: Data, expires: Date)?
        private var phone: Data?
        var paired: Bool { phone != nil }

        /// A new code for the image on the Mac: one use, two minutes. An earlier code stops working.
        mutating func code(now: Date = Date()) -> String {
            let code = Self.random()
            offer = (Self.hash(code), now.addingTimeInterval(120))
            return code
        }

        /// The phone's own key for the code it scanned. A phone that was paired is replaced: one phone at a time.
        mutating func redeem(_ code: String, now: Date = Date()) -> String? {
            // A wrong code changes nothing: the code has 256 bits, and a counter would let anyone end it.
            guard let current = offer, now < current.expires, Self.same(Self.hash(code), current.hash) else { return nil }
            offer = nil
            let key = Self.random()
            phone = Self.hash(key)
            return key
        }

        func holds(_ key: String) -> Bool { phone.map { Self.same(Self.hash(key), $0) } ?? false }

        mutating func forget() {
            offer = nil
            phone = nil
        }

        private static func random() -> String {
            SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }

        private static func hash(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }

        /// Takes the same time wherever the two differ.
        private static func same(_ a: Data, _ b: Data) -> Bool { a.count == b.count && zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0 }
    }

    /// The answer to a request that goes no further; nil lets it through.
    nonisolated static func refusal(_ request: AmsiTaskServer.Request, host: String, paired: Bool) -> (status: String, message: String)? {
        // Through Tailscale a request carries this Mac's own name. A web page that reaches the loopback port under another name does not.
        guard !host.isEmpty, request.host == host else { return ("403 Forbidden", "Forbidden.") }
        if (request.method, request.path) == ("GET", "/") || (request.method, request.path) == ("POST", "/pair") { return nil }
        return paired ? nil : ("401 Unauthorized", String(localized: "Scan the code on the Mac again."))
    }

    /// How many bytes a request may bring. A recording or a photo is taken from the paired phone only.
    nonisolated static func limit(path: String, paired: Bool) -> Int {
        guard paired else { return 65_536 }
        return ["/say": 8_388_608, "/photo": 2_097_152][path] ?? 65_536
    }

    private(set) var pairing = Pairing()
    /// What the image on the Mac holds: the page's address with the code behind "#", which a browser never sends.
    private(set) var link: String?
    private(set) var problem: String?
    private(set) var opening = false
    /// The step Amsi waits with until the phone answers.
    private(set) var question: (id: String, text: String)?
    @ObservationIgnored private var decision: Bool?
    @ObservationIgnored private var model: NativModel?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var connections: [NWConnection] = []
    @ObservationIgnored private var host = ""
    @ObservationIgnored private var window: NSWindow?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var photo: Data?
    @ObservationIgnored private var answerText = ""
    @ObservationIgnored private var errorText = ""
    @ObservationIgnored private var heard = ""
    /// The answer in the pieces the voice reads, and the pieces already made.
    @ObservationIgnored private var spoken: [String] = []
    @ObservationIgnored private var voice: [Int: Data] = [:]
    @ObservationIgnored private var frame: (path: String, at: ContinuousClock.Instant, jpeg: Data)?
    /// Tailscale's forward: it lives while this process has its input open.
    @ObservationIgnored private var forward: Process?
    /// A test puts its own work here in place of Amsi's loop.
    @ObservationIgnored var work: (@MainActor (String, Data?, @MainActor (String) async -> Bool) async throws -> String)?

    var busy: Bool { running != nil }
    var answer: (text: String, error: String) { (answerText, errorText) }

    // MARK: Opening and closing the door

    /// The menu's "Connect Phone…": opens the door when it is shut and shows a fresh code.
    func connect(_ model: NativModel) {
        self.model = model
        if window == nil {
            let created = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 420), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            created.title = String(localized: "Connect Phone")
            created.isReleasedWhenClosed = false
            created.contentView = NSHostingView(rootView: AmsiPhoneView(model: model))
            created.center()
            window = created
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        guard !opening else { return }
        opening = true
        problem = nil
        link = nil
        Task {
            defer { opening = false }
            if listener == nil {
                let status = await Self.tailscale(["status", "--json"])
                guard status.ok, let object = try? JSONSerialization.jsonObject(with: Data(status.output.utf8)) as? [String: Any],
                      object["BackendState"] as? String == "Running",
                      let name = ((object["Self"] as? [String: Any])?["DNSName"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
                      !name.isEmpty else {
                    problem = status.ok ? String(localized: "Tailscale is off on this Mac. Turn it on and try again.") : status.output
                    return
                }
                guard let port = await listen() else {
                    problem = String(localized: "Amsi Lab could not open the door for the phone.")
                    return
                }
                let serve = await Task.detached { Self.forward(to: port) }.value
                forward = serve.process
                guard forward != nil else {
                    shut()
                    // Tailscale's own words: when the tailnet has not allowed Serve yet they say where to allow it.
                    problem = serve.output.isEmpty ? String(localized: "Tailscale did not answer.") : serve.output
                    return
                }
                host = "\(name):\(Self.port)"
                // Tailscale fetches the certificate at the first visit, which took over 20 seconds (measured 2026-12-23).
                // This visit is that first one, so the page is there when the phone scans.
                var visit = URLRequest(url: URL(string: "https://\(host)/")!)
                visit.timeoutInterval = 90
                guard let (_, response) = try? await URLSession.shared.data(for: visit), (response as? HTTPURLResponse)?.statusCode == 200 else {
                    shut()
                    problem = String(localized: "The page for the phone did not come through Tailscale. Check that HTTPS is on for your tailnet and try again.")
                    return
                }
            }
            let fresh = "https://\(host)/#" + pairing.code()
            link = fresh
            Task {
                try? await Task.sleep(for: .seconds(120))
                if link == fresh { link = nil }
            }
        }
    }

    /// Forgets the phone and shuts the door.
    func disconnect() {
        running?.cancel()
        pairing.forget()
        photo = nil
        link = nil
        window?.close()
        shut()
    }

    /// Shuts the door. Closing the input of the forward's shell ends the forward.
    private func shut() {
        host = ""
        listener?.cancel()
        listener = nil
        try? (forward?.standardInput as? Pipe)?.fileHandleForWriting.close()
        forward = nil
    }

    private func listen() async -> UInt16? {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let created = try? NWListener(using: parameters) else { return nil }
        created.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                guard let self else { connection.cancel(); return }
                // A connection that sends nothing must not keep the door shut for the phone: the oldest one goes.
                if self.connections.count >= 16 { self.connections.removeFirst().cancel() }
                self.connections.append(connection)
                connection.stateUpdateHandler = { [weak self] state in
                    if case .failed = state { connection.cancel() }
                    guard case .cancelled = state else { return }
                    Task { @MainActor [weak self] in self?.connections.removeAll { $0 === connection } }
                }
                connection.start(queue: .global(qos: .userInitiated))
                self.receive(connection, buffered: Data())
            }
        }
        created.start(queue: .global(qos: .userInitiated))
        for _ in 0..<300 {
            if case .ready = created.state, let port = created.port {
                listener = created
                return port.rawValue
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        created.cancel()
        return nil
    }

    /// Tailscale's own program, off the main thread.
    nonisolated static func tailscale(_ arguments: [String]) async -> (ok: Bool, output: String) {
        await Task.detached { command(arguments, seconds: 15) }.value
    }

    /// The app's own binary first: the command in /usr/local/bin is a script around it.
    nonisolated static var binary: String? {
        ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Without a terminal the macOS app would open its window; `TAILSCALE_BE_CLI` makes it answer as a command.
    nonisolated static var environment: [String: String] { ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TAILSCALE_BE_CLI": "1"] }

    /// Tailscale Serve from the Mac's own name to `port`, for as long as the returned process has its input open.
    /// A forward set with `--bg` stays in Tailscale when this app is gone, on a port another program can then take.
    /// This one runs in the foreground behind a shell that stops it when its input closes, and that input closes
    /// when Amsi Lab ends in any way, a crash included (measured 2026-12-23 with a killed owner).
    nonisolated static func forward(to port: UInt16) -> (process: Process?, output: String) {
        guard let binary else { return (nil, String(localized: "Install Tailscale on this Mac first.")) }
        let process = Process(), hold = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", #""$0" serve --https="$1" "http://127.0.0.1:$2" & child=$!; read line; pkill -P $child; kill $child"#,
                             binary, "\(Self.port)", "\(port)"]
        process.environment = environment
        process.standardInput = hold
        process.standardOutput = output
        process.standardError = output
        guard (try? process.run()) != nil else { return (nil, "") }
        // It waits for the user when the tailnet has not allowed Serve yet; what it printed by then says where to allow it.
        let late = DispatchWorkItem { try? hold.fileHandleForWriting.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: late)
        var text = ""
        while !text.contains("Available") {
            let data = output.fileHandleForReading.availableData
            if data.isEmpty { break }
            text += String(decoding: data, as: UTF8.self)
        }
        late.cancel()
        guard text.contains("Available") else {
            try? hold.fileHandleForWriting.close()
            return (nil, text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // Nothing reads what it prints from here on; a full pipe would stop it.
        output.fileHandleForReading.readabilityHandler = { if $0.availableData.isEmpty { $0.readabilityHandler = nil } }
        return (process, "")
    }

    nonisolated static func command(_ arguments: [String], seconds: Double) -> (ok: Bool, output: String) {
        guard let path = binary else { return (false, String(localized: "Install Tailscale on this Mac first.")) }
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = output
        process.standardError = errors
        guard (try? process.run()) != nil else { return (false, "") }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { if process.isRunning { process.terminate() } }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let complaint = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let ok = process.terminationReason == .exit && process.terminationStatus == 0
        return (ok, (ok || complaint.isEmpty ? text : complaint).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Requests

    private func receive(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, complete, error in
            Task { @MainActor [weak self] in
                guard let self else { connection.cancel(); return }
                let all = buffered + (data ?? Data())
                let parsed = AmsiTaskServer.Request.parse(all)
                let limit = parsed.map { Self.limit(path: $0.request.path, paired: self.pairing.holds($0.request.key)) } ?? 65_536
                guard all.count <= limit else {
                    return self.send(["ok": false, "error": "Too large."], "413 Payload Too Large", on: connection)
                }
                guard let parsed, parsed.complete else {
                    if complete || error != nil { connection.cancel() } else { self.receive(connection, buffered: all) }
                    return
                }
                self.answer(parsed.request, on: connection)
            }
        }
    }

    private func answer(_ request: AmsiTaskServer.Request, on connection: NWConnection) {
        if let refusal = Self.refusal(request, host: host, paired: pairing.holds(request.key)) {
            return send(["ok": false, "error": refusal.message], refusal.status, on: connection)
        }
        switch (request.method, request.path) {
        case ("GET", "/"):
            let page = Bundle.main.url(forResource: "AmsiPhone", withExtension: "html").flatMap { try? Data(contentsOf: $0) } ?? Data()
            reply(page, "text/html; charset=utf-8", on: connection)
        case ("POST", "/pair"):
            guard let key = pairing.redeem(Self.field("code", request) as? String ?? "") else {
                return send(["ok": false, "error": String(localized: "That code is used or too old.")], "403 Forbidden", on: connection)
            }
            link = nil
            send(["ok": true, "key": key], on: connection)
        case ("GET", "/state"):
            send(["ok": true, "busy": AmsiTaskServer.busy, "status": AmsiScreen.shared.status, "answer": answerText, "error": errorText,
                  "heard": heard, "voice": spoken.count, "photo": photo != nil,
                  "question": question.map { ["id": $0.id, "text": $0.text] } ?? NSNull()], on: connection)
        case ("GET", "/frame/amsi"), ("GET", "/frame/mine"):
            Task {
                // The phone asks for the next picture when it has shown the last one. This holds the Mac's work at ten a second.
                if let frame, frame.path == request.path, frame.at.duration(to: .now) < .milliseconds(100) {
                    return reply(frame.jpeg, "image/jpeg", on: connection)
                }
                do {
                    let jpeg = try await AmsiDisplay.shared.shot(user: request.path == "/frame/mine").jpeg
                    frame = (request.path, .now, jpeg)
                    reply(jpeg, "image/jpeg", on: connection)
                } catch {
                    send(["ok": false, "error": error.localizedDescription], "404 Not Found", on: connection)
                }
            }
        case ("POST", "/task"):
            guard let text = AmsiTaskServer.text(request) else {
                return send(["ok": false, "error": String(localized: "A task has at most 4000 characters.")], "400 Bad Request", on: connection)
            }
            heard = ""
            guard begin(text) else { return send(["ok": false, "error": String(localized: "Amsi is busy with another task.")], "409 Conflict", on: connection) }
            send(["ok": true], on: connection)
        case ("POST", "/say"):
            // The page records plain WAV itself, so the same bytes come from every browser.
            guard !AmsiTaskServer.busy, request.body.prefix(4) == Data("RIFF".utf8) else {
                return send(["ok": false, "error": String(localized: "Amsi is busy with another task.")], "409 Conflict", on: connection)
            }
            Task {
                do {
                    let text = try await hear(request.body)
                    guard pairing.holds(request.key) else { return send(["ok": false, "error": String(localized: "Scan the code on the Mac again.")], "401 Unauthorized", on: connection) }
                    guard begin(text) else { throw AmsiError(String(localized: "Amsi is busy with another task.")) }
                    heard = text
                    send(["ok": true, "heard": text], on: connection)
                } catch {
                    send(["ok": false, "error": error.localizedDescription], "500 Internal Server Error", on: connection)
                }
            }
        case ("POST", "/photo"):
            // An empty body takes the photo back. The page draws every photo on a canvas first, so only JPEG comes from it.
            guard request.body.isEmpty || request.body.prefix(3) == Data([0xFF, 0xD8, 0xFF]) else {
                return send(["ok": false, "error": "Send a JPEG picture."], "400 Bad Request", on: connection)
            }
            photo = request.body.isEmpty ? nil : request.body
            send(["ok": true], on: connection)
        case ("POST", "/answer"):
            guard let id = Self.field("id", request) as? String, id == question?.id, let ok = Self.field("ok", request) as? Bool else {
                return send(["ok": false, "error": String(localized: "That question is no longer open.")], "409 Conflict", on: connection)
            }
            decision = ok
            send(["ok": true], on: connection)
        case ("POST", "/stop"):
            running?.cancel()
            AmsiScreen.shared.stop()
            send(["ok": true], on: connection)
        case ("GET", let path) where path.hasPrefix("/voice/"):
            guard let index = Int(path.dropFirst(7)), spoken.indices.contains(index) else {
                return send(["ok": false, "error": "Not found."], "404 Not Found", on: connection)
            }
            Task {
                do { reply(try await speech(index), "audio/wav", on: connection) }
                catch { send(["ok": false, "error": error.localizedDescription], "500 Internal Server Error", on: connection) }
            }
        case ("POST", "/unpair"):
            send(["ok": true], on: connection)
            disconnect()
        default:
            send(["ok": false, "error": "Not found."], "404 Not Found", on: connection)
        }
    }

    private static func field(_ name: String, _ request: AmsiTaskServer.Request) -> Any? {
        (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?[name]
    }

    private func send(_ object: [String: Any], _ status: String = "200 OK", on connection: NWConnection) {
        reply((try? JSONSerialization.data(withJSONObject: object)) ?? Data(), "application/json; charset=utf-8", status: status, on: connection)
    }

    private func reply(_ body: Data, _ type: String, status: String = "200 OK", on connection: NWConnection) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\n"
            + "X-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: Amsi's work for the phone

    /// Starts a task and returns at once. It runs on whether or not the phone stays connected.
    @discardableResult
    func begin(_ text: String) -> Bool {
        guard !AmsiTaskServer.busy else { return false }
        AmsiTaskServer.busy = true
        (answerText, errorText, spoken, voice) = ("", "", [], [:])
        let photo = photo
        self.photo = nil
        // A task from the phone often runs while nobody touches the Mac.
        let awake = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Amsi works on a task from the phone")
        running = Task { [weak self] in
            guard let self else { return }
            do {
                let confirm: @MainActor (String) async -> Bool = { [weak self] in await self?.confirm($0) ?? false }
                if let work {
                    answerText = try await work(text, photo, confirm)
                } else {
                    guard let model else { throw AmsiError(String(localized: "Amsi Lab is not ready yet.")) }
                    answerText = try await AmsiTaskServer.run(text, photo: photo, model: model,
                                                              isCurrent: { [weak self] in self?.running?.isCancelled == false }, confirm: confirm)
                }
                // Speech models say Markdown symbols aloud; code is read only when there is nothing else.
                let prose = ChatWorkDocument.translationText(answerText)
                let plain = prose.contains(where: \.isLetter) ? prose : ChatWorkDocument.plainText(answerText)
                // shortcut: the voice reads the first eight pieces (about 2000 characters), upgrade when Amsi's answers get longer.
                spoken = Array(ChatResponseSpeech.chunks(of: plain, language: nil).prefix(8))
            } catch is CancellationError {
                errorText = String(localized: "Stopped.")
            } catch {
                errorText = error.localizedDescription
            }
            ProcessInfo.processInfo.endActivity(awake)
            running = nil
            AmsiTaskServer.busy = false
            AmsiScreen.shared.status = ""
        }
        return true
    }

    /// The brake, asked on the phone. No answer within `wait` is a refusal.
    func confirm(_ summary: String, wait: Duration = .seconds(300)) async -> Bool {
        let id = UUID().uuidString
        question = (id, summary)
        decision = nil
        AmsiScreen.shared.status = String(localized: "Waiting for your answer on the phone")
        defer {
            question = nil
            decision = nil
        }
        // Stop on the Mac ends the question too.
        let end = ContinuousClock.now.advanced(by: wait), stops = AmsiScreen.shared.stops
        while ContinuousClock.now < end, !Task.isCancelled, AmsiScreen.shared.stops == stops {
            if let decision { return decision }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// For a test: the phone's answer to the open question.
    func decide(_ ok: Bool) { decision = ok }

    /// What the user said, written out by the speech model that dictation uses.
    private func hear(_ wav: Data) async throws -> String {
        guard let model else { throw AmsiError(String(localized: "Amsi Lab is not ready yet.")) }
        let settings = model.settings.normalized()
        let id = try await LocalModelDiscovery.speechToTextModelID(searchPaths: settings.localModelSearchPaths, selectedModelID: settings.speechToTextModelID)
        try await MeetingDiarizer.downloadTranscriptionModelIfNeeded(id, cachePath: settings.modelSearchPath)
        return try await model.prepareAudioAnalysisServer().transcribe(audioData: wav, fileName: "phone.wav", model: id).text
    }

    /// One piece of the answer in Amsi's voice, the voice the chat speaks with.
    private func speech(_ index: Int) async throws -> Data {
        if let made = voice[index] { return made }
        guard let model, spoken.indices.contains(index) else { throw AmsiError(String(localized: "Amsi Lab is not ready yet.")) }
        let text = spoken[index], whole = spoken.joined(separator: " ")
        let preparation = ChatSpeechPreparation.automatic(using: model).speaking(whole)
        var settings = model.clientSettings
        let chosen = try await preparation.resolveModel(settings)
        if !chosen.isInstalled { try await preparation.downloadModel(chosen, settings) }
        try await preparation.prepareServer(settings)
        settings = model.clientSettings
        let data = try await NativAudioClient(baseURL: settings.serverBaseURL, apiKey: settings.serverAPIKey)
            .synthesize(text: text, model: chosen.id, language: ChatResponseSpeech.language(of: whole, model: chosen.id))
        if spoken.indices.contains(index), spoken[index] == text { voice[index] = data }
        return data
    }

    static func qr(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let picture = NSCIImageRep(ciImage: output)
        let image = NSImage(size: picture.size)
        image.addRepresentation(picture)
        return image
    }
}

private struct AmsiPhoneView: View {
    let model: NativModel
    @Bindable private var phone = AmsiPhone.shared

    var body: some View {
        VStack(spacing: 14) {
            if let problem = phone.problem {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange).accessibilityHidden(true)
                Text(verbatim: problem).multilineTextAlignment(.center).textSelection(.enabled)
            } else if let link = phone.link, let image = AmsiPhone.qr(link) {
                Image(nsImage: image).interpolation(.none).resizable().frame(width: 240, height: 240)
                    .accessibilityLabel(Text("Code to scan with your phone"))
                Text("Scan this code with your phone's camera. The phone must be on your Tailscale network.")
                    .multilineTextAlignment(.center)
                Text("The code works once, for two minutes.").font(.callout).foregroundStyle(.secondary)
            } else if phone.pairing.paired {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green).accessibilityHidden(true)
                Text("Your phone is connected.").font(.headline)
                Text("It stays connected until Amsi Lab quits. After that, scan a new code.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            } else if phone.opening {
                ProgressView()
            } else {
                Text("That code is used or too old.").foregroundStyle(.secondary)
            }
            HStack {
                Button("Disconnect") { phone.disconnect() }.disabled(phone.opening)
                Button("New Code") { phone.connect(model) }.disabled(phone.opening)
            }
        }
        .padding(20)
        .frame(width: 340)
        .frame(minHeight: 380)
    }
}
