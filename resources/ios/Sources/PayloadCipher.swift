import CryptoKit
import Foundation
import Security

/// Encrypts request bodies, headers, responses and tokens before they reach
/// SQLite. AES-256-GCM; `context` is authenticated, so a value cannot be moved
/// to another row.
final class OfflineSyncCipher {
    private let key: () throws -> SymmetricKey
    private var cached: SymmetricKey?
    private let lock = NSLock()

    init(key: @escaping () throws -> SymmetricKey) { self.key = key }

    private func symmetricKey() throws -> SymmetricKey {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let loaded = try key()
        cached = loaded
        return loaded
    }

    func encrypt(_ plain: String, _ context: String) throws -> Data {
        let sealed = try? AES.GCM.seal(Data(plain.utf8), using: symmetricKey(), authenticating: Data(context.utf8))
        guard let combined = sealed?.combined else { throw OfflineSyncError("SECURE_STORAGE_UNAVAILABLE", "Secure storage failed.") }
        return combined
    }

    /// Nothing will ever decrypt this value again, unlike SECURE_STORAGE_UNAVAILABLE, which may pass.
    static let unreadable = "PAYLOAD_UNREADABLE"

    func decrypt(_ sealed: Data, _ context: String) throws -> String {
        let key = try symmetricKey()
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(box, using: key, authenticating: Data(context.utf8)) else {
            throw OfflineSyncError(Self.unreadable, "A stored value can no longer be decrypted.")
        }
        return String(decoding: plain, as: UTF8.self)
    }

    /// The key lives in the Keychain, on this device only. It is readable after
    /// the first unlock, because background syncs run on locked phones.
    static func keychain(service: String = "laratribe.offline-sync") -> OfflineSyncCipher {
        OfflineSyncCipher {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: "payload-key",
            ]
            var item: CFTypeRef?
            let found = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &item)
            if found == errSecSuccess, let data = item as? Data, data.count == 32 { return SymmetricKey(data: data) }

            // Only a key that is truly absent may be replaced. Any other failure,
            // such as a locked phone, would otherwise destroy the queue.
            guard found == errSecItemNotFound else {
                throw OfflineSyncError("SECURE_STORAGE_UNAVAILABLE", "The Keychain refused access (\(found)).")
            }

            let key = SymmetricKey(size: .bits256)
            let added = SecItemAdd(query.merging([
                kSecValueData as String: key.withUnsafeBytes { Data($0) },
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]) { $1 } as CFDictionary, nil)
            guard added == errSecSuccess else {
                throw OfflineSyncError("SECURE_STORAGE_UNAVAILABLE", "The Keychain refused to store a key (\(added)).")
            }
            return key
        }
    }
}
