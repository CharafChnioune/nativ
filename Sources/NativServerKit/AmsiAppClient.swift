import CryptoKit
import Foundation

/// A Mac app can use this file and AmsiPhoneWire.swift directly. No model runtime or UI dependency.
public struct AmsiAppClient: Sendable {
    public enum Scope: String, Sendable { case models, computer, workspace }
    public struct Failure: LocalizedError, Sendable {
        public let status: Int
        public let errorDescription: String?
        init(_ status: Int, _ message: String) { self.status = status; errorDescription = message }
    }
    public struct Question: Decodable, Sendable {
        public let id: String
        public let text: String
    }
    public struct State: Decodable, Sendable {
        public let busy, paused: Bool
        public let status, heard, answer, error: String
        public let question: Question?
        public let voice: Int
        public let photo: Bool
    }

    private static let prefix = "/v1/amsi/apps/"
    private let signer = P256.Signing.PrivateKey()
    private let name: String
    private let scope: Scope
    private let base: URL
    private let serverKey: String?
    private let bootstrap: String?
    private let direct: Bool

    /// Supply the origin of the embedded model API, or omit it to use the native listener even when
    /// inference is stopped. A sandboxed app can use the server URL and API key without reading a file.
    public init(name: String, scope: Scope, server: URL? = nil, apiKey: String? = nil, descriptor: URL? = nil) throws {
        self.name = name
        self.scope = scope
        self.direct = server == nil
        self.serverKey = apiKey?.isEmpty == false ? apiKey : nil
        if let server, serverKey != nil {
            base = server
            bootstrap = nil
        } else {
            struct Listener: Decodable { let port: UInt16; let key: String }
            let file = descriptor ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/io.github.charafchnioune.nativ/AmsiTask.json")
            let listener = try JSONDecoder().decode(Listener.self, from: Data(contentsOf: file))
            guard listener.port > 0 else { throw Failure(0, "Start Amsi Lab first.") }
            base = server ?? URL(string: "http://127.0.0.1:\(listener.port)")!
            bootstrap = listener.key
        }
        guard ["http", "https"].contains(base.scheme), ["127.0.0.1", "localhost", "[::1]", "::1"].contains(base.host),
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil, base.path.isEmpty || base.path == "/" else {
            throw Failure(0, "Use a loopback server origin.")
        }
    }

    /// Show this in your own trusted UI before connecting, so the user can compare it with the Mac.
    public var mark: String {
        let hex = SHA256.hash(data: signer.publicKey.x963Representation).prefix(10).map { String(format: "%02X", $0) }.joined()
        return stride(from: 0, to: 20, by: 4).map { String(hex.dropFirst($0).prefix(4)) }.joined(separator: "-")
    }

    private func make(_ method: String, _ path: String, key: String?, body: Data, type: String) throws -> URLRequest {
        let target = Self.prefix + path
        guard ["GET", "POST", "DELETE"].contains(method), !path.hasPrefix("/"), !path.contains("#"),
              !path.contains(".."), !path.contains("\\"), let url = URL(string: target, relativeTo: base)?.absoluteURL,
              url.host == base.host, url.port == base.port, url.scheme == base.scheme else { throw Failure(0, "Invalid app route.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3600)
        request.httpMethod = method
        if !body.isEmpty {
            request.httpBody = body
            request.setValue(type, forHTTPHeaderField: "Content-Type")
        }
        if let credential = direct ? key : serverKey { request.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization") }
        if !direct, let key { request.setValue(key, forHTTPHeaderField: "X-Amsi-Key") }
        return request
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    private static let http: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private static func fetch(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await http.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let error = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            throw Failure(code, (error?["error"] as? String) ?? "Amsi Lab returned HTTP \(code).")
        }
        return data
    }

    public func connect() async throws -> Session {
        struct Grant: Decodable { let key, pairing, mark, scope: String }
        let body = try JSONEncoder().encode(["name": name, "scope": scope.rawValue, "sign": signer.publicKey.x963Representation.base64EncodedString()])
        let result = try await Self.fetch(make("POST", "connect", key: bootstrap, body: body, type: "application/json"))
        let grant = try JSONDecoder().decode(Grant.self, from: result)
        guard grant.mark == mark, grant.scope == scope.rawValue else { throw Failure(403, "The app identity or permission changed.") }
        return Session(client: self, key: grant.key, pairing: grant.pairing)
    }

    public struct Session: Sendable {
        fileprivate let client: AmsiAppClient
        fileprivate let key, pairing: String

        /// For large files or streaming use this request with URLSession.bytes(for:) or download(for:).
        /// Make a new request for every retry. The signature is single-use.
        public func request(_ method: String, _ path: String, body: Data = Data(), type: String = "application/json",
                            headers: [String: String] = [:]) throws -> URLRequest {
            var request = try client.make(method, path, key: key, body: body, type: type)
            for (field, value) in headers {
                guard AmsiPhoneWire.appHeaders.contains(field.lowercased()), !value.contains("\n"), !value.contains("\r") else {
                    throw Failure(0, "Unsupported app header.")
                }
                request.setValue(value, forHTTPHeaderField: field)
            }
            let time = String(Int(Date().timeIntervalSince1970)), nonce = UUID().uuidString
            guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
                throw Failure(0, "Invalid app URL.")
            }
            let query = components.percentEncodedQuery ?? ""
            let target = AmsiPhoneWire.appTarget(path: components.percentEncodedPath, query: query) { request.value(forHTTPHeaderField: $0) }
            let signed = AmsiPhoneWire.request(pairing: pairing, method: method, path: target, time: time, nonce: nonce, body: body)
            let signature = try client.signer.signature(for: signed).rawRepresentation.base64EncodedString()
            request.setValue(time, forHTTPHeaderField: "X-Amsi-Time")
            request.setValue(nonce, forHTTPHeaderField: "X-Amsi-Nonce")
            request.setValue(signature, forHTTPHeaderField: "X-Amsi-Sign")
            return request
        }

        public func send(_ method: String, _ path: String, body: Data = Data(), type: String = "application/json",
                         headers: [String: String] = [:]) async throws -> Data {
            try await AmsiAppClient.fetch(request(method, path, body: body, type: type, headers: headers))
        }

        public func start(_ text: String) async throws {
            _ = try await send("POST", "computer/task", body: JSONEncoder().encode(["text": text]))
        }

        /// Reuse an ID for spoken follow-ups. A different ID or a one-off task clears the context.
        public func start(_ text: String, conversation: UUID) async throws {
            let body = try JSONEncoder().encode(["text": text, "conversation": conversation.uuidString])
            _ = try await send("POST", "computer/task", body: body)
        }

        /// Transcription alone never performs a computer action.
        public func hear(_ wav: Data) async throws -> String {
            struct Transcript: Decodable { let text: String }
            let result = try await send("POST", "hear", body: wav, type: "audio/wav")
            return try JSONDecoder().decode(Transcript.self, from: result).text
        }

        /// Raw 24 kHz mono PCM, signed 16-bit little-endian. Cancel bytes.task to stop synthesis.
        public func speakStream(_ text: String, model: String = "gradium/phonon-40m-nl",
                                requireMacBookPro: Bool = false, allowLocalFallback: Bool = true) async throws -> URLSession.AsyncBytes {
            let body = try JSONSerialization.data(withJSONObject: [
                "text": text, "model": model, "stream": true,
                "require_macbook_pro": requireMacBookPro, "allow_local_fallback": allowLocalFallback
            ])
            return try await stream("speak", body: body, audio: true)
        }

        /// Read bytes.lines while posting signed events. The first line carries the session ID and host.
        public func realtime(_ settings: Data = Data("{}".utf8)) async throws -> URLSession.AsyncBytes {
            try await stream("realtime", body: settings, audio: false)
        }

        public func event(_ data: Data, sessionID: String) async throws {
            guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure(0, "Send a JSON event.")
            }
            object["session_id"] = sessionID
            _ = try await send("POST", "realtime/events", body: JSONSerialization.data(withJSONObject: object))
        }

        private func stream(_ path: String, body: Data, audio: Bool) async throws -> URLSession.AsyncBytes {
            let request = try request("POST", path, body: body)
            let (bytes, response) = try await AmsiAppClient.http.bytes(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                defer { bytes.task.cancel() }
                var data = Data()
                for try await byte in bytes.prefix(8192) { data.append(byte) }
                let error = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                throw Failure(http.statusCode, (error?["error"] as? String) ?? "Amsi Lab returned HTTP \(http.statusCode).")
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.mimeType == (audio ? "audio/pcm" : "application/x-ndjson"),
                  !audio || (http.value(forHTTPHeaderField: "X-Amsi-Audio-Format") == "pcm_s16le"
                    && http.value(forHTTPHeaderField: "X-Amsi-Sample-Rate") == "24000"
                    && http.value(forHTTPHeaderField: "X-Amsi-Channels") == "1") else {
                bytes.task.cancel()
                throw Failure((response as? HTTPURLResponse)?.statusCode ?? 0, "Amsi Lab could not open the voice stream.")
            }
            return bytes
        }

        public func voice(part: Int) async throws -> Data {
            try await send("GET", "computer/voice/\(part)")
        }

        public func state() async throws -> State {
            try JSONDecoder().decode(State.self, from: await send("GET", "computer/state"))
        }

        /// Present question.text in full. Only call this with the user's explicit decision.
        public func answer(_ question: Question, allow: Bool) async throws {
            let digest = SHA256.hash(data: Data(question.text.utf8)).map { String(format: "%02x", $0) }.joined()
            let data = try JSONSerialization.data(withJSONObject: ["id": question.id, "shown": digest, "ok": allow])
            _ = try await send("POST", "computer/answer", body: data)
        }

        public func disconnect() async throws { _ = try await send("POST", "disconnect") }
    }
}
