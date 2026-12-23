import CryptoKit
import Foundation
import Network

// What the phone app holds: two credentials for two kinds of trust.
//
// `AmsiPhoneKey` is a key whose hash this Mac keeps in a file, so the app reaches the models again after Amsi Lab
// restarts. It opens only what every program on this Mac can reach already: the model server.
//
// `AmsiPhoneHands` is the phone's own signing key. It opens Amsi: tasks, the screens and the brake. This Mac keeps
// it in memory only, as the task door does with its allowed senders: a list on disk is a list another program can
// replace. Whoever carries a signed request, Tailscale's forward included, can neither make one up nor change one.

/// The phone app's key for the models. It outlives Amsi Lab.
struct AmsiPhoneKey {
    let file: URL
    private var hash: Data?

    init(file: URL) {
        self.file = file
        hash = (try? Data(contentsOf: file)).flatMap { $0.count == 32 ? $0 : nil }
    }

    var kept: Bool { hash != nil }

    func holds(_ key: String) -> Bool { hash.map { AmsiPhone.Pairing.same(AmsiPhone.Pairing.hash(key), $0) } ?? false }

    /// A new key for the app; an earlier one stops working. The file holds only its hash.
    mutating func renew() throws -> String {
        let key = AmsiPhone.Pairing.random(), fresh = AmsiPhone.Pairing.hash(key)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fresh.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        hash = fresh
        return key
    }

    mutating func forget() {
        try? FileManager.default.removeItem(at: file)
        hash = nil
    }
}

/// The phone app's signing key for this run of Amsi Lab, and the requests it has signed.
struct AmsiPhoneHands {
    private var key: P256.Signing.PublicKey?
    private var seen: [String: Date] = [:]

    init() {}

    /// Nil when `key` is not a P-256 public key in the X9.63 form.
    init?(_ key: Data) {
        guard let parsed = try? P256.Signing.PublicKey(x963Representation: key) else { return nil }
        self.key = parsed
    }

    var known: Bool { key != nil }

    /// What the phone signs: the request with its body, a time and a number used once.
    static func message(method: String, path: String, time: String, nonce: String, body: Data) -> Data {
        Data("\(method)\n\(path)\n\(time)\n\(nonce)\n".utf8) + Data(SHA256.hash(data: body))
    }

    /// True for a request this phone signed within the last two minutes, and only the first time it arrives.
    mutating func signed(_ request: AmsiTaskServer.Request, now: Date = Date()) -> Bool {
        guard let key, let time = request.headers["x-amsi-time"], let stamp = TimeInterval(time),
              abs(stamp - now.timeIntervalSince1970) <= 120,
              let nonce = request.headers["x-amsi-nonce"], (16...64).contains(nonce.count), seen[nonce] == nil,
              let raw = request.headers["x-amsi-sign"].flatMap({ Data(base64Encoded: $0) }),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: raw),
              key.isValidSignature(signature, for: Self.message(method: request.method, path: request.path, time: time, nonce: nonce, body: request.body))
        else { return false }
        seen = seen.filter { $0.value > now }
        seen[nonce] = now.addingTimeInterval(300)
        return true
    }
}

/// Passes one request of the phone app to the model server and the answer back as it comes: a chat streams, and a
/// phone that goes away ends the generation (the server stops a stream that is dropped, not an answer in one piece).
final class AmsiPhoneRelay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// The parts of the model server the phone app may reach. Its control routes are not among them: a request
    /// that comes through this door looks local to the server.
    static func path(_ path: String) -> String? {
        guard path.hasPrefix("/api/") else { return nil }
        let rest = String(path.dropFirst(4))
        guard !rest.contains(".."), !rest.contains("//"),
              rest.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII || "/_.-".unicodeScalars.contains($0) }) else { return nil }
        let open = ["/health", "/v1/models", "/v1/chat/completions", "/v1/responses", "/v1/embeddings", "/v1/rerank",
                    "/v1/audio/", "/v1/images/", "/v1/music/", "/v1/video/"]
        return open.contains { $0.hasSuffix("/") ? rest.hasPrefix($0) : rest == $0 || rest.hasPrefix($0 + "/") } ? rest : nil
    }

    /// The request for the server: the phone's own headers that the server reads, and the server's key in place of the phone's.
    static func request(_ request: AmsiTaskServer.Request, server: URL, key: String) -> URLRequest? {
        guard let path = path(request.path),
              request.query.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "%&=._~+,:@/-".unicodeScalars.contains($0)) }),
              let url = URL(string: server.absoluteString + path + (request.query.isEmpty ? "" : "?" + request.query)) else { return nil }
        var forwarded = URLRequest(url: url)
        forwarded.httpMethod = request.method
        forwarded.httpBody = request.body.isEmpty ? nil : request.body
        for name in ["content-type", "accept", "x-nativ-store-id", "x-mlx-continuation", "x-apc-tenant", "last-event-id"] {
            if let value = request.headers[name] { forwarded.setValue(value, forHTTPHeaderField: name) }
        }
        forwarded.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        // The answer goes on byte for byte, with the length the server gave.
        forwarded.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return forwarded
    }

    private let connection: NWConnection
    private var session: URLSession?
    private var answered = false

    init(to connection: NWConnection) {
        self.connection = connection
    }

    func start(_ request: URLRequest) {
        let configuration = URLSessionConfiguration.ephemeral
        // A picture or a film can take minutes before its first byte.
        configuration.timeoutIntervalForRequest = 3_600
        configuration.timeoutIntervalForResource = 86_400
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.dataTask(with: request)
        // The phone sends nothing more on this connection, so the next thing to arrive is its end.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [connection] _, _, _, _ in
            task.cancel()
            connection.cancel()
        }
        task.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        var head = "HTTP/1.1 \(http?.statusCode ?? 502) Relayed\r\n"
        for name in ["Content-Type", "Content-Length", "Content-Disposition", "X-MLX-Continuation"] {
            if let value = http?.value(forHTTPHeaderField: name) { head += "\(name): \(value)\r\n" }
        }
        head += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
        answered = true
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        connection.send(content: data, completion: .contentProcessed { error in if error != nil { dataTask.cancel() } })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if !answered {
            let body = Data(#"{"ok":false,"error":"The Amsi Lab server did not answer."}"#.utf8)
            let head = "HTTP/1.1 502 Bad Gateway\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in })
        }
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in connection.cancel() })
        session.finishTasksAndInvalidate()
        self.session = nil
    }
}
