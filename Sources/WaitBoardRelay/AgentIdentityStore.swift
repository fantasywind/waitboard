// Where the agent keeps this Mac's relay identity (docs/design/relay-in-agent.md 4): in the login Keychain, in generic password items the agent created itself.
// SecItemAdd gives such an item an ACL that names only the creator's code signature, so another program (the app included) that tries to read it gets the system's
// "allow access" dialog. The 0600 file `relay-identity.json` is only the hand-over format of the app and is moved into the Keychain, then destroyed, by the agent.
// A marker file (no secret in it) records that the identity lives in the Keychain: from then on a Keychain that cannot be used is an error, never a reason to read a file.
import Foundation
import WaitBoardCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum IdentityStoreError: Error, Equatable, CustomStringConvertible {
    /// The Keychain cannot be used now (locked, no UI session, ...) and there is no identity file to carry on with. Nothing was written anywhere; asking again later may work.
    case keychainUnavailable(String)
    /// An item under the agent's service was not made by this program and its ACL lets another program read it (somebody pre-created it). It is never adopted.
    case untrusted(String)
    /// The Keychain answered and refused for a reason that waiting does not clear (`KeychainError.isUnavailable` is false: a missing entitlement, a damaged keychain or item).
    case keychainRefused(String)
    /// A leave did not finish removing the identity (a Keychain item would not go): what is left is never used, and removing it is retried at every start.
    case leavePending

    public var description: String {
        switch self {
        case .keychainRefused(let why): return "the Keychain refuses the relay identity (\(why)); this is not expected to clear by itself, the agent asks again only now and then"
        case .leavePending: return "leaving the relay did not finish removing the identity from the Keychain; what is left is not used and the removal is retried"
        case .untrusted(let what): return "the Keychain item \(what) was not created by this program and another program may read it; it is not used (run `waitboard-agent relay reset` and set the relay up again)"
        case .keychainUnavailable(let why): return "the Keychain is not available (\(why)); the relay identity stays where it is and the agent asks again"
        }
    }
}

/// The C `open`, which the store's own `open()` would otherwise shadow.
private func posixOpen(_ path: String, _ flags: Int32) -> Int32 { open(path, flags) }

public final class AgentIdentityStore {
    /// Whether this Mac has a relay enrollment the agent can find.
    public enum Presence: Equatable {
        case enrolled
        case none
        /// The Keychain could not be asked and no identity file answers: neither "enrolled" nor "not enrolled" is known.
        case unknown
    }

    /// The Keychain service of the agent's identity items (one item per name: `signKey`, `kxKey`, `config`, `vault.key.N`, ...). Not the app's `WaitBoard Relay`: the app
    /// created those, so only the app's signature may read them without a prompt.
    public static let service = "com.waitboard.relay.identity"
    /// An enrollment is complete when this item exists, so it is written last and checked first.
    static let marker = "config"

    private let keychain: KeyStore?
    private let identityPath: String
    private let log: (String) -> Void
    private let fallbackLock = NSLock()
    private var _onFileFallback = false
    /// True while the last `open()` handed out the identity file because the Keychain could not take the identity (locked, away, or a move that did not verify). The relay then
    /// runs on the file, which is a state to leave: the agent asks `keychainAnswers()` every 30 s and reopens the identity as soon as it does.
    public var isOnFileFallback: Bool { fallbackLock.lock(); defer { fallbackLock.unlock() }; return _onFileFallback }
    private func setFallback(_ on: Bool) { fallbackLock.lock(); _onFileFallback = on; fallbackLock.unlock() }
    private var _lastFailurePermanent = false
    /// True when the last `open()` failed or fell back for a reason that waiting does not clear. The agent then asks again every ten minutes instead of every 30 seconds.
    public var lastFailureWasPermanent: Bool { fallbackLock.lock(); defer { fallbackLock.unlock() }; return _lastFailurePermanent }
    private func setPermanent(_ on: Bool) { fallbackLock.lock(); _lastFailurePermanent = on; fallbackLock.unlock() }

    /// A Keychain that is locked, away, or has nobody to ask is transient. What `isUnavailable` does not list (a missing entitlement, a damaged item, a copy that reads back
    /// differently from what was written) is not going to clear by waiting.
    private static func isTransient(_ error: Error) -> Bool {
        switch error {
        case let e as KeychainError: return e.isUnavailable
        case IdentityStoreError.keychainUnavailable: return true
        default: return false
        }
    }

    /// Whether the Keychain can be listed right now (attributes only, no secret, no dialog): the cheap question before a relay on the identity file is restarted to move it.
    public func keychainAnswers() -> Bool {
        guard let keychain else { return false }
        return (try? keychain.names()) != nil
    }

    /// `keychain: nil` is the explicit file-only mode (`WB_KEYSTORE=file`, end-to-end runs): the only way the identity stays in a file on purpose.
    public init(keychain: KeyStore?, identityPath: String, log: @escaping (String) -> Void = { _ in }) {
        self.keychain = keychain; self.identityPath = identityPath; self.log = log
    }

    #if canImport(Security)
    /// The agent's own store: its Keychain items (prefixed like every Keychain name of an isolated run), the identity file next to the app's data.
    /// `interaction: .allowed` only for a command the user typed in the foreground (`relay reset`); everything that runs in the background keeps `.never`.
    public static func standard(supportDir: String, environment: [String: String] = ProcessInfo.processInfo.environment, interaction: KeychainInteraction = .never,
                                log: @escaping (String) -> Void) -> AgentIdentityStore {
        let keychain: KeyStore? = environment["WB_KEYSTORE"] == "file" ? nil : KeychainKeyStore(service: Defaults.keychainPrefix(environment: environment) + service, interaction: interaction)
        return AgentIdentityStore(keychain: keychain, identityPath: RelayPaths.identity(supportDir: supportDir), log: log)
    }
    #endif

    // MARK: asking

    public func presence() -> Presence {
        if destroyPending { return .unknown }       // what is left of a leave is neither "enrolled" nor "not enrolled"
        if fileHoldsEnrollment { return .enrolled }
        guard let keychain else { return .none }
        do { return Self.holdsEnrollment(try keychain.names()) ? .enrolled : .none }
        catch { return .unknown }
    }

    /// `config` is the marker; while an interrupted replacement of it is waiting to be finished (`config.staging` is all that is left) the enrollment is still there.
    private static func holdsEnrollment(_ names: [String]) -> Bool { names.contains(marker) || names.contains(marker + KeychainKeyStore.stagingSuffix) }

    /// What only the Keychain says (no file looked at). Attributes only, no secret read, no prompt: this is how the app learns that the agent holds the identity.
    public func keychainPresence() -> Presence {
        guard let keychain else { return .none }
        do { return Self.holdsEnrollment(try keychain.names()) ? .enrolled : .none }
        catch { return .unknown }
    }

    /// True when the identity of this Mac is in the agent's Keychain items, so no other process may run a relay for it. A Keychain that cannot be asked counts as held when
    /// the marker file says the identity moved there.
    public var heldByAgent: Bool {
        // A leave that could not remove everything: what is left (a hand over file, say) is about to be destroyed by the agent's retry, so the app must not start a relay on it,
        // hand a new identity over, or set one up. Whether the Keychain still has items or not.
        if destroyPending { return true }
        switch keychainPresence() {
        case .enrolled: return true
        case .none: return false
        case .unknown: return markerExists
        }
    }

    /// Empty of secrets: says only that the identity moved into the Keychain.
    var markerPath: String { identityPath + ".in-keychain" }
    private var markerExists: Bool { FileManager.default.fileExists(atPath: markerPath) }
    private var quarantinePrefix: String { URL(fileURLWithPath: identityPath).lastPathComponent + ".quarantine" }

    private func writeMarker() {
        guard !markerExists else { return }
        do { try WaitJSON.writeAtomically(Data("{\"identity\":\"keychain\"}".utf8), to: markerPath, privateToOwner: true) }
        catch { log("notice: could not write the Keychain marker (\(LogSafe.clean("\(error)")))") }
    }

    private func quarantinedFiles() -> [String] {
        let dir = URL(fileURLWithPath: identityPath).deletingLastPathComponent().path
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasPrefix(quarantinePrefix) }.map { dir + "/" + $0 }
    }

    private var fileExists: Bool { FileManager.default.fileExists(atPath: identityPath) }
    private var fileHoldsEnrollment: Bool { fileExists && ((try? FileKeyStore(path: identityPath).read(Self.marker)) ?? nil) != nil }

    // MARK: opening

    /// The store the relay runs on. With the identity in the Keychain that is the Keychain store. With an identity file and no Keychain copy it moves the file into the
    /// Keychain first (verified by reading everything back) and then destroys the file; when that cannot be done it carries on with the file and says so, because stopping
    /// the relay would be worse than the state it was in before. A Keychain that cannot be used and no file to fall back on is an error, never a new plaintext file.
    public func open() throws -> KeyStore {
        // an earlier leave that could not remove everything is finished first; what it left is never used
        // the verdict of an earlier open() does not carry over: a leave that is still being removed is waited for, not "permanent"
        setFallback(false); setPermanent(false)
        guard retryPendingDestroy() else { throw IdentityStoreError.leavePending }
        let file = FileKeyStore(path: identityPath)
        try? file.secureDirectory()
        guard let keychain else { return file }
        let present: [String]
        do {
            // an interrupted replacement of an item is finished first: the real item stands (the staged copy goes) or, when it is gone, the staged copy becomes it
            if let recovery = try (keychain as? KeychainKeyStore)?.recoverStaging(), !recovery.isEmpty {
                log("notice: finished an interrupted Keychain update (kept the staged copy of \(recovery.promoted.joined(separator: ", ")); dropped the staged copy of \(recovery.dropped.joined(separator: ", ")))")
            }
            present = try keychain.names()
            // An enrollment that this process did not create is adopted only when every item of it is readable by this program alone: a planted item (made first, with an ACL of
            // its own) would hand its maker the keys.
            if Self.holdsEnrollment(present), let loose = try (keychain as? KeychainKeyStore)?.accountsReadableByOthers(among: present), !loose.isEmpty {
                let what = loose.sorted().joined(separator: ", ")
                log("notice: the Keychain item(s) \(what) of the relay identity are readable by another program and were not created by this one; they are not used")
                throw IdentityStoreError.untrusted(what)
            }
        }
        catch {
            let transient = Self.isTransient(error), why = LogSafe.clean("\(error)")
            setPermanent(!transient)
            // once the identity has moved into the Keychain a file next to it is not an identity any more: never fall back to it
            guard fileExists, !markerExists else {
                if case IdentityStoreError.untrusted = error { throw error }
                throw transient ? IdentityStoreError.keychainUnavailable(why) : IdentityStoreError.keychainRefused(why)
            }
            FileKeyStore.excludeFromBackup(identityPath)
            setFallback(transient)
            log(transient ? "notice: the Keychain is not available (\(why)); the relay keeps using the identity file and moves it into the Keychain as soon as the Keychain answers (checked every 30 s)"
                          : "notice: the Keychain refuses the identity (\(why)), which waiting does not clear; the relay keeps using the identity file, which stays out of backups, until the background service is restarted")
            return file
        }
        if Self.holdsEnrollment(present) {
            // no marker yet: the move never finished, so a `config` in the Keychain proves nothing about the other items; a file that has more than the Keychain is moved again
            let moveFinishedBefore = markerExists
            if fileExists, reconcileLeftover(file, keychain) == .keychainLacksItems, !moveFinishedBefore { return migrate(file, to: keychain) }
            writeMarker()
            return keychain
        }
        guard fileExists else { return keychain }
        return migrate(file, to: keychain)
    }

    /// The file is moved: every item is written (the marker last), read back and compared, and only then is the file destroyed. Whatever fails leaves the file in place
    /// and the half written Keychain items removed.
    private func migrate(_ file: FileKeyStore, to keychain: KeyStore) -> KeyStore {
        let names: [String]
        do { names = try file.names() }
        catch { FileKeyStore.excludeFromBackup(identityPath); log("notice: the identity file cannot be read (\(LogSafe.clean("\(error)"))); it is left as it is"); return file }
        guard !names.isEmpty else { destroyFile(); return keychain }     // what `leave` left behind: nothing to protect
        let ordered = names.filter { $0 != Self.marker }.sorted() + names.filter { $0 == Self.marker }
        do {
            var items: [(String, Data)] = []
            for n in ordered { guard let d = try file.read(n) else { throw CocoaError(.fileReadUnknown) }; items.append((n, d)) }
            if let legacy = try Self.trustRecordForLegacyEnrollment(items) { items.insert((TrustRecord.name, legacy), at: items.count - 1) }       // before `config`, which stays last
            // everything but `config` first and read back; `config` only then, so it never stands on a copy that was not verified
            let (rest, last) = (items.filter { $0.0 != Self.marker }, items.filter { $0.0 == Self.marker })
            for batch in [rest, last] {
                for (n, d) in batch { try keychain.write(n, d) }
                for (n, d) in batch { guard try keychain.read(n) == d else { throw IdentityStoreError.keychainUnavailable("read back \(n) differs") } }
            }
        } catch {
            // `config` goes first: a half removed copy must never look like a complete one
            for n in [Self.marker] + (names + [TrustRecord.name]).filter({ $0 != Self.marker }) { try? keychain.remove(n) }
            FileKeyStore.excludeFromBackup(identityPath)      // the file stays: out of backups for as long as it does
            let transient = Self.isTransient(error)
            setFallback(transient); setPermanent(!transient)
            log("notice: could not move the identity into the Keychain (\(LogSafe.clean("\(error)"))); the relay keeps using the identity file" + (transient ? " and the move is tried again (every 30 s at first, then less often)" : ", which waiting does not change; the background service has to be restarted once the cause is fixed"))
            return file
        }
        writeMarker()
        destroyFile()
        log("notice: the relay identity moved from relay-identity.json into the agent's Keychain item; the file is gone")
        return keychain
    }

    /// An enrollment of a release before the trust record existed (0.5.0) has none until its first session writes one. The Keychain copy of the agent is required to be complete
    /// (`Enrollment.restore(requireComplete:)`), so the move writes the record such a session would write first: this device alone, nothing revoked. Only here, from the hand over
    /// file: a Keychain enrollment that lost its trust record is refused, never given a new one. Nil when the file has a trust record (or the first format's `localRevoked`) already.
    private static func trustRecordForLegacyEnrollment(_ items: [(String, Data)]) throws -> Data? {
        guard let config = items.first(where: { $0.0 == marker })?.1, !items.contains(where: { $0.0 == TrustRecord.name || $0.0 == "localRevoked" }),
              let rc = try? JSONDecoder().decode(RelayConfig.self, from: config) else { return nil }
        return try JSONEncoder().encode(TrustRecord(relayId: rc.relayId, deviceId: rc.deviceId, seeds: [rc.deviceId: rc.role], revoked: []))
    }

    private enum Reconciled { case destroyed, quarantined, keychainLacksItems, unreadable }

    /// An identity file next to a complete Keychain copy: the end of an interrupted migration (the file was not destroyed yet), which is finished only when the file says
    /// exactly what the Keychain says. A file that differs is moved out of the normal path (`relay-identity.json.quarantine-<time>`, 0600, out of backups): nothing reads it
    /// again, and it is destroyed with the rest of the identity when the Mac leaves the relay. A Keychain that lacks an item the file has is not a different identity but an
    /// incomplete copy: the file stays where it is, untouched, for the next start. So does a file that cannot be compared at all (the Keychain or the file cannot be read right
    /// now): only content that was read from both and is certainly different is quarantined.
    @discardableResult
    private func reconcileLeftover(_ file: FileKeyStore, _ keychain: KeyStore) -> Reconciled {
        var lacking: [String] = []
        var differing = false
        do {
            for n in try file.names() {
                guard let theirs = try keychain.read(n) else { lacking.append(n); continue }
                if try file.read(n) != theirs { differing = true }
            }
        } catch {
            log("notice: could not compare relay-identity.json with the Keychain copy (\(LogSafe.clean("\(error)"))); the file is left as it is and compared again at the next start")
            return .unreadable
        }
        if !lacking.isEmpty {
            log("notice: the Keychain copy of the relay identity lacks \(lacking.sorted().joined(separator: ", ")); relay-identity.json is kept as it is")
            return .keychainLacksItems
        }
        guard differing else { destroyFile(); return .destroyed }
        let target = identityPath + ".quarantine-" + String(Int(Date().timeIntervalSince1970))
        if rename(identityPath, target) == 0 {
            chmod(target, 0o600)
            FileKeyStore.excludeFromBackup(target)
            log("notice: relay-identity.json differs from the Keychain copy; the Keychain wins and the file was set aside as \(URL(fileURLWithPath: target).lastPathComponent)")
        } else {
            log("notice: relay-identity.json differs from the Keychain copy and could not be set aside; the Keychain wins")
        }
        return .quarantined
    }

    /// Set while a leave could not remove everything. No secret in it; its existence means "what is left of the identity must go, and must not be used".
    var pendingDestroyPath: String { identityPath + ".pending-destroy" }
    public var destroyPending: Bool { FileManager.default.fileExists(atPath: pendingDestroyPath) }

    /// The Mac left the relay: every trace of the identity goes, the Keychain items, the hand over file, a staging file, the quarantined copies and the marker.
    /// `config` is removed first (what is left then no longer looks like an enrollment), every other item next, and one that will not go does not stop the rest. The marker is
    /// removed only after the Keychain was listed again and answered "empty". Whatever is not certainly gone leaves the `.pending-destroy` state: the marker stays, the next start
    /// retries before anything else, and `open()` refuses to use what is left meanwhile. Returns true when nothing of the identity is left.
    @discardableResult
    public func destroyAll() -> Bool {
        var clean = true
        if let keychain {
            func attempt(_ n: String) {
                do { try keychain.remove(n) }
                catch { clean = false; log("notice: could not remove the Keychain item \(n) of the identity (\(LogSafe.clean("\(error)")))") }
            }
            attempt(Self.marker)
            do { for n in try keychain.names() where n != Self.marker { attempt(n) } }
            catch { clean = false; log("notice: could not list the Keychain items of the identity (\(LogSafe.clean("\(error)")))") }
            // the answer that counts is a listing that succeeds and is empty
            do { if !(try keychain.names()).isEmpty { clean = false } }
            catch { clean = false }
        }
        // a typed `let`: the one-line `[a, a + b] + c` is too much for the type checker on the CI toolchains
        let tempPath: String = identityPath + RelayMigration.tempSuffix
        let leftovers: [String] = [identityPath, tempPath] + quarantinedFiles()
        for p in leftovers where FileManager.default.fileExists(atPath: p) { Self.overwriteAndRemove(p) }
        for p in leftovers where FileManager.default.fileExists(atPath: p) { clean = false }
        if clean {
            try? FileManager.default.removeItem(atPath: markerPath)
            try? FileManager.default.removeItem(atPath: pendingDestroyPath)
        } else if !destroyPending {
            do { try WaitJSON.writeAtomically(Data("{\"destroy\":\"pending\"}".utf8), to: pendingDestroyPath, privateToOwner: true) }
            catch { log("notice: could not write the pending-removal state (\(LogSafe.clean("\(error)")))") }
        }
        return clean
    }

    /// Finishes a leave that could not remove everything. True when nothing is pending (any more).
    @discardableResult
    public func retryPendingDestroy() -> Bool {
        guard destroyPending else { return true }
        let done = destroyAll()
        if done { log("notice: the relay identity left behind by an earlier leave is removed now") }
        return done
    }

    /// Overwrites the file with zeros and removes it, together with a staging file of an interrupted hand-over. SSD wear levelling and APFS snapshots can keep old
    /// blocks, so this is a best effort, not a guarantee.
    private func destroyFile() {
        for p in [identityPath, identityPath + RelayMigration.tempSuffix] where FileManager.default.fileExists(atPath: p) { Self.overwriteAndRemove(p) }
    }

    static func overwriteAndRemove(_ path: String) {
        let fd = posixOpen(path, O_WRONLY | O_NOFOLLOW)
        if fd >= 0 {
            var st = stat()
            if fstat(fd, &st) == 0, st.st_size > 0 {
                let zeros = [UInt8](repeating: 0, count: Int(st.st_size))
                var offset = 0
                while offset < zeros.count {
                    let n = zeros.withUnsafeBytes { write(fd, $0.baseAddress! + offset, zeros.count - offset) }
                    if n <= 0 { break }
                    offset += n
                }
                fsync(fd)
            }
            close(fd)
        }
        unlink(path)
    }
}
