import CryptoKit
import Foundation
import ImageIO
import NativServerKit
import Network

// What the phone app holds: two credentials for two kinds of trust.
//
// `AmsiPhoneKeys` holds, for each device, a key whose hash this Mac keeps in a file, so the app reaches the models
// again after Amsi Lab restarts. It opens only what every program on this Mac can reach already: the model server
// and what Amsi Lab keeps in files.
//
// `AmsiPhoneHands` is the phone's own signing key. It opens Amsi: tasks, the screens and the brake. This Mac keeps
// it in memory only, as the task door does with its allowed senders: a list on disk is a list another program can
// replace. Whoever carries a signed request, Tailscale's forward included, can neither make one up nor change one.

/// The phone apps' keys for the models, one for each device. They outlive Amsi Lab.
struct AmsiPhoneKeys {
    /// `id` names the device by its signing key, so a device that pairs again takes the place of itself.
    struct Device: Codable, Equatable {
        var id: String
        var name: String
        var hash: Data
    }

    // Local app sessions keep their own credentials in memory, separate from paired devices.
    let file: URL?
    private(set) var devices: [Device]

    init(file: URL?) {
        self.file = file
        devices = file.flatMap { try? JSONDecoder().decode([Device].self, from: Data(contentsOf: $0)) } ?? []
    }

    var kept: Bool { !devices.isEmpty }

    /// The device that holds `key`.
    func device(_ key: String) -> String? {
        let hash = AmsiPhone.Pairing.hash(key)
        return devices.first { AmsiPhone.Pairing.same(hash, $0.hash) }?.id
    }

    /// A new key for a device; its earlier one stops working. The file holds only hashes.
    mutating func renew(id: String, name: String) throws -> String {
        let key = AmsiPhone.Pairing.random()
        // Eight devices at most: the oldest goes.
        try write(Array((devices.filter { $0.id != id } + [Device(id: id, name: name, hash: AmsiPhone.Pairing.hash(key))]).suffix(8)))
        return key
    }

    /// Forgets one device, or all of them. False when the file could not follow: it would let the device back in
    /// at the next start.
    @discardableResult
    mutating func forget(_ id: String? = nil) -> Bool {
        // In memory first, whatever the disk does: for this run the device is out.
        devices = id.map { id in devices.filter { $0.id != id } } ?? []
        guard let file else { return true }
        if (try? write(devices)) != nil { return true }
        // The shorter list cannot be kept, so no list is: at the next start every device pairs again.
        if (try? FileManager.default.removeItem(at: file)) != nil || (try? Data().write(to: file)) != nil { return true }
        return !FileManager.default.fileExists(atPath: file.path)
    }

    private mutating func write(_ next: [Device]) throws {
        guard let file else { devices = next; return }
        if next.isEmpty {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        } else {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        devices = next
    }
}

/// The phone app's signing key for this run of Amsi Lab, and the requests it has signed.
struct AmsiPhoneHands {
    private var key: P256.Signing.PublicKey?
    private var seen: [String: Date] = [:]
    /// The name of this pairing, which the phone signs along. A request signed for an earlier pairing, or for
    /// another Mac, is worth nothing here, also when the phone kept its key.
    let pairing = AmsiPhone.Pairing.random()

    init() {}

    /// Nil when `key` is not a P-256 public key in the X9.63 form.
    init?(_ key: Data) {
        guard let parsed = try? P256.Signing.PublicKey(x963Representation: key) else { return nil }
        self.key = parsed
    }

    var known: Bool { key != nil }

    /// True for a request this phone signed within the last two minutes, and only the first time it arrives.
    mutating func signed(_ request: AmsiTaskServer.Request, now: Date = Date()) -> Bool {
        guard let key, let time = request.headers["x-amsi-time"], let stamp = TimeInterval(time),
              abs(stamp - now.timeIntervalSince1970) <= 120,
              let nonce = request.headers["x-amsi-nonce"], (16...64).contains(nonce.count), seen[nonce] == nil,
              let raw = request.headers["x-amsi-sign"].flatMap({ Data(base64Encoded: $0) }),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: raw),
              key.isValidSignature(signature, for: AmsiPhoneWire.request(pairing: pairing, method: request.method, path: request.path, time: time,
                                                                         nonce: nonce, body: request.body))
        else { return false }
        seen = seen.filter { $0.value > now }
        seen[nonce] = now.addingTimeInterval(300)
        return true
    }
}

/// Passes one request of the phone app to the model server and the answer back as it comes: a chat streams, and a
/// phone that goes away ends the generation (the server stops a stream that is dropped, not an answer in one piece).
final class AmsiPhoneRelay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// What of the model server the phone app may ask, route by route. `*` stands for one name.
    /// Not among them: the server's controls and settings, loading a model by a path, and the media runtimes.
    /// A request that comes through this door looks local to the server. A chat turn and a picture are not here
    /// either: those routes take a model by its path, so the Mac writes the request (`converse`, `picture`, `edit`).
    /// Music and video name a profile of the server's own list, and their inputs are files the server already holds.
    private static let routes: [(method: String, pattern: String)] = [("GET", "/health"), ("GET", "/v1/models")] + ["music", "video"].flatMap { kind in
        [("GET", "info"), ("GET", "models"), ("GET", "sessions"), ("POST", "sessions"), ("GET", "generations"), ("POST", "generations"),
         ("GET", "generations/*"), ("GET", "generations/*/events"), ("POST", "generations/*/cancel"),
         ("GET", "assets/*"), ("GET", "assets/*/content"), ("GET", "assets/*/poster")].map { ($0.0, "/v1/\(kind)/\($0.1)") }
    }

    /// The server's route for a request to `/api/…`, or nil when the phone app has no business there.
    static func route(_ method: String, _ path: String) -> String? {
        guard path.hasPrefix("/api/") else { return nil }
        let rest = String(path.dropFirst(4)), names = rest.split(separator: "/", omittingEmptySubsequences: false)
        // A name is letters, digits, "_" and "-", with dots inside only: no "..", no "%", nothing a server could read as another route.
        guard names.dropFirst().allSatisfy({ name in
            !name.isEmpty && !name.hasPrefix(".") && !name.hasSuffix(".") && !name.contains("..")
                && name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_.-".unicodeScalars.contains($0)) }
        }) else { return nil }
        let allowed = routes.contains { route in
            let pattern = route.pattern.split(separator: "/", omittingEmptySubsequences: false)
            return route.method == method && pattern.count == names.count && zip(pattern, names).allSatisfy { $0 == "*" || $0 == $1 }
        }
        return allowed ? rest : nil
    }

    /// True for a body that brings its media along. The server would fetch an address and open a path by itself,
    /// on this Mac: the same rule as `allowed_media` for a paired Mac (nativ_routing.py). Only JSON passes.
    static func inline(_ body: Data) -> Bool {
        guard !body.isEmpty else { return true }
        guard let value = try? JSONSerialization.jsonObject(with: body) else { return false }
        return inline(value)
    }

    private static func inline(_ value: Any) -> Bool {
        if let list = value as? [Any] { return list.allSatisfy(inline) }
        guard let object = value as? [String: Any] else { return true }
        return object.allSatisfy { name, item in
            if ["adapter_path", "adapter", "trust_remote_code", "file_id", "file_path", "model_path", "draft_model", "ref_audio_path",
                "output_path", "output_dir", "prompt_expansion_model", "prompt_cache_file", "tools_server"].contains(name) { return false }
            if name == "response_format", item as? String == "path" { return false }
            // One of them or a list of them: each must come inside the request.
            if ["url", "image_url", "audio_url", "video_url", "file_url", "image", "ref_audio", "audio", "video"].contains(name),
               (item as? [Any] ?? [item]).contains(where: { ($0 as? String).map { !$0.hasPrefix("data:") } ?? false }) { return false }
            return inline(item)
        }
    }

    /// The picture the phone asks for, as the Mac's own image page would ask: the prompt, the model by its name
    /// and the measures, within the server's bounds. The answer holds the picture; nothing is written on the Mac.
    static func picture(_ body: Data) -> MLXImageGenerationRequest? {
        guard let asked = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let prompt = asked["prompt"] as? String, !prompt.isEmpty, let model = asked["model"] as? String else { return nil }
        func whole(_ name: String, _ range: ClosedRange<Int>) -> Int? { (asked[name] as? Int).map { min(max($0, range.lowerBound), range.upperBound) } }
        return MLXImageGenerationRequest(model: model, prompt: prompt, n: whole("n", 1...4) ?? 1, width: whole("width", 256...2048) ?? 1024,
                                         height: whole("height", 256...2048) ?? 1024, steps: whole("steps", 1...100), seed: asked["seed"] as? Int,
                                         guidance: (asked["guidance"] as? NSNumber)?.doubleValue)
    }

    /// "jpg" or "png" for bytes that are such a picture, of a size this Mac opens; nil for anything else.
    static func ending(of picture: Data) -> String? {
        // The first bytes decide, before any reader runs: ImageIO would try every format it knows on bytes from the phone.
        let jpeg = picture.starts(with: [0xFF, 0xD8, 0xFF]), type = jpeg ? "public.jpeg" : "public.png"
        guard jpeg || picture.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
              let source = CGImageSourceCreateWithData(picture as CFData, [kCGImageSourceTypeIdentifierHint: type] as CFDictionary),
              CGImageSourceGetType(source) as String? == type,
              // The measures come from the header: the picture itself is not opened here.
              let measures = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = measures[kCGImagePropertyPixelWidth] as? Int, let height = measures[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, max(width, height) <= 8192 else { return nil }
        return jpeg ? "jpg" : "png"
    }

    /// A picture to edit, asked as `picture` is. The pictures come inside the request, as `data:` with a JPEG or a
    /// PNG: an address or a path would be opened by the server, on this Mac. The door writes them to files of its
    /// own and names those in `image`, because the server opens a picture by its path.
    static func edit(_ body: Data) -> (asked: MLXImageEditRequest, pictures: [(data: Data, ending: String)])? {
        guard let made = picture(body), let sent = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["image"] as? [String],
              (1...4).contains(sent.count) else { return nil }
        let pictures = sent.compactMap { text -> (data: Data, ending: String)? in
            guard text.hasPrefix("data:"), let comma = text.firstIndex(of: ","), text[..<comma].hasSuffix(";base64"),
                  let data = Data(base64Encoded: String(text[text.index(after: comma)...])), let kind = ending(of: data) else { return nil }
            return (data: data, ending: kind)
        }
        guard pictures.count == sent.count else { return nil }
        return (MLXImageEditRequest(model: made.model, prompt: made.prompt, image: [], n: made.n, width: made.width, height: made.height,
                                    steps: made.steps, seed: made.seed, guidance: made.guidance), pictures)
    }

    /// The request for `route` of the server: the phone's own headers that the server reads, and the server's key in place of the phone's.
    static func request(_ request: AmsiTaskServer.Request, route: String, server: URL, key: String) -> URLRequest? {
        guard request.query.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "%&=._~+,:@/-".unicodeScalars.contains($0)) }),
              let url = URL(string: server.absoluteString + route + (request.query.isEmpty ? "" : "?" + request.query)) else { return nil }
        var forwarded = URLRequest(url: url)
        forwarded.httpMethod = request.method
        if !request.body.isEmpty {
            // `inline` let only JSON through; the server must read it as that, whatever the phone called it.
            forwarded.httpBody = request.body
            forwarded.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for name in ["accept", "x-nativ-store-id", "idempotency-key", "x-mlx-continuation", "x-apc-tenant", "last-event-id"] {
            if let value = request.headers[name] { forwarded.setValue(value, forHTTPHeaderField: name) }
        }
        // Edits name a temporary file on this Mac, never on a peer.
        if route == "/v1/images/edits" { forwarded.setValue("local", forHTTPHeaderField: "X-Amsi-Image-Route") }
        forwarded.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        // The answer goes on byte for byte, with the length the server gave.
        forwarded.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return forwarded
    }

    private let connection: NWConnection
    private var session: URLSession?
    private var answered = false
    /// Called once, when the server's answer has ended or failed.
    var done: (@Sendable () -> Void)?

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

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Never forward the private control header or app identity to a redirect target.
        completionHandler(task.originalRequest?.value(forHTTPHeaderField: "X-Amsi-Control") == nil ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        var head = "HTTP/1.1 \(http?.statusCode ?? 502) Relayed\r\n"
        for name in ["Content-Type", "Content-Length", "Content-Disposition", "X-MLX-Continuation", "X-Nativ-Store-ID",
                     "X-Amsi-Audio-Format", "X-Amsi-Sample-Rate", "X-Amsi-Channels", "X-Amsi-Route", "X-Amsi-Hardware"] {
            if let value = http?.value(forHTTPHeaderField: name) { head += "\(name): \(value)\r\n" }
        }
        head += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
        answered = true
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // The server writes faster than a phone reads. One piece at a time, or a whole film waits in Amsi Lab's memory.
        dataTask.suspend()
        connection.send(content: data, completion: .contentProcessed { error in
            if error != nil { dataTask.cancel() }
            dataTask.resume()
        })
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
        done?()
    }
}
