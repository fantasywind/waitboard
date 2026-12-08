// Keys of the phone in the data protection keychain, in an access group the Notification Service Extension shares (relay DESIGN 7.5, 11.3).
import Foundation
import Security
import WaitBoardRelay

public enum SecureStoreError: Error, Equatable { case status(Int32) }

/// One generic password item per name. `accessGroup` nil: the app's own default group (simulator builds without a provisioning profile, tests).
public final class SecureStore: KeyStore {
    private let service: String
    private let accessGroup: String?
    public init(service: String = "WaitBoard Relay", accessGroup: String? = nil) { self.service = service; self.accessGroup = accessGroup }

    private func query(_ name: String? = nil) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let name { q[kSecAttrAccount as String] = name }
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        #if os(iOS)
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        return q
    }

    public func read(_ name: String) throws -> Data? {
        var q = query(name); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess: return out as? Data
        case errSecItemNotFound: return nil
        case let s: throw SecureStoreError.status(s)
        }
    }

    public func write(_ name: String, _ data: Data) throws {
        let update = SecItemUpdate(query(name) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw SecureStoreError.status(update) }
        var add = query(name)
        add[kSecValueData as String] = data
        // the extension reads the keys while the phone is locked (a push can arrive then); never leaves this device
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let s = SecItemAdd(add as CFDictionary, nil)
        guard s == errSecSuccess else { throw SecureStoreError.status(s) }
    }

    public func remove(_ name: String) throws {
        let s = SecItemDelete(query(name) as CFDictionary)
        guard s == errSecSuccess || s == errSecItemNotFound else { throw SecureStoreError.status(s) }
    }

    public func names() throws -> [String] {
        var q = query(); q[kSecReturnAttributes as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess: return ((out as? [[String: Any]]) ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
        case errSecItemNotFound: return []
        case let s: throw SecureStoreError.status(s)
        }
    }
}
