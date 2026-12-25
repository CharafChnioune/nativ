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
/// The phone app (AmsiPhoneApp.swift) closes that gap for itself: it signs what it asks of Amsi. Its door opens with
/// Amsi Lab, because its key for the models is kept; Amsi still asks for a fresh code in every run.
@MainActor
@Observable
final class AmsiPhone {
    static let shared = AmsiPhone()
    /// The port of Tailscale Serve that carries the door.
    nonisolated static let port = 8443

    /// Who may come in. Holds what is derived from a code or a key, never the code or the key.
    struct Pairing {
        private var offer: (hash: Data, seal: SymmetricKey, expires: Date)?
        private var phone: Data?
        var paired: Bool { phone != nil }

        /// A new code for the image on the Mac: one use, two minutes. An earlier code stops working.
        mutating func code(now: Date = Date()) -> String {
            let code = Self.random()
            // The phone app proves the code with this seal and never sends the code: what travels through Tailscale's
            // forward can be read on the way, and whoever reads a code could pair a key of their own.
            offer = (Self.hash(code), AmsiPhoneWire.seal(code), now.addingTimeInterval(120))
            return code
        }

        /// Uses up the code for the phone app, which proves it read the image by sealing its own signing key
        /// with it. Returns the seal, for the answer, when the proof holds.
        mutating func take(proof: Data, of sign: String, now: Date = Date()) -> SymmetricKey? {
            guard let current = offer, now < current.expires,
                  HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: AmsiPhoneWire.offer(sign: sign), using: current.seal) else { return nil }
            offer = nil
            return current.seal
        }

        /// The page's own key for the code the phone scanned. A phone that was paired is replaced: one phone at a time.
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

        static func random() -> String {
            SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }

        static func hash(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }

        /// Takes the same time wherever the two differ.
        static func same(_ a: Data, _ b: Data) -> Bool { a.count == b.count && zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0 }
    }

    /// Who sends a request: nobody this Mac knows, the page of a phone paired in this run, or the phone app.
    enum Caller { case nobody, page, app }

    /// The models, the Mac's ears and voice and what Amsi Lab keeps (`/mac/…`): routes of the phone app only.
    nonisolated static func forApp(_ path: String) -> Bool {
        ["/app", "/model", "/chat/v1/chat/completions", "/hear", "/speak"].contains(path) || path.hasPrefix("/api/") || path.hasPrefix("/mac/")
    }

    /// True for what the phone app must sign: all of Amsi's routes, what acts on the Mac under `/mac/…`, and
    /// leaving for as long as Amsi knows the phone (leaving stops a running task).
    nonisolated static func signs(_ request: AmsiTaskServer.Request, known: Bool) -> Bool {
        if (request.method, request.path) == ("GET", "/") || (request.method, request.path) == ("POST", "/pair") { return false }
        if request.path.hasPrefix("/mac/") { return !macOpen(request.method, request.path) }
        return request.path == "/unpair" ? known : !forApp(request.path)
    }

    /// Which device asks, whether Amsi knows it in this run, and whether it signed this very request. A signature
    /// counts against the signing key of the device whose kept key came with it, and against no other.
    nonisolated static func proof(_ request: AmsiTaskServer.Request, keys: AmsiPhoneKeys,
                                  hands: inout [String: AmsiPhoneHands]) -> (device: String?, known: Bool, signed: Bool) {
        guard let device = keys.device(request.key) else { return (nil, false, false) }
        let signed = request.headers["x-amsi-sign"] != nil && hands[device]?.signed(request) == true
        return (device, hands[device]?.known == true, signed)
    }

    /// The answer to a request that goes no further; nil lets it through.
    nonisolated static func refusal(_ request: AmsiTaskServer.Request, host: String, caller: Caller) -> (status: String, message: String)? {
        // Through Tailscale a request carries this Mac's own name. A web page that reaches the loopback port under another name does not.
        guard !host.isEmpty, request.host == host else { return ("403 Forbidden", "Forbidden.") }
        if (request.method, request.path) == ("GET", "/") || (request.method, request.path) == ("POST", "/pair") { return nil }
        guard caller != .nobody else { return ("401 Unauthorized", String(localized: "Scan the code on the Mac again.")) }
        return forApp(request.path) && caller != .app ? ("404 Not Found", "Not found.") : nil
    }

    /// How many bytes a request may bring. A recording or a photo is taken from a paired phone only.
    nonisolated static func limit(path: String, caller: Caller) -> Int {
        switch caller {
        case .nobody: return 65_536
        // A recording to write out, a picture to edit, a file for a chat.
        case .app where path == "/realtime/events": return 262_144
        case .app where path == "/api/v1/audio/speech": return 65_536
        case .app where path.hasPrefix("/api/") || path.hasPrefix("/chat/") || path.hasPrefix("/mac/") || path == "/hear": return 33_554_432
        default: return ["/say": 8_388_608, "/photo": 2_097_152][path] ?? 65_536
        }
    }

    /// Where the hashes of the phone apps' keys are kept. A test host is a second copy of the app and gets its own file.
    static var keyFile: URL {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            ? NativBuildIdentity.applicationSupportDirectory().appendingPathComponent("AmsiPhoneApp.key")
            : FileManager.default.temporaryDirectory.appendingPathComponent("AmsiPhoneApp-\(ProcessInfo.processInfo.processIdentifier).key")
    }

    private(set) var pairing = Pairing()
    private(set) var appKeys: AmsiPhoneKeys
    let isLocalApp: Bool

    init(localApp: Bool = false) {
        isLocalApp = localApp
        appKeys = AmsiPhoneKeys(file: localApp ? nil : Self.keyFile)
    }

    /// One in-memory instance per approved app. No phone pairing, Tailscale listener or saved device key.
    func openLocalApp(_ trusted: AmsiPhoneHands, id: String, name: String, model: NativModel) throws -> String {
        precondition(isLocalApp && !appKeys.kept && trusted.known)
        let token = try appKeys.renew(id: id, name: name)
        hands[id] = trusted
        self.model = model
        shared = Self.shared.shared
        library = Self.shared.library
        return token
    }

    func verifyLocalApp(_ request: AmsiTaskServer.Request) -> String? {
        guard isLocalApp else { return nil }
        // Unlike the original phone protocol, include the entire external target, even its query.
        var target = request
        target.path = AmsiPhoneWire.appTarget(path: request.path, query: request.query) { request.headers[$0] }
        let proof = Self.proof(target, keys: appKeys, hands: &hands)
        return proof.signed ? proof.device : nil
    }
    /// The signing key of each device that paired in this run, by the device's name in `appKeys`.
    private(set) var hands: [String: AmsiPhoneHands] = [:]
    /// What the image on the Mac holds: the page's address with the code behind "#", which a browser never sends.
    private(set) var link: String?
    private(set) var problem: String?
    private(set) var opening = false
    /// The step Amsi waits with until the phone answers.
    private(set) var question: (id: String, text: String)?
    @ObservationIgnored private var decision: Bool?
    @ObservationIgnored var model: NativModel?
    @ObservationIgnored var shared: ControlPanelSharedDependencies?
    /// The door's own chat engine, like a window without a picture: made at the first request under `/mac/…`.
    @ObservationIgnored var phoneChat: ChatViewModel?
    /// The Mac's recordings and documents, for the phone's pages.
    @ObservationIgnored var library: AmsiPhoneLibrary?
    /// Pages of the phone app whose code needs the whole Mac app (`Features/PhoneDoor`), by their name after
    /// `/mac/`. The app fills them in at launch; the door has checked key and signature before it calls one.
    @ObservationIgnored var pages: [String: @MainActor (AmsiTaskServer.Request, [String], String?, NWConnection) async -> Void] = [:]
    /// True while a turn from a phone is being prepared: the engine holds one composer, so one turn at a time.
    @ObservationIgnored var turning = false
    @ObservationIgnored var routineObserver: NSObjectProtocol?
    @ObservationIgnored var consentTimer: Task<Void, Never>?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var connections: [NWConnection] = []
    @ObservationIgnored private var host = ""
    @ObservationIgnored private var window: NSWindow?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var directions: [String] = []
    @ObservationIgnored private var photo: Data?
    /// Only the signed local app can opt in. Each approved session owns its own instance.
    struct Dialogue {
        var id: UUID
        var exchanges: [(user: String, answer: String)] = []

        mutating func record(_ text: String, answer: String) {
            guard !answer.isEmpty else { return }
            exchanges.append((text, String(answer.prefix(2_000))))
            while exchanges.count > 6 || exchanges.reduce(0, { $0 + $1.user.count + $1.answer.count }) > 8_000 {
                exchanges.removeFirst()
            }
        }

        var messages: [MLXChatMessage] {
            exchanges.flatMap { [MLXChatMessage(role: "user", content: $0.user),
                                 MLXChatMessage(role: "assistant", content: $0.answer)] }
        }
    }

    @ObservationIgnored private(set) var dialogue: Dialogue?
    @ObservationIgnored private var dialogueExpiry: Task<Void, Never>?
    @ObservationIgnored private var answerText = ""
    @ObservationIgnored private var errorText = ""
    @ObservationIgnored private var heard = ""
    /// The answer in the pieces the voice reads, and the pieces already made.
    @ObservationIgnored private var spoken: [String] = []
    @ObservationIgnored private var voice: [Int: Data] = [:]
    @ObservationIgnored private var frame: (path: String, at: ContinuousClock.Instant, jpeg: Data)?
    /// Tailscale's forward: it lives while this process has its input open.
    @ObservationIgnored private var forward: Process?
    @ObservationIgnored private var reopening: Task<Void, Never>?
    /// A test puts its own work here in place of Amsi's loop.
    @ObservationIgnored var work: (@MainActor (String, Data?, @MainActor (String) async -> Bool) async throws -> String)?
    /// A signed client may use a separately managed loopback voice worker.
    @ObservationIgnored var voiceConnection: GenerationConnection?

    var busy: Bool { running != nil }
    var answer: (text: String, error: String) { (answerText, errorText) }

    // MARK: Opening and closing the door

    /// At launch: the door opens by itself for a phone app that was paired in an earlier run.
    func resume(_ model: NativModel, shared: ControlPanelSharedDependencies? = nil, library: AmsiPhoneLibrary? = nil) {
        self.library = library
        self.model = model
        self.shared = shared
        // A test host shares the temporary folder with the app that runs: it leaves that app's files alone.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil { Self.sweep() }
        reopen()
    }

    /// Tries until the door is open, for as long as a phone app is paired. Tailscale often starts after Amsi Lab.
    private func reopen() {
        guard reopening == nil else { return }
        reopening = Task {
            defer { reopening = nil }
            // Each try can start Tailscale's forward and a visit of 90 seconds: the waits grow to ten minutes.
            var wait = 30
            while appKeys.kept {
                if opening {
                    try? await Task.sleep(for: .seconds(1))
                } else if listener != nil {
                    return
                } else if let failed = await open() {
                    if window?.isVisible == true { problem = failed }
                    try? await Task.sleep(for: .seconds(wait))
                    wait = min(wait * 2, 600)
                }
            }
        }
    }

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
        problem = nil
        link = nil
        Task {
            // The door may be opening by itself, for a phone app paired earlier: the code comes when that is done.
            while opening { try? await Task.sleep(for: .milliseconds(200)) }
            problem = await open()
            guard problem == nil, link == nil else { return }
            let fresh = "https://\(host)/#" + pairing.code()
            link = fresh
            Task {
                try? await Task.sleep(for: .seconds(120))
                if link == fresh { link = nil }
            }
        }
    }

    /// Opens the door when it is shut. Returns what went wrong, in words for the user.
    private func open() async -> String? {
        guard listener == nil else { return nil }
        opening = true
        defer { opening = false }
        let status = await Self.tailscale(["status", "--json"])
        guard status.ok, let object = try? JSONSerialization.jsonObject(with: Data(status.output.utf8)) as? [String: Any],
              object["BackendState"] as? String == "Running",
              let name = ((object["Self"] as? [String: Any])?["DNSName"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !name.isEmpty else {
            return status.ok ? String(localized: "Tailscale is off on this Mac. Turn it on and try again.") : status.output
        }
        guard let port = await listen() else { return String(localized: "Amsi Lab could not open the door for the phone.") }
        let serve = await Task.detached { Self.forward(to: port) }.value
        guard let process = serve.process else {
            shut()
            // Tailscale's own words: when the tailnet has not allowed Serve yet they say where to allow it.
            return serve.output.isEmpty ? String(localized: "Tailscale did not answer.") : serve.output
        }
        forward = process
        host = "\(name):\(Self.port)"
        // Tailscale fetches the certificate at the first visit, which took over 20 seconds (measured 2026-12-23).
        // This visit is that first one, so the page is there when the phone scans.
        var visit = URLRequest(url: URL(string: "https://\(host)/")!)
        visit.timeoutInterval = 90
        guard let (_, response) = try? await URLSession.shared.data(for: visit), (response as? HTTPURLResponse)?.statusCode == 200 else {
            shut()
            return String(localized: "The page for the phone did not come through Tailscale. Check that HTTPS is on for your tailnet and try again.")
        }
        // Tailscale that stops takes its forward along. The door opens again when a phone app is paired.
        process.terminationHandler = { [weak self] ended in
            Task { @MainActor [weak self] in
                guard let self, self.forward === ended else { return }
                self.shut()
                self.reopen()
            }
        }
        return nil
    }

    /// The Mac's "Disconnect": forgets every phone, the apps included, and shuts the door.
    func disconnect() {
        pairing.forget()
        forget()
        Self.sweep()
        hands = [:]
        link = nil
        window?.close()
        quit()
    }

    /// Forgets a device's key, or all keys. When the file cannot follow, the window says so.
    private func forget(_ device: String? = nil) {
        guard !appKeys.forget(device) else { return }
        problem = String(localized: "The list of paired devices could not be saved. Remove the file AmsiPhoneApp.key from Amsi Lab's Application Support folder.")
    }

    /// Forgets one device's app. The door stays open for the others. Whose work runs is not kept, so it stops.
    func disconnect(device: String) {
        running?.cancel()
        phoneChat?.cancel()
        forget(device)
        Self.sweep(device)
        hands[device] = nil
        if !appKeys.kept, !pairing.paired { disconnect() }
    }

    /// Amsi Lab ends: the phone's task stops and the door shuts. A phone app stays paired for the next run.
    func quit() {
        dialogueExpiry?.cancel()
        dialogue = nil
        running?.cancel()
        phoneChat?.cancel()
        if isLocalApp {
            consentTimer?.cancel()
            if let routineObserver { NotificationCenter.default.removeObserver(routineObserver) }
            routineObserver = nil
            hands.keys.forEach { Self.sweep($0) }
            hands = [:]
            appKeys.forget()
        }
        photo = nil
        shut()
    }

    /// The phone leaves by itself. The door stays open for the other kind of caller, when there is one.
    private func leave(_ caller: Caller, device: String?, on connection: NWConnection) {
        // A device Amsi knows in this run signed its goodbye, and the page has one caller: those stop what runs.
        // A kept key alone stops nothing: another device's task is not its to end.
        if device.map({ hands[$0]?.known == true }) ?? true {
            running?.cancel()
            phoneChat?.cancel()
            photo = nil
            // What it had asked for ends with it: a stream of a film would go on for hours. Its goodbye is still answered.
            for other in connections where other !== connection { other.cancel() }
            connections = [connection]
        }
        if let device {
            forget(device)
            Self.sweep(device)
            hands[device] = nil
        } else {
            pairing.forget()
            link = nil
        }
        if !appKeys.kept, !pairing.paired {
            window?.close()
            connections = []
            shut()
        }
    }

    /// Shuts the door, with what was being answered. Closing the input of the forward's shell ends the forward.
    private func shut() {
        host = ""
        listener?.cancel()
        listener = nil
        // A phone's goodbye (`leave`) has taken its own connection out of this list, so it gets its answer.
        for connection in connections { connection.cancel() }
        connections = []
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
        // The shell ends with the forward, so Amsi Lab hears it when Tailscale stops. The reader ends the forward when
        // Amsi Lab closes the input or is gone; it reads a copy of the input, because a background job gets none.
        process.arguments = ["-c", #"exec 3<&0; "$0" serve --https="$1" "http://127.0.0.1:$2" & child=$!; "#
                                + #"(read line <&3; pkill -P $child; kill $child) & reader=$!; wait $child; kill $reader 2>/dev/null"#,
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
                let limit = parsed.map { Self.limit(path: $0.request.path, caller: self.caller($0.request.key)) } ?? 65_536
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

    private func caller(_ key: String) -> Caller {
        pairing.holds(key) ? .page : appKeys.device(key) != nil ? .app : .nobody
    }

    private func answer(_ request: AmsiTaskServer.Request, on connection: NWConnection) {
        let caller = caller(request.key)
        if let refusal = Self.refusal(request, host: host, caller: caller) {
            return send(["ok": false, "error": refusal.message], refusal.status, on: connection)
        }
        // Amsi takes the app's requests only with the phone's signature, and that key is known for this run only.
        let (device, known, signed) = caller == .app ? Self.proof(request, keys: appKeys, hands: &hands) : (nil, false, false)
        if caller == .app, Self.signs(request, known: known), !signed {
            return send(["ok": false, "error": String(localized: "Scan the code on the Mac again."), "hands": known], "403 Forbidden", on: connection)
        }
        serve(request, caller: caller, device: device, known: known, signed: signed, on: connection)
    }

    func serve(_ request: AmsiTaskServer.Request, caller: Caller, device: String?, known: Bool, signed: Bool, on connection: NWConnection) {
        if isLocalApp, signed, let device, request.method == "POST" {
            let operations = ["/realtime": "realtime", "/realtime/events": "events", "/api/v1/audio/speech": "speak"]
            let streaming = request.path == "/speak" && Self.field("stream", request) as? Bool == true
            if let operation = streaming ? "speak" : operations[request.path] {
                guard request.query.isEmpty else { return send(["ok": false], "400 Bad Request", on: connection) }
                return relay(request, to: "/v1/amsi/voice/" + operation, on: connection, liveOwner: device)
            }
        }
        if isLocalApp, ["/task", "/say"].contains(request.path), work == nil,
           model?.settings.isToolEnabled(ComputerChatTool.name) != true {
            return send(["ok": false, "error": "Computer use is disabled."], "403 Forbidden", on: connection)
        }
        switch (request.method, request.path) {
        case ("GET", "/"):
            let page = Bundle.main.url(forResource: "AmsiPhone", withExtension: "html").flatMap { try? Data(contentsOf: $0) } ?? Data()
            reply(page, "text/html; charset=utf-8", on: connection)
        case ("POST", "/pair"):
            let refused = String(localized: "That code is used or too old.")
            if let sign = Self.field("sign", request) as? String {
                // The app: a kept key for the models, and its signing key for Amsi until Amsi Lab quits.
                guard let trusted = Data(base64Encoded: sign).flatMap(AmsiPhoneHands.init),
                      let proof = (Self.field("proof", request) as? String).flatMap({ Data(base64Encoded: $0) }),
                      let seal = pairing.take(proof: proof, of: sign) else {
                    return send(["ok": false, "error": refused], "403 Forbidden", on: connection)
                }
                // The label is the phone's own word and proves nothing; the signing key names the device.
                let id = String(Self.digest(sign).prefix(16))
                let name = String((Self.field("name", request) as? String ?? "iPhone").filter { !$0.isNewline }.prefix(40))
                guard let key = try? appKeys.renew(id: id, name: name) else {
                    return send(["ok": false, "error": String(localized: "Amsi Lab could not open the door for the phone.")], "500 Internal Server Error", on: connection)
                }
                hands[id] = trusted
                hands = hands.filter { held in appKeys.devices.contains { $0.id == held.key } }
                // A page that was paired before is no second way in.
                pairing.forget()
                link = nil
                // The same seal over the answer tells the phone that this Mac took its key, and not someone on the way.
                // Under it too: the name of this pairing and this Mac's clock, which the phone signs its requests with.
                let time = String(Int(Date().timeIntervalSince1970))
                let sealed = Data(HMAC<SHA256>.authenticationCode(
                    for: AmsiPhoneWire.accepted(sign: sign, key: key, pairing: trusted.pairing, time: time), using: seal))
                return send(["ok": true, "key": key, "pairing": trusted.pairing, "time": time, "proof": sealed.base64EncodedString()], on: connection)
            }
            guard let key = pairing.redeem(Self.field("code", request) as? String ?? "") else {
                return send(["ok": false, "error": refused], "403 Forbidden", on: connection)
            }
            link = nil
            send(["ok": true, "key": key], on: connection)
        case ("GET", "/app"):
            Task {
                // The chat models as this Mac's own menu lists them.
                guard let settings = model?.clientSettings else {
                    return send(["ok": false, "error": String(localized: "Amsi Lab is not ready yet.")], "503 Service Unavailable", on: connection)
                }
                let installed = (try? await LocalModelLibrary.availableModels(searchPaths: settings.localModelSearchPaths)) ?? []
                let models = installed.filter(\.isEligibleForLanguageModelPicker).map {
                    ["id": $0.repoID, "name": $0.displayName, "vision": $0.capabilities.contains(.vision)] as [String: Any]
                }
                let inline = AmsiNetwork.shared.preferredID != nil
                let pictures = installed.filter { $0.capabilities.contains(.imageGeneration) }.map {
                    ["id": $0.repoID, "name": $0.displayName, "edits": (inline || $0.source != .peer) && $0.capabilities.contains(.imageEditing)] as [String: Any]
                }
                send(["ok": true, "mac": Host.current().localizedName ?? "Mac", "hands": known,
                      "model": settings.languageModelID ?? "", "models": models,
                      "picture": settings.imageGenerationModelID ?? "", "pictures": pictures,
                      "revision": Bundle.main.object(forInfoDictionaryKey: "NativForkRevision") as? String ?? ""], on: connection)
            }
        case ("POST", "/model"):
            // The same switch as the model menu on the Mac: one chosen chat model for the Mac and the phone.
            Task {
                guard let model, let id = Self.field("id", request) as? String,
                      let installed = try? await LocalModelLibrary.availableModels(searchPaths: model.settings.normalized().localModelSearchPaths),
                      installed.contains(where: { $0.repoID == id && $0.isEligibleForLanguageModelPicker }) else {
                    return send(["ok": false, "error": "Not found."], "404 Not Found", on: connection)
                }
                model.switchLanguageModel(to: id)
                send(["ok": true], on: connection)
            }
        case ("POST", "/chat/v1/chat/completions"):
            converse(request, on: connection)
        case ("POST", "/api/v1/images/generations"):
            picture(request, on: connection)
        case ("POST", "/api/v1/images/edits"):
            edit(request, on: connection)
        case (_, let path) where path.hasPrefix("/api/"):
            guard let route = AmsiPhoneRelay.route(request.method, path), AmsiPhoneRelay.inline(request.body) else {
                return send(["ok": false, "error": "Not found."], "404 Not Found", on: connection)
            }
            relay(request, to: route, on: connection)
        case ("POST", "/hear"):
            guard request.body.prefix(4) == Data("RIFF".utf8) else { return send(["ok": false, "error": "Send a WAV recording."], "400 Bad Request", on: connection) }
            Task {
                do { send(["ok": true, "text": try await hear(request.body)], on: connection) }
                catch { send(["ok": false, "error": error.localizedDescription], "500 Internal Server Error", on: connection) }
            }
        case ("POST", "/speak"):
            // The text in the pieces the voice reads; the phone asks for them one by one.
            guard let text = Self.field("text", request) as? String, let part = Self.field("part", request) as? Int else {
                return send(["ok": false, "error": #"Send {"text": "…", "part": 0}."#], "400 Bad Request", on: connection)
            }
            let pieces = Self.pieces(of: text)
            guard pieces.indices.contains(part) else { return send(["ok": false, "error": "Not found.", "parts": pieces.count], "404 Not Found", on: connection) }
            Task {
                do { reply(try await say(pieces[part], within: pieces.joined(separator: " ")), "audio/wav", extra: "X-Amsi-Parts: \(pieces.count)\r\n", on: connection) }
                catch { send(["ok": false, "error": error.localizedDescription], "500 Internal Server Error", on: connection) }
            }
        case ("GET", "/state"):
            send(["ok": true, "busy": isLocalApp ? busy : AmsiTaskServer.busy, "status": isLocalApp && !busy ? "" : AmsiScreen.shared.status,
                  "paused": busy && AmsiScreen.shared.paused, "answer": answerText, "error": errorText,
                  "heard": heard, "voice": spoken.count, "photo": photo != nil,
                  "question": question.map { ["id": $0.id, "text": $0.text] } ?? NSNull()], on: connection)
        case ("POST", "/pause") where isLocalApp, ("POST", "/resume") where isLocalApp:
            guard busy else { return send(["ok": false, "error": "No active task."], "409 Conflict", on: connection) }
            AmsiScreen.shared.paused = request.path == "/pause"
            send(["ok": true], on: connection)
        case ("POST", "/steer") where isLocalApp:
            guard busy, question == nil, directions.count < 8, let text = AmsiTaskServer.text(request) else {
                return send(["ok": false, "error": "An active task, no pending question and a short instruction are required."], "409 Conflict", on: connection)
            }
            directions.append(text)
            send(["ok": true], on: connection)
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
            var conversation: UUID?
            if isLocalApp, let value = Self.field("conversation", request) {
                guard let string = value as? String, let id = UUID(uuidString: string) else {
                    return send(["ok": false, "error": "Use a UUID for conversation."], "400 Bad Request", on: connection)
                }
                conversation = id
            }
            guard begin(text, conversation: conversation) else { return send(["ok": false, "error": String(localized: "Amsi is busy with another task.")], "409 Conflict", on: connection) }
            heard = ""
            send(["ok": true], on: connection)
        case ("POST", "/say"):
            // The page records plain WAV itself, so the same bytes come from every browser.
            guard !AmsiTaskServer.busy, request.body.prefix(4) == Data("RIFF".utf8) else {
                return send(["ok": false, "error": String(localized: "Amsi is busy with another task.")], "409 Conflict", on: connection)
            }
            Task {
                do {
                    let text = try await hear(request.body)
                    // The phone can have left while the Mac listened.
                    guard self.caller(request.key) == caller, caller == .page || device.flatMap({ self.hands[$0]?.known }) == true else {
                        return send(["ok": false, "error": String(localized: "Scan the code on the Mac again.")], "401 Unauthorized", on: connection)
                    }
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
            // The app says which words it showed: a yes counts for the question the user read, whoever carried it.
            guard let id = Self.field("id", request) as? String, let question, id == question.id, decision == nil, let ok = Self.field("ok", request) as? Bool,
                  caller == .page || Self.field("shown", request) as? String == Self.digest(question.text) else {
                return send(["ok": false, "error": String(localized: "That question is no longer open.")], "409 Conflict", on: connection)
            }
            decision = ok
            send(["ok": true], on: connection)
        case ("POST", "/stop"):
            guard !isLocalApp || busy else { return send(["ok": false, "error": "No active task."], "409 Conflict", on: connection) }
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
            leave(caller, device: device, on: connection)
        case (_, let path) where path.hasPrefix("/mac/"):
            mac(request, device: device, signed: signed, on: connection)
        default:
            send(["ok": false, "error": "Not found."], "404 Not Found", on: connection)
        }
    }

    static func field(_ name: String, _ request: AmsiTaskServer.Request) -> Any? {
        (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?[name]
    }

    func send(_ object: [String: Any], _ status: String = "200 OK", on connection: NWConnection) {
        reply((try? JSONSerialization.data(withJSONObject: object)) ?? Data(), "application/json; charset=utf-8", status: status, on: connection)
    }

    /// The SHA-256 of a text, in hex.
    nonisolated static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A chat turn of the phone app, asked the way this Mac asks its own: the chosen model with its settings.
    /// The phone sends the messages; what it says about the model and the sampling is not used.
    private func converse(_ request: AmsiTaskServer.Request, on connection: NWConnection) {
        struct Asked: Decodable { var messages: [MLXChatMessage] }
        guard let model, AmsiPhoneRelay.inline(request.body), let asked = try? JSONDecoder().decode(Asked.self, from: request.body) else {
            return send(["ok": false, "error": "Send the messages of the chat, with pictures inside them."], "400 Bad Request", on: connection)
        }
        Task {
            let settings = model.settings.normalized()
            guard let id = settings.languageModelID, !id.isEmpty else {
                return send(["ok": false, "error": String(localized: "Choose a chat model in Amsi Lab first.")], "409 Conflict", on: connection)
            }
            let generation = await ChatGeneration.load(settings: settings)
            var turn = generation.request(settings: settings, modelID: id, messages: asked.messages, tools: nil, stream: true)
            // A spoken translation uses the same stream, without tools, a response schema or optional reasoning.
            if Self.field("enable_thinking", request) as? Bool == false {
                turn.responseFormat = nil
                if generation.reasoning.canDisable {
                    turn.enableThinking = false
                    turn.reasoningEffort = nil
                    turn.thinkingBudget = nil
                    turn.thinkingStartToken = nil
                    turn.thinkingEndToken = nil
                }
            }
            turn.streamOptions = MLXChatStreamOptions(includeUsage: true)
            var forwarded = request
            forwarded.query = ""
            forwarded.body = (try? JSONEncoder().encode(turn)) ?? Data()
            relay(forwarded, to: "/v1/chat/completions", on: connection)
        }
    }

    /// A picture for the phone app, from an image model that is installed on this Mac. The Mac writes the request:
    /// the server would also take a model by its path and a folder to write in, and those never come from the phone.
    private func picture(_ request: AmsiTaskServer.Request, on connection: NWConnection) {
        Task {
            guard let model, let asked = AmsiPhoneRelay.picture(request.body),
                  let installed = try? await LocalModelLibrary.availableModels(searchPaths: model.settings.normalized().localModelSearchPaths),
                  installed.contains(where: { $0.repoID == asked.model && $0.capabilities.contains(.imageGeneration) }) else {
                return send(["ok": false, "error": String(localized: "Choose an image model that is installed on the Mac.")], "400 Bad Request", on: connection)
            }
            var forwarded = request
            forwarded.query = ""
            forwarded.body = (try? JSONEncoder().encode(asked)) ?? Data()
            relay(forwarded, to: "/v1/images/generations", on: connection)
        }
    }

    /// A photo of the phone, changed by an image model of this Mac that can edit. The Mac writes the request, as for
    /// `picture`. The photo is in a folder of the door's own for as long as the server works on it.
    private func edit(_ request: AmsiTaskServer.Request, on connection: NWConnection) {
        Task {
            // The body holds up to 32 MB of pictures: reading, checking and writing them is not the main actor's work.
            let body = request.body
            guard let model, let asked = await Task.detached(operation: { AmsiPhoneRelay.edit(body) }).value else {
                return send(["ok": false, "error": String(localized: "Send what to change and the picture itself, as JPEG or PNG.")], "400 Bad Request", on: connection)
            }
            let inline = AmsiNetwork.shared.preferredID != nil
            guard let installed = try? await LocalModelLibrary.availableModels(searchPaths: model.settings.normalized().localModelSearchPaths),
                  installed.contains(where: { (inline || $0.source != .peer) && $0.repoID == asked.asked.model && $0.capabilities.contains(.imageEditing) }) else {
                return send(["ok": false, "error": String(localized: "This image model cannot change a picture. Choose one that can, or take the photo away.")],
                            "400 Bad Request", on: connection)
            }
            var made = asked.asked
            if inline {
                made.image = asked.pictures.map { "data:image/\($0.ending == "jpg" ? "jpeg" : "png");base64," + $0.data.base64EncodedString() }
                var forwarded = request
                forwarded.query = ""
                forwarded.body = (try? JSONEncoder().encode(made)) ?? Data()
                return relay(forwarded, to: "/v1/images/edits", on: connection)
            }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AmsiPhoneEdit-\(UUID().uuidString)")
            let written = await Task.detached {
                Result {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    return try asked.pictures.enumerated().map { index, picture in
                        // The file's name is the door's own; nothing of it comes from the phone.
                        let place = folder.appendingPathComponent("\(index).\(picture.ending)")
                        try picture.data.write(to: place)
                        return place.path
                    }
                }
            }.value
            switch written {
            case .success(let places):
                made.image = places
            case .failure(let error):
                try? FileManager.default.removeItem(at: folder)
                return send(["ok": false, "error": error.localizedDescription], "500 Internal Server Error", on: connection)
            }
            var forwarded = request
            forwarded.query = ""
            forwarded.body = (try? JSONEncoder().encode(made)) ?? Data()
            relay(forwarded, to: "/v1/images/edits", on: connection) { _ = try? FileManager.default.removeItem(at: folder) }
        }
    }

    /// Hands one request of the phone app to `route` of the model server, which starts first when it is off.
    /// `after` runs once, when the answer has ended or could not begin.
    private func relay(_ request: AmsiTaskServer.Request, to route: String, on connection: NWConnection,
                       liveOwner: String? = nil, after: (@Sendable () -> Void)? = nil) {
        guard let model else {
            after?()
            return send(["ok": false, "error": String(localized: "Amsi Lab is not ready yet.")], "503 Service Unavailable", on: connection)
        }
        Task {
            let voice = liveOwner == nil ? nil : voiceConnection
            if voice == nil {
                if !model.isRunning { model.startServer() }
                for _ in 0..<300 where model.generationConnection() == nil { try? await Task.sleep(for: .milliseconds(200)) }
            }
            guard let server = voice ?? model.generationConnection(),
                  var forwarded = AmsiPhoneRelay.request(request, route: route, server: server.baseURL, key: server.apiKey) else {
                after?()
                return send(["ok": false, "error": String(localized: "The Amsi Lab server isn’t running.")], "503 Service Unavailable", on: connection)
            }
            if let liveOwner {
                guard let host = server.baseURL.host, ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) else {
                    return send(["ok": false], "403 Forbidden", on: connection)
                }
                forwarded.setValue(AmsiNetwork.shared.session, forHTTPHeaderField: "X-Amsi-Control")
                forwarded.setValue(liveOwner, forHTTPHeaderField: "X-Amsi-Live-Client")
            }
            let passing = AmsiPhoneRelay(to: connection)
            passing.done = after
            passing.start(forwarded)
        }
    }

    func reply(_ body: Data, _ type: String, status: String = "200 OK", extra: String = "", on connection: NWConnection) {
        connection.send(content: Self.head(status, type, body.count, extra) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    nonisolated private static func head(_ status: String, _ type: String, _ length: Int, _ extra: String) -> Data {
        Data(("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(length)\r\nCache-Control: no-store\r\n" + extra
            + "X-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n").utf8)
    }

    /// A file as the answer, sent in pieces: a film of a gigabyte never stands in memory whole. False, and nothing
    /// sent, when the file cannot be read.
    func reply(file place: URL, _ type: String, extra: String = "", on connection: NWConnection) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: place), let size = try? place.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        connection.send(content: Self.head("200 OK", type, size, extra), completion: .contentProcessed { error in
            Self.pour(error == nil ? size : 0, of: handle, into: connection)
        })
        return true
    }

    /// The next megabyte of a file, read when the one before is out: the phone's pace is the limit. Never more than
    /// the length that was promised, also when the file grew meanwhile.
    nonisolated private static func pour(_ left: Int, of handle: FileHandle, into connection: NWConnection) {
        guard left > 0, let piece = try? handle.read(upToCount: min(1 << 20, left)), !piece.isEmpty else {
            try? handle.close()
            return connection.cancel()
        }
        connection.send(content: piece, completion: .contentProcessed { error in
            pour(error == nil ? left - piece.count : 0, of: handle, into: connection)
        })
    }

    // MARK: Amsi's work for the phone

    /// Starts a task and returns at once. It runs on whether or not the phone stays connected.
    @discardableResult
    func begin(_ text: String, conversation: UUID? = nil) -> Bool {
        guard !AmsiTaskServer.busy else { return false }
        AmsiTaskServer.busy = true
        dialogueExpiry?.cancel()
        if let conversation, isLocalApp {
            if dialogue?.id != conversation { dialogue = Dialogue(id: conversation) }
        } else {
            dialogue = nil
        }
        directions.removeAll()
        AmsiScreen.shared.paused = false
        AmsiScreen.shared.stopped = false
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
                    answerText = try await AmsiTaskServer.run(text, photo: photo, model: model, showScreen: !isLocalApp,
                                                              dialogue: dialogue,
                                                              redirected: { [weak self] in self?.directions.isEmpty == false },
                                                              directions: { [weak self] in self?.takeDirections() },
                                                              isCurrent: { [weak self] in self?.running?.isCancelled == false }, confirm: confirm)
                }
                try Task.checkCancellation()
                dialogue?.record(text, answer: answerText)
                spoken = Self.pieces(of: answerText)
            } catch is CancellationError {
                errorText = String(localized: "Stopped.")
            } catch {
                errorText = error.localizedDescription
            }
            if dialogue != nil {
                dialogueExpiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(900)) } catch { return }
                    self?.dialogue = nil
                }
            }
            ProcessInfo.processInfo.endActivity(awake)
            running = nil
            if isLocalApp { AmsiScreen.shared.paused = false }
            AmsiTaskServer.busy = false
            AmsiScreen.shared.status = ""
        }
        return true
    }

    private func takeDirections() -> String? {
        guard !directions.isEmpty else { return nil }
        defer { directions.removeAll() }
        return directions.joined(separator: "\n")
    }

    /// The brake, asked on the phone. No answer within `wait` is a refusal.
    func confirm(_ summary: String, wait: Duration = .seconds(300)) async -> Bool {
        let id = UUID().uuidString
        question = (id, summary)
        decision = nil
        AmsiScreen.shared.status = isLocalApp ? String(localized: "Waiting for your answer in the app") : String(localized: "Waiting for your answer on the phone")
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
        do { return try await model.prepareAudioAnalysisServer().transcribe(audioData: wav, fileName: "phone.wav", model: id).text }
        // A recording without words is the speaker's to repeat, not a fault of the Mac.
        catch NativAudioTranscriptionError.emptyTranscript { throw AmsiError(String(localized: "No speech detected")) }
    }

    /// An answer in the pieces the voice reads.
    static func pieces(of answer: String) -> [String] {
        // Speech models say Markdown symbols aloud; code is read only when there is nothing else.
        let prose = ChatWorkDocument.translationText(answer)
        let plain = prose.contains(where: \.isLetter) ? prose : ChatWorkDocument.plainText(answer)
        // shortcut: the voice reads the first eight pieces (about 2000 characters), upgrade when answers get longer.
        return Array(ChatResponseSpeech.chunks(of: plain, language: nil).prefix(8))
    }

    /// One piece of the answer in Amsi's voice, the voice the chat speaks with.
    private func speech(_ index: Int) async throws -> Data {
        if let made = voice[index] { return made }
        guard spoken.indices.contains(index) else { throw AmsiError(String(localized: "Amsi Lab is not ready yet.")) }
        let text = spoken[index]
        let data = try await say(text, within: spoken.joined(separator: " "), utterance: dialogue?.exchanges.last?.user)
        if spoken.indices.contains(index), spoken[index] == text { voice[index] = data }
        return data
    }

    /// `text` in Amsi's voice. `whole` is the text it is a piece of, which decides the language and the voice.
    private func say(_ text: String, within whole: String, utterance: String? = nil) async throws -> Data {
        guard let model else { throw AmsiError(String(localized: "Amsi Lab is not ready yet.")) }
        let preparation = ChatSpeechPreparation.automatic(using: model).speaking(whole, utterance: utterance)
        var settings = model.clientSettings
        let chosen = try await preparation.resolveModel(settings)
        if !chosen.isInstalled { try await preparation.downloadModel(chosen, settings) }
        try await preparation.prepareServer(settings)
        settings = model.clientSettings
        return try await NativAudioClient(baseURL: settings.serverBaseURL, apiKey: settings.serverAPIKey)
            .synthesize(text: text, model: chosen.id, language: ChatResponseSpeech.language(of: whole, model: chosen.id))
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
                Text("Scan this code in the Amsi Lab app on your phone, or with the phone's camera. The phone must be on your Tailscale network.")
                    .multilineTextAlignment(.center)
                Text("The code works once, for two minutes.").font(.callout).foregroundStyle(.secondary)
            } else if phone.appKeys.kept {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green).accessibilityHidden(true)
                Text("Your phone's app is connected.").font(.headline)
                ForEach(phone.appKeys.devices, id: \.id) { device in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(verbatim: device.name)
                            Text(phone.hands[device.id]?.known == true ? "Can give Amsi tasks until Amsi Lab quits" : "Needs a new code for Amsi")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Disconnect") { phone.disconnect(device: device.id) }.controlSize(.small)
                            .accessibilityLabel(Text("Disconnect \(device.name)"))
                    }
                }
                Text("An app reaches your models and chats until you disconnect it. For Amsi and for tools it needs a new code after Amsi Lab restarts.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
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
                Button("Disconnect All") { phone.disconnect() }.disabled(phone.opening)
                Button("New Code") { phone.connect(model) }.disabled(phone.opening)
            }
        }
        .padding(20)
        .frame(width: 340)
        .frame(minHeight: 380)
    }
}
