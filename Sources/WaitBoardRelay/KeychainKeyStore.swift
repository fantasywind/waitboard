// Private keys and vault keys in the login Keychain (relay DESIGN 11.3). One generic password item per name.
import Foundation
#if canImport(Security)
import Security
#endif

public enum KeychainError: Error, Equatable {
    case status(Int32)
    // -25316 (errSecDataNotAvailable) also stands for "the copy read back differs from what was written"
    /// A process that runs under `WB_TEST=1` never reaches the real Keychain: tests inject a fake.
    case refusedInTests

    /// The Keychain cannot be used right now, but may be later: locked, no UI to ask on (an ssh session, a launchd job outside the login session), no default keychain,
    /// the prompt was refused or cancelled. Not "the item is missing" and not a damaged item.
    public var isUnavailable: Bool {
        guard case .status(let s) = self else { return false }
        // errSecInteractionNotAllowed, errSecNoDefaultKeychain, errSecNoSuchKeychain, errSecNotAvailable, errSecAuthFailed, errSecUserCanceled, errSecInvalidKeychain
        return [-25308, -25307, -25294, -25291, -25293, -128, -25295].contains(s)
    }
}

/// The calls the identity store needs from a Keychain, by (service, account). The real one is `SecurityKeychainItems`; tests inject a fake and never reach a real Keychain.
public protocol KeychainItems: AnyObject {
    func read(service: String, account: String) throws -> Data?
    /// Creates the item with access limited to the calling program. Fails when it exists (`errSecDuplicateItem`): an item somebody else created is never reused.
    func add(service: String, account: String, data: Data) throws
    /// Replaces the data of an item. Only for an item this process created itself (`KeychainKeyStore` keeps track).
    func update(service: String, account: String, data: Data) throws
    func delete(service: String, account: String) throws
    /// The accounts of a service. Reads attributes only, never the secrets.
    func accounts(service: String) throws -> [String]
    /// False when the item's access control lets any other program read it without asking (an ACL that names another application, or any application). Reads the ACL, not the
    /// secret. Throws when the ACL cannot be read: that is "cannot tell", not "restricted".
    func isRestrictedToThisProgram(service: String, account: String) throws -> Bool
}

/// Whether a Keychain call may put a dialog on the screen (unlock the keychain, "allow access to this item").
public enum KeychainInteraction: Equatable {
    case never
    case allowed
}

/// Where a line goes before a Keychain call that may put a dialog on the screen. Each process sets it once at start-up (the agent: its log, the app: `os_log` and a log file);
/// the default drops the line.
public enum KeychainAccessLog {
    private static let lock = NSLock()
    private static var _sink: (String) -> Void = { _ in }
    public static var sink: (String) -> Void {
        get { lock.lock(); defer { lock.unlock() }; return _sink }
        set { lock.lock(); _sink = newValue; lock.unlock() }
    }
}

/// Writes one line before every call that may prompt: `keychain: <process> <operation> service=<service> account=<account> (may prompt)`. Wraps only a store opened with
/// `.allowed`; a `.never` store has nothing to announce, so a line like this in a log is the proof that the caller asked for a dialog.
public final class LoggingKeychainItems: KeychainItems {
    private let base: KeychainItems
    private let process: String
    private let log: (String) -> Void
    public init(_ base: KeychainItems, process: String = ProcessInfo.processInfo.processName, log: @escaping (String) -> Void = { KeychainAccessLog.sink($0) }) {
        self.base = base; self.process = process; self.log = log
    }
    private func say(_ op: String, _ service: String, _ account: String?) {
        log("keychain: \(process) \(op) service=\(service)" + (account.map { " account=\($0)" } ?? " accounts=*") + " (may prompt)")
    }
    public func read(service: String, account: String) throws -> Data? { say("read", service, account); return try base.read(service: service, account: account) }
    public func add(service: String, account: String, data: Data) throws { say("add", service, account); try base.add(service: service, account: account, data: data) }
    public func update(service: String, account: String, data: Data) throws { say("update", service, account); try base.update(service: service, account: account, data: data) }
    public func delete(service: String, account: String) throws { say("delete", service, account); try base.delete(service: service, account: account) }
    public func accounts(service: String) throws -> [String] { say("list", service, nil); return try base.accounts(service: service) }
    public func isRestrictedToThisProgram(service: String, account: String) throws -> Bool { say("acl-check", service, account); return try base.isRestrictedToThisProgram(service: service, account: account) }
}

public final class KeychainKeyStore: KeyStore {
    private let service: String
    private let items: KeychainItems

    #if canImport(Security)
    /// `interaction: .never` (the default) is for everything that runs in the background: a locked Keychain or an item that would ask the user for permission is an error
    /// (`errSecInteractionNotAllowed`), never a dialog. Only a command the user ran in the foreground (`relay import-keychain`) and the app's own items pass `.allowed`.
    public init(service: String = "WaitBoard Relay", interaction: KeychainInteraction = .never) { 
        self.service = service
        let real = SecurityKeychainItems(interaction: interaction)
        items = interaction == .allowed ? LoggingKeychainItems(real) as KeychainItems : real
    }
    #endif
    public init(service: String, items: KeychainItems) { self.service = service; self.items = items }

    public func read(_ name: String) throws -> Data? { try items.read(service: service, account: name) }
    private let lock = NSLock()
    /// The accounts this store created itself in this process. Only those are updated in place.
    private var created: Set<String> = []

    /// The account a value waits in while an item this store did not create is replaced (`write`).
    public static let stagingSuffix = ".staging"
    private static func staging(_ name: String) -> String { name + stagingSuffix }

    /// An item that this process did not create is never updated: another program may have made it first with an ACL of its own, and an update would keep that ACL and
    /// hand it the key. So the first write of a name replaces the item with a fresh one (which `SecItemAdd` binds to this program), and later writes of the same name in this
    /// process update the item that was just created.
    ///
    /// The replacement never leaves the Keychain without a copy of the value: the old value is read, the new one is added under `name.staging` and read back, only then is the
    /// old item deleted and the real one added (and read back), and the staging item removed. When the add of the real item fails the old value is put back; when even that
    /// fails the staging item still holds the new value and `recoverStaging()` promotes it at the next start.
    public func write(_ name: String, _ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        if created.contains(name) {
            do { try items.update(service: service, account: name, data: data); return }
            catch KeychainError.status(-25300) { created.remove(name) }        // errSecItemNotFound: removed behind our back, add it again below
        }
        try replace(name, data)
        created.insert(name)
    }

    private func replace(_ name: String, _ data: Data) throws {
        guard let old = try items.read(service: service, account: name) else {
            try items.delete(service: service, account: name)       // nothing to lose
            try items.add(service: service, account: name, data: data)
            return
        }
        let staging = Self.staging(name)
        try items.delete(service: service, account: staging)           // a leftover of an earlier try
        try items.add(service: service, account: staging, data: data)
        do { guard try items.read(service: service, account: staging) == data else { throw KeychainError.status(-25316) } }
        catch { try? items.delete(service: service, account: staging); throw error }
        do { try items.delete(service: service, account: name) }
        catch { try? items.delete(service: service, account: staging); throw error }
        do {
            try items.add(service: service, account: name, data: data)
            guard try items.read(service: service, account: name) == data else { throw KeychainError.status(-25316) }
        } catch {
            try? items.delete(service: service, account: name)
            try items.add(service: service, account: name, data: old)       // the old value is back; if even this fails, the staging item keeps the new one
            try? items.delete(service: service, account: staging)
            throw error
        }
        try? items.delete(service: service, account: staging)
    }

    /// What `recoverStaging()` did with the leftovers of an interrupted replacement.
    public struct StagingRecovery: Equatable {
        public var promoted: [String] = []
        public var dropped: [String] = []
        public var isEmpty: Bool { promoted.isEmpty && dropped.isEmpty }
    }

    /// Finishes an interrupted replacement: a staging item whose real item is there is deleted (the old value stands); one whose real item is gone is the only copy of the
    /// value and becomes the real item. Run at every start, before anything is read.
    @discardableResult
    public func recoverStaging() throws -> StagingRecovery {
        lock.lock(); defer { lock.unlock() }
        let all = try items.accounts(service: service)
        var result = StagingRecovery()
        for account in all.sorted() where account.hasSuffix(Self.stagingSuffix) {
            let name = String(account.dropLast(Self.stagingSuffix.count))
            if all.contains(name) {
                try items.delete(service: service, account: account)
                result.dropped.append(name)
            } else {
                // A staged copy without a real item is promoted, so it becomes the identity: it has to pass the same check as any item this process did not create (a planted
                // `config.staging` would otherwise hand its maker the keys). It is left where it is, for `relay reset`.
                guard try items.isRestrictedToThisProgram(service: service, account: account) else { throw IdentityStoreError.untrusted(account) }
                guard let value = try items.read(service: service, account: account) else { continue }
                try items.add(service: service, account: name, data: value)
                guard try items.read(service: service, account: name) == value else { throw KeychainError.status(-25316) }
                try items.delete(service: service, account: account)
                created.insert(name)
                result.promoted.append(name)
            }
        }
        return result
    }

    public func remove(_ name: String) throws {
        lock.lock(); created.remove(name); lock.unlock()
        try items.delete(service: service, account: name)
        try items.delete(service: service, account: Self.staging(name))
    }
    public func names() throws -> [String] { try items.accounts(service: service) }

    /// The accounts among `names` that this process did not create and whose ACL lets another program read them without asking. An item somebody else made first (with
    /// an ACL of their own) is the way to hand them a key; such an item is never adopted. Items this process created itself are skipped: their ACL is the one it set.
    public func accountsReadableByOthers(among names: [String]) throws -> [String] {
        lock.lock(); let mine = created; lock.unlock()
        return try names.filter { !mine.contains($0) }.filter { try !items.isRestrictedToThisProgram(service: service, account: $0) }
    }
}

#if canImport(Security)
/// Not `kSecUseDataProtectionKeychain`: on macOS that keychain needs the `application-identifier` / `keychain-access-groups` entitlement, which only a provisioning
/// profile grants. The distributed app is signed ad hoc or with a Developer ID and no profile, and `SecItemAdd` then fails with -34018 (errSecMissingEntitlement; checked
/// with an ad-hoc signed binary). Items stay in the login keychain, and the ACL SecItemAdd gives a new item names only the creating executable's code signature: any
/// other program that reads it gets the system's "allow access" dialog.
///
/// Caveat: the login keychain ignores `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (it applies only to the data protection keychain), so the keys are carried
/// by Time Machine backups and by migration assistant to another Mac. TODO: switch to the data protection keychain once the release is signed with a Developer ID
/// and a provisioning profile (DESIGN 2.1, 13.3).
public final class SecurityKeychainItems: KeychainItems {
    private let interaction: KeychainInteraction
    public init(interaction: KeychainInteraction = .never) { self.interaction = interaction }

    /// Every query of a background caller carries `kSecUseAuthenticationUIFail`: where the system would show a dialog (a locked keychain, an item whose ACL does not name
    /// this program) the call returns `errSecInteractionNotAllowed` instead. `SecItemAdd` and `SecItemDelete` are covered as well as the reads.
    func withUI(_ q: [String: Any]) -> [String: Any] {
        guard interaction == .never else { return q }
        var q = q
        q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        return q
    }

    func query(_ service: String, _ account: String) -> [String: Any] {
        withUI([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account])
    }

    /// Refuses under `WB_TEST=1`: a unit test that forgot to inject a fake fails instead of touching the Keychain of the machine it runs on.
    private func guardTests() throws {
        if ProcessInfo.processInfo.environment["WB_TEST"] == "1" { throw KeychainError.refusedInTests }
    }

    public func read(service: String, account: String) throws -> Data? {
        try guardTests()
        var q = query(service, account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess: return out as? Data
        case errSecItemNotFound: return nil
        case let s: throw KeychainError.status(s)
        }
    }

    /// The ACL of a new item: this program only. Built explicitly, so the item does not depend on a default that another program could influence.
    private func ownAccess(label: String) throws -> SecAccess {
        var me: SecTrustedApplication?
        var access: SecAccess?
        guard SecTrustedApplicationCreateFromPath(nil, &me) == errSecSuccess, let me,
              SecAccessCreate(label as CFString, [me] as CFArray, &access) == errSecSuccess, let access else { throw KeychainError.status(errSecParam) }
        return access
    }

    public func add(service: String, account: String, data: Data) throws {
        try guardTests()
        var add = query(service, account)
        add[kSecValueData as String] = data
        add[kSecAttrAccess as String] = try ownAccess(label: service)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let s = SecItemAdd(add as CFDictionary, nil)
        guard s == errSecSuccess else { throw KeychainError.status(s) }
    }

    public func update(service: String, account: String, data: Data) throws {
        try guardTests()
        let s = SecItemUpdate(query(service, account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard s == errSecSuccess else { throw KeychainError.status(s) }
    }

    public func delete(service: String, account: String) throws {
        try guardTests()
        let s = SecItemDelete(query(service, account) as CFDictionary)
        guard s == errSecSuccess || s == errSecItemNotFound else { throw KeychainError.status(s) }
    }

    /// Reads the ACL of the item. The item is acceptable when every entry that lets a program decrypt it names this program and nobody else; an entry for any application, or for
    /// another one, makes it readable by a program that is not us. Entries for this program are compared by `SecTrustedApplicationCopyData` (the path and the code requirement).
    public func isRestrictedToThisProgram(service: String, account: String) throws -> Bool {
        try guardTests()
        var q = query(service, account)
        q[kSecReturnRef as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess: break
        case errSecItemNotFound: return true
        case let s: throw KeychainError.status(s)
        }
        guard let out, CFGetTypeID(out) == SecKeychainItemGetTypeID() else { throw KeychainError.status(errSecParam) }
        let item = unsafeBitCast(out, to: SecKeychainItem.self)
        var access: SecAccess?
        let a = SecKeychainItemCopyAccess(item, &access)
        guard a == errSecSuccess, let access else { throw KeychainError.status(a == errSecSuccess ? errSecParam : a) }
        var list: CFArray?
        let l = SecAccessCopyACLList(access, &list)
        guard l == errSecSuccess, let acls = list as? [SecACL] else { throw KeychainError.status(l == errSecSuccess ? errSecParam : l) }
        var me: SecTrustedApplication?
        var mine: CFData?
        guard SecTrustedApplicationCreateFromPath(nil, &me) == errSecSuccess, let me, SecTrustedApplicationCopyData(me, &mine) == errSecSuccess, let mine else { throw KeychainError.status(errSecParam) }
        for acl in acls {
            let rights = (SecACLCopyAuthorizations(acl) as? [String]) ?? []
            guard rights.contains(kSecACLAuthorizationDecrypt as String) || rights.contains(kSecACLAuthorizationAny as String) else { continue }
            var apps: CFArray?
            var desc: CFString?
            var prompt = SecKeychainPromptSelector()
            let c = SecACLCopyContents(acl, &apps, &desc, &prompt)
            guard c == errSecSuccess else { throw KeychainError.status(c) }
            guard let trusted = apps as? [SecTrustedApplication] else {
                // no application list: any program may use the item, unless the system asks for the keychain password first
                if prompt.rawValue & SecKeychainPromptSelector.requirePassphase.rawValue != 0 { continue }
                return false
            }
            for app in trusted {
                var data: CFData?
                guard SecTrustedApplicationCopyData(app, &data) == errSecSuccess, let data else { throw KeychainError.status(errSecParam) }
                if (data as Data) != (mine as Data) { return false }
            }
        }
        return true
    }

    func listQuery(_ service: String) -> [String: Any] { withUI([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]) }

    public func accounts(service: String) throws -> [String] {
        try guardTests()
        var q = listQuery(service)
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

/// A process that must never put up a Keychain dialog (the background service, in particular) says so once at start-up: from then on every Keychain call of this
/// process that would need the user (unlock, "allow access") fails with `errSecInteractionNotAllowed`. Not for a process that runs a command the user typed.
public enum KeychainUI {
    public static func forbidForThisProcess() {
        #if os(macOS)
        _ = SecKeychainSetUserInteractionAllowed(false)
        #endif
    }
}
#endif
