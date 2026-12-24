import CryptoKit
import Foundation

/// What the Mac's door for the phone and the iPhone app must agree on to the byte: the seals of pairing and the
/// words the phone signs. Both sides call this, so they cannot drift apart.
public enum AmsiPhoneWire {
    public static let appHeaders = ["x-nativ-store-id", "idempotency-key", "x-mlx-continuation", "x-apc-tenant", "last-event-id"]

    /// Local apps sign the query and the headers that select a media library or change a request's meaning.
    public static func appTarget(path: String, query: String, header: (String) -> String?) -> String {
        var target = path + (query.isEmpty ? "" : "?" + query)
        for field in appHeaders {
            if let value = header(field) { target += "\n\(field):\(value)" }
        }
        return target
    }

    /// The key both sides make from the code in the image on the Mac. The code itself never travels.
    public static func seal(_ code: String) -> SymmetricKey {
        SymmetricKey(data: SHA256.hash(data: Data(("app\n" + code).utf8)))
    }

    /// What the phone seals: its own signing key (X9.63, in base64).
    public static func offer(sign: String) -> Data { Data(("pair\n" + sign).utf8) }

    /// What the Mac seals in its answer: the phone's signing key, the key for the models, the name of this pairing
    /// and the Mac's clock.
    public static func accepted(sign: String, key: String, pairing: String, time: String) -> Data {
        Data("paired\n\(sign)\n\(key)\n\(pairing)\n\(time)".utf8)
    }

    /// What the phone signs for Amsi: the pairing, the request with its body, a time and a number used once.
    public static func request(pairing: String, method: String, path: String, time: String, nonce: String, body: Data) -> Data {
        Data("\(pairing)\n\(method)\n\(path)\n\(time)\n\(nonce)\n".utf8) + Data(SHA256.hash(data: body))
    }
}
