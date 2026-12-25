import AppKit
import Foundation
import NativServerKit
import Network

/// Local applications use the same operations as the signed mobile client, each with its own
/// task, confirmations, chat engine and credentials. Only the user's stores and hardware are shared.
@MainActor
final class AmsiAppAPI {
    typealias Request = AmsiTaskServer.Request
    nonisolated static let prefix = "/v1/amsi/apps/"

    enum Scope: String, Codable, CaseIterable {
        case models, computer, workspace

        var title: String {
            switch self {
            case .models: String(localized: "Access to models")
            case .computer: String(localized: "Computer control")
            case .workspace: String(localized: "Full workspace access")
            }
        }

        var warning: String {
            switch self {
            case .models:
                String(localized: "Use chat, voice and image models and read or create music and video in your media library.")
            case .computer:
                String(localized: "View both screens, control your Mac and confirm sensitive steps in the other app.")
            case .workspace:
                String(localized: "Full access including both screens, computer control, models, tools, files, chats, recordings and schedules. The app can change or delete data and confirm sensitive steps.")
            }
        }

        /// Translate only known routes. Never expose the phone's pairing protocol or generic forwarding.
        func route(_ method: String, _ path: String) -> String? {
            guard path.hasPrefix(AmsiAppAPI.prefix), !path.contains("//"), !path.contains(".."),
                  !path.contains("%"), !path.contains("\\") else { return nil }
            let name = "/" + path.dropFirst(AmsiAppAPI.prefix.count)
            if name == "/disconnect", method == "POST" { return name }
            if self != .models {
                if name.hasPrefix("/computer/") {
                    let operation = String(name.dropFirst("/computer".count))
                    if method == "GET" && (["/state", "/frame/amsi", "/frame/mine"].contains(operation)
                        || (operation.hasPrefix("/voice/") && Int(operation.dropFirst(7)) != nil)) { return operation }
                    if method == "POST", ["/task", "/photo", "/say", "/answer", "/pause", "/resume", "/steer", "/stop"].contains(operation) {
                        return operation
                    }
                }
            }
            if method == "POST", ["/hear", "/speak"].contains(name) { return name }
            if self != .computer {
                if method == "POST", ["/realtime", "/realtime/events", "/api/v1/audio/speech"].contains(name) {
                    return name
                }
                if method == "GET", name == "/app" { return name }
                if method == "POST", ["/chat/v1/chat/completions", "/api/v1/images/generations", "/api/v1/images/edits"].contains(name) {
                    return name
                }
                if AmsiPhoneRelay.route(method, name) != nil { return name }
            }
            if self == .workspace {
                if method == "POST", name == "/model" { return name }
                if ["GET", "POST", "DELETE"].contains(method), name.hasPrefix("/mac/") { return name }
            }
            return nil
        }
    }

    struct Offer: Decodable {
        let name: String
        let scope: Scope
        let sign: String

        var mark: String { AmsiTaskServer.mark(sign) }

        static func parse(_ body: Data) -> (Offer, AmsiPhoneHands)? {
            guard let offer = try? JSONDecoder().decode(Self.self, from: body), (1...48).contains(offer.name.count),
                  offer.name == offer.name.trimmingCharacters(in: .whitespacesAndNewlines),
                  offer.name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || " .-_".unicodeScalars.contains($0) }),
                  let key = Data(base64Encoded: offer.sign), let trusted = AmsiPhoneHands(key) else { return nil }
            return (offer, trusted)
        }
    }

    private struct Session {
        let name: String
        let scope: Scope
        let client: AmsiPhone
        var connections: [NWConnection] = []
    }

    private var sessions: [String: Session] = [:]
    private var pending: AmsiPairingPanel?
    private var epoch = UUID()
    var configure: (AmsiPhone, Scope) -> Void = { _, _ in }
    var consent: ((Offer) -> Bool)?
    var present: (AmsiPairingPanel) -> Void = { $0.show() }

    private func ask(_ offer: Offer, on connection: NWConnection, reply: @escaping (Bool) -> Void) {
        if let consent { return reply(consent(offer)) }
        let panel = AmsiPairingPanel(name: offer.name, mark: offer.mark, scope: offer.scope.title,
                                     warning: offer.scope.warning) { [weak self] accepted in
            self?.pending = nil
            reply(accepted)
        }
        pending = panel
        // Pairing is one request per connection. Never keep a stale code on screen after the caller leaves.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak panel] _, _, _, _ in
            Task { @MainActor in panel?.finish() }
        }
        present(panel)
    }

    var connected: [(id: String, label: String)] {
        sessions.map { ($0.key, "\($0.value.name) · \($0.value.scope.rawValue)") }.sorted { $0.1 < $1.1 }
    }

    func disconnect(_ id: String) {
        guard let session = sessions.removeValue(forKey: id) else { return }
        session.client.quit()
        for connection in session.connections { connection.cancel() }
    }

    func close() {
        epoch = UUID()
        pending?.finish()
        for id in Array(sessions.keys) { disconnect(id) }
    }

    func finished(_ connection: NWConnection) {
        for id in Array(sessions.keys) { sessions[id]?.connections.removeAll { $0 === connection } }
    }

    private func sessionID(_ key: String) -> String? {
        sessions.first { $0.value.client.appKeys.device(key) == $0.key }?.key
    }

    func limit(_ request: Request) -> Int {
        guard let id = sessionID(request.key), let session = sessions[id],
              let path = session.scope.route(request.method, request.path) else { return 65_536 }
        return AmsiPhone.limit(path: path, caller: .app)
    }

    func handle(_ request: Request, port: UInt16, bootstrap: String, model: NativModel, on connection: NWConnection) {
        func send(_ body: [String: Any], _ status: String = "200 OK") {
            AmsiPhone.shared.send(body, status, on: connection)
        }
        func fail(_ message: String, _ status: String = "403 Forbidden") {
            send(["ok": false, "error": message], status)
        }
        guard port > 0, request.host == "127.0.0.1:\(port)", request.headers["origin"] == nil,
              request.headers["transfer-encoding"] == nil, !request.path.contains("#") else { return fail("Local applications only.") }
        if request.path == Self.prefix + "capabilities", request.method == "GET" {
            return send(["ok": true, "version": 1, "prefix": Self.prefix, "signature": "P-256/SHA-256",
                         "scopes": Scope.allCases.map(\.rawValue),
                         "conversation": ["field": "conversation", "turns": 6, "idle_seconds": 900],
                         "computer": ["task", "say", "photo", "state", "frame/amsi", "frame/mine", "steer", "pause", "resume", "answer", "stop", "voice"],
                         "models": ["chat", "images", "music", "video", "hear", "speak", "realtime"],
                         "speak": ["stream": true, "format": "pcm_s16le", "sample_rate": 24000, "channels": 1],
                         "realtime": ["transport": "ndjson", "events": "realtime/events",
                                      "input_rate": 16000, "output_rate": 24000, "format": "pcm_s16le", "channels": 1,
                                      "tools": true, "interrupt": "response.cancel", "allow_local_fallback": true,
                                      "require_macbook_pro": true,
                                      "default_model": "abliter8-ai/lfm3-2b-omni-abliter8-mlx",
                                      "models": ["abliter8-ai/lfm3-2b-omni-abliter8-mlx", "LiquidAI/LFM3-Omni-2B"]],
                         "workspace": ["chats", "models", "voice", "recordings", "documents", "routines", "teams", "files", "knowledge", "status", "video"]])
        }
        if request.path == Self.prefix + "connect", request.method == "POST" {
            guard !bootstrap.isEmpty, request.key == bootstrap else { return fail("Missing application access key.", "401 Unauthorized") }
            guard pending == nil, sessions.count < 8 else { return fail("Finish pairing or disconnect another app.", "409 Conflict") }
            guard let (offer, trusted) = Offer.parse(request.body) else { return fail("Send name, scope and a P-256 public key in sign.", "400 Bad Request") }
            let started = epoch
            return ask(offer, on: connection) { [weak self, weak model] allowed in
                guard let self, let model, allowed, self.epoch == started else { return fail("Access declined.") }
                let client = AmsiPhone(localApp: true)
                let id = UUID().uuidString
                guard let key = try? client.openLocalApp(trusted, id: id, name: offer.name, model: model) else {
                    return fail("Could not open session.", "500 Internal Server Error")
                }
                self.configure(client, offer.scope)
                self.sessions[id] = Session(name: offer.name, scope: offer.scope, client: client)
                return send(["ok": true, "key": key, "pairing": trusted.pairing, "scope": offer.scope.rawValue, "mark": offer.mark])
            }
        }
        guard let id = sessionID(request.key), let session = sessions[id] else { return fail("Connect this app first.", "401 Unauthorized") }
        guard session.client.verifyLocalApp(request) == id else { return fail("Invalid or expired request signature.") }
        guard let path = session.scope.route(request.method, request.path) else { return fail("Route outside the approved scope.") }
        if path == "/disconnect" {
            disconnect(id)
            return send(["ok": true])
        }
        guard session.connections.count < 16 else { return fail("Too many open requests.", "429 Too Many Requests") }
        sessions[id]?.connections.append(connection)
        var forwarded = request
        forwarded.path = path
        session.client.serve(forwarded, caller: .app, device: id, known: true, signed: true, on: connection)
    }
}
