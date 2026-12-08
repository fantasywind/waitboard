// Private keys and vault keys in the login Keychain (relay DESIGN 11.3). One generic password item per name.
import Foundation
import Security
import WaitBoardRelay

/// Not `kSecUseDataProtectionKeychain`: on macOS that keychain needs the `application-identifier` / `keychain-access-groups` entitlement, which only a provisioning
/// profile grants. The distributed app is signed ad hoc or with a Developer ID and no profile, and `SecItemAdd` then fails with -34018 (errSecMissingEntitlement; checked
/// with an ad-hoc signed binary). Items stay in the login keychain, bound to this app's signature.
///
/// Caveat: the login keychain ignores `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (it applies only to the data protection keychain), so the keys are carried
/// by Time Machine backups and by migration assistant to another Mac. TODO: switch to the data protection keychain once the release is signed with a Developer ID
/// and a provisioning profile (DESIGN 2.1, 13.3).
final class KeychainKeyStore: KeyStore {
    private let service: String
    init(service: String = "WaitBoard Relay") { self.service = service }

    private func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: name]
    }

    func read(_ name: String) throws -> Data? {
        var q = query(name)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess: return out as? Data
        case errSecItemNotFound: return nil
        case let s: throw KeychainError.status(s)
        }
    }

    func write(_ name: String, _ data: Data) throws {
        let update = SecItemUpdate(query(name) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError.status(update) }
        var add = query(name)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let s = SecItemAdd(add as CFDictionary, nil)
        guard s == errSecSuccess else { throw KeychainError.status(s) }
    }

    func remove(_ name: String) throws {
        let s = SecItemDelete(query(name) as CFDictionary)
        guard s == errSecSuccess || s == errSecItemNotFound else { throw KeychainError.status(s) }
    }

    func names() throws -> [String] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess: return ((out as? [[String: Any]]) ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
        case errSecItemNotFound: return []
        case let s: throw KeychainError.status(s)
        }
    }
}

enum KeychainError: Error { case status(OSStatus) }
