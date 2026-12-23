import CryptoKit
import Foundation
import Security

/// The phone's secrets, in the Keychain of this device only.
enum Vault {
    private static func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "io.github.charafchnioune.amsilab", kSecAttrAccount as String: name]
    }

    static func read(_ name: String) -> Data? {
        var item: CFTypeRef?
        let found = SecItemCopyMatching(query(name).merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &item)
        return found == errSecSuccess ? item as? Data : nil
    }

    /// Nil takes the secret away.
    static func write(_ name: String, _ data: Data?) {
        SecItemDelete(query(name) as CFDictionary)
        guard let data else { return }
        let item = query(name).merging([kSecValueData as String: data,
                                        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 }
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// The phone's own signing key: what Amsi on the Mac takes requests by. It is made once and never leaves the phone;
/// in the Secure Enclave when the phone has one, where not even this app can read it.
struct Signer: Sendable {
    /// The public half, in the X9.63 form the Mac reads.
    let publicKey: Data
    private let sign: @Sendable (Data) throws -> Data

    init() {
        if SecureEnclave.isAvailable {
            let kept = Vault.read("sign.enclave").flatMap { try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: $0) }
            if let key = kept ?? (try? SecureEnclave.P256.Signing.PrivateKey()) {
                if kept == nil { Vault.write("sign.enclave", key.dataRepresentation) }
                publicKey = key.publicKey.x963Representation
                sign = { try key.signature(for: $0).rawRepresentation }
                return
            }
        }
        let kept = Vault.read("sign.plain").flatMap { try? P256.Signing.PrivateKey(rawRepresentation: $0) }
        let key = kept ?? P256.Signing.PrivateKey()
        if kept == nil { Vault.write("sign.plain", key.rawRepresentation) }
        publicKey = key.publicKey.x963Representation
        sign = { try key.signature(for: $0).rawRepresentation }
    }

    func signature(for message: Data) throws -> Data { try sign(message) }
}
