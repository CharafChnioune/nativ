import CryptoKit
import Foundation
import Observation

/// What the Mac said no to, in its own words.
struct MacError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
}

/// The user's own Mac, reached through Amsi Lab's phone door on their Tailscale network.
/// The phone holds two things: a key for the models, which the Mac keeps across restarts, and its own signing key,
/// which Amsi on the Mac trusts for one run of Amsi Lab. See Docs/features/computer-use.md, "The phone app".
@MainActor
@Observable
final class Mac {
    struct ChatModel: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let vision: Bool
    }

    /// The Mac's name on the tailnet with the door's port, as scanned.
    private(set) var host = UserDefaults.standard.string(forKey: "host")
    private(set) var name = UserDefaults.standard.string(forKey: "mac") ?? ""
    private(set) var models: [ChatModel] = []
    /// The chat model chosen on the Mac. The phone and the Mac share the choice.
    private(set) var model = ""
    /// The image models installed on the Mac, and the one chosen there.
    private(set) var pictures: [ChatModel] = []
    private(set) var picture = ""
    /// Amsi takes this phone's requests in this run of Amsi Lab.
    private(set) var hands = false
    /// Nil until the Mac has answered or failed once.
    private(set) var online: Bool?
    private(set) var problem = ""
    @ObservationIgnored private var key = Vault.read("models").map { String(decoding: $0, as: UTF8.self) }
    /// The name the Mac gave this pairing, and the Mac's clock minus the phone's. Both came under the Mac's seal;
    /// the phone signs them into every request for Amsi.
    @ObservationIgnored private var pairing = UserDefaults.standard.string(forKey: "pairing") ?? ""
    @ObservationIgnored private var clock = UserDefaults.standard.double(forKey: "clock")
    @ObservationIgnored private let signer = Signer()
    @ObservationIgnored private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    var paired: Bool { host != nil && key != nil }
    var chosen: ChatModel? { models.first { $0.id == model } }

    /// The Mac's chat route: Amsi Lab asks the chosen model with its own settings.
    var chat: NativChatClient? {
        guard let host, let key, let url = URL(string: "https://\(host)/chat") else { return nil }
        return NativChatClient(baseURL: url, apiKey: key)
    }

    /// Pairs with the Mac whose image was scanned: `https://<name>:8443/#<code>`.
    /// The code is not sent. The phone seals its signing key with it, and takes the Mac's key only with the Mac's seal.
    func pair(_ link: String) async throws {
        guard let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)), parts.scheme == "https",
              let name = parts.host, name.hasSuffix(".ts.net"), let code = parts.fragment, !code.isEmpty,
              let url = URL(string: "https://\(name):\(parts.port ?? 443)/pair") else {
            throw MacError(status: 0, message: String(localized: "This is not a code of Amsi Lab."))
        }
        let sign = signer.publicKey.base64EncodedString()
        let seal = AmsiPhoneWire.seal(code)
        let proof = Data(HMAC<SHA256>.authenticationCode(for: AmsiPhoneWire.offer(sign: sign), using: seal)).base64EncodedString()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: ["sign": sign, "proof": proof])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let answer = try Self.object(try await data(request).0)
        guard let key = answer["key"] as? String, let pairing = answer["pairing"] as? String, let time = answer["time"] as? String,
              let stamp = TimeInterval(time), let sealed = (answer["proof"] as? String).flatMap({ Data(base64Encoded: $0) }),
              HMAC<SHA256>.isValidAuthenticationCode(sealed, authenticating: AmsiPhoneWire.accepted(sign: sign, key: key, pairing: pairing, time: time),
                                                     using: seal) else {
            throw MacError(status: 0, message: String(localized: "The Mac did not confirm the pairing. Scan a new code."))
        }
        self.key = key
        self.pairing = pairing
        clock = stamp - Date().timeIntervalSince1970
        host = "\(name):\(parts.port ?? 443)"
        Vault.write("models", Data(key.utf8))
        UserDefaults.standard.set(host, forKey: "host")
        UserDefaults.standard.set(pairing, forKey: "pairing")
        UserDefaults.standard.set(clock, forKey: "clock")
        await hello()
    }

    /// Asks the Mac who it is and what it has. Called when the app comes to the front.
    func hello() async {
        guard paired else { return }
        do {
            let answer = try await json("GET", "/app")
            name = answer["mac"] as? String ?? name
            UserDefaults.standard.set(name, forKey: "mac")
            model = answer["model"] as? String ?? ""
            hands = answer["hands"] as? Bool ?? false
            func list(_ name: String) -> [ChatModel] {
                (answer[name] as? [[String: Any]] ?? []).compactMap { item in
                    guard let id = item["id"] as? String else { return nil }
                    return ChatModel(id: id, name: item["name"] as? String ?? id, vision: item["vision"] as? Bool ?? false)
                }
            }
            models = list("models")
            pictures = list("pictures")
            picture = answer["picture"] as? String ?? ""
            online = true
            problem = ""
        } catch {
            // A Mac that says "I do not know you" has been handled in `data`.
            online = false
            problem = error.localizedDescription
        }
    }

    /// A picture from an image model on the Mac, with the client the Mac app uses itself.
    func picture(_ request: MLXImageGenerationRequest) async throws -> Data? {
        guard let host, let key, let url = URL(string: "https://\(host)/api") else { return nil }
        return try await Self.draw(request, at: url, key: key).data.first?.b64JSON.flatMap { Data(base64Encoded: $0) }
    }

    private nonisolated static func draw(_ request: MLXImageGenerationRequest, at url: URL, key: String) async throws -> MLXImageResponse {
        try await NativImageClient(baseURL: url, apiKey: key).generate(request)
    }

    func generation(_ modality: GenerationModality, store: String? = nil) -> NativGenerationClient? {
        guard let host, let key, let url = URL(string: "https://\(host)/api") else { return nil }
        return NativGenerationClient(modality: modality, connection: GenerationConnection(baseURL: url, apiKey: key, storeID: store))
    }

    /// What was said in a WAV recording, by the Mac's speech model.
    func hear(_ wav: Data) async throws -> String {
        let answer = try Self.object(try await data(request("POST", "/hear", body: wav, type: "audio/wav")).0)
        return (answer["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One piece of a text in the Mac's voice, as WAV; nil past the last piece.
    func speak(_ text: String, part: Int) async throws -> Data? {
        do {
            return try await data(request("POST", "/speak", body: JSONSerialization.data(withJSONObject: ["text": text, "part": part]))).0
        } catch let error as MacError where error.status == 404 {
            return nil
        }
    }

    /// Chooses the chat model, on the Mac too.
    func choose(_ model: ChatModel) async {
        _ = try? await json("POST", "/model", ["id": model.id])
        await hello()
    }

    /// Leaves the Mac. With `tell` the Mac forgets this phone as well.
    func unpair(tell: Bool = true) async {
        // Signed while Amsi knows this phone: leaving stops a running task.
        if tell { _ = try? await json("POST", "/unpair", signed: hands) }
        key = nil
        host = nil
        (name, models, model, pictures, picture, hands, online, problem) = ("", [], "", [], "", false, nil, "")
        Vault.write("models", nil)
        for name in ["host", "mac", "pairing", "clock"] { UserDefaults.standard.removeObject(forKey: name) }
    }

    // MARK: Requests

    /// A request to the door. `signed` is for Amsi: the phone signs the request with its body, the Mac's time
    /// and a number used once, so nobody on the way can make one up or change one.
    func request(_ method: String, _ path: String, body: Data? = nil, type: String = "application/json", signed: Bool = false) throws -> URLRequest {
        guard let host, let key, let url = URL(string: "https://\(host)\(path)") else {
            throw MacError(status: 401, message: String(localized: "Scan the code on the Mac again."))
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue(type, forHTTPHeaderField: "Content-Type") }
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        if signed {
            let time = String(Int(Date().timeIntervalSince1970 + clock)), nonce = UUID().uuidString
            let message = AmsiPhoneWire.request(pairing: pairing, method: method, path: path, time: time, nonce: nonce, body: body ?? Data())
            request.setValue(time, forHTTPHeaderField: "X-Amsi-Time")
            request.setValue(nonce, forHTTPHeaderField: "X-Amsi-Nonce")
            request.setValue(try signer.signature(for: message).base64EncodedString(), forHTTPHeaderField: "X-Amsi-Sign")
        }
        return request
    }

    /// Sends a request and returns what came back, or throws what the Mac said.
    func data(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MacError(status: 0, message: String(localized: "The Mac did not answer.")) }
        guard http.statusCode >= 400 else { return (data, http) }
        let answer = try? Self.object(data)
        // The Mac forgot this phone: someone chose Disconnect there. (Under /api the answer is the model server's, not the door's.)
        let path = request.url?.path ?? ""
        if http.statusCode == 401, path != "/pair", !path.hasPrefix("/api/") { await unpair(tell: false) }
        // Amsi wants a fresh code: Amsi Lab has restarted since the last one.
        if http.statusCode == 403, answer?["hands"] != nil { hands = false }
        throw MacError(status: http.statusCode, message: answer?["error"] as? String ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
    }

    @discardableResult
    func json(_ method: String, _ path: String, _ body: [String: Any]? = nil, signed: Bool = false) async throws -> [String: Any] {
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        return try Self.object(try await data(request(method, path, body: payload, signed: signed)).0)
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MacError(status: 0, message: String(localized: "The Mac did not answer."))
        }
        return object
    }

    /// The SHA-256 of a text in hex: how an answer to the brake names the words the phone showed.
    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
