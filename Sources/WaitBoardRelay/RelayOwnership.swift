// Who runs the relay of this Mac (docs/design/relay-in-agent.md): exactly one process at a time opens the relay identity and runs a RelayRuntime,
// enforced with an exclusive flock. The identity itself moves from the app's Keychain to a 0600 file when the background service takes the relay over, and the agent then moves it into its own Keychain item (`AgentIdentityStore`).
import Foundation
import WaitBoardCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

public enum RelayPaths {
    public static func ownerLock(supportDir: String = MacHost.supportDir) -> String { supportDir + "/relay-owner.lock" }
    public static func ownerInfo(supportDir: String = MacHost.supportDir) -> String { supportDir + "/relay-owner.json" }
    /// The identity file. It is also the path `WB_KEYSTORE=file` has always used, so there is one file store, not two.
    public static func identity(supportDir: String = MacHost.supportDir) -> String { supportDir + "/relay-identity.json" }
    public static func relayJSON(supportDir: String = MacHost.supportDir) -> String { supportDir + "/relay.json" }
    /// The control socket of the agent's relay host, next to its IPC socket (the directory is 0700).
    public static func controlSocket(agentDir: String = MacHost.agentDir) -> String { agentDir + "/relay-control.sock" }
}

/// The lock a process holds for as long as it runs the relay of this Mac. The kernel drops it with the process, SIGKILL included.
public typealias RelayOwnerLock = AgentLock

public extension AgentLock {
    static func tryAcquireRelayOwner(supportDir: String = MacHost.supportDir) -> AgentLock? { tryAcquire(path: RelayPaths.ownerLock(supportDir: supportDir)) }
    static func isRelayOwned(supportDir: String = MacHost.supportDir) -> Bool { isHeld(path: RelayPaths.ownerLock(supportDir: supportDir)) }
}

/// Which request files of the command line are the app's to take. Every file has one consumer: the agent's relay host while it owns the
/// relay, the agent's single-Mac poller (except notices, which it cannot show) while it holds `agent.lock`, the app otherwise.
public enum RequestOwnership {
    public static func ofApp(relayActive: Bool, supportDir: String = MacHost.supportDir) -> (notices: Bool, board: Bool) {
        if relayActive { return (true, true) }
        if AgentLock.isRelayOwned(supportDir: supportDir) { return (false, false) }
        return (true, !AgentLock.isHeld(path: supportDir + "/agent.lock"))
    }
}

/// Informational only (who, since when): whether a process may run the relay is decided by the lock.
public struct RelayOwnerInfo: Codable, Equatable {
    public enum Owner: String, Codable { case agent, app }
    public var owner: Owner
    public var pid: Int32
    public var since: Date
    public var version: String
    public init(owner: Owner, pid: Int32 = ProcessInfo.processInfo.processIdentifier, since: Date = Date(), version: String = waitBoardVersion) {
        self.owner = owner; self.pid = pid; self.since = since; self.version = version
    }

    public func write(supportDir: String = MacHost.supportDir) throws {
        try WaitJSON.writeAtomically(try WaitJSON.encoder.encode(self), to: RelayPaths.ownerInfo(supportDir: supportDir), privateToOwner: true)
    }

    public static func read(supportDir: String = MacHost.supportDir) -> RelayOwnerInfo? {
        FileManager.default.contents(atPath: RelayPaths.ownerInfo(supportDir: supportDir)).flatMap { try? WaitJSON.decoder.decode(RelayOwnerInfo.self, from: $0) }
    }

    public static func remove(supportDir: String = MacHost.supportDir) { try? FileManager.default.removeItem(atPath: RelayPaths.ownerInfo(supportDir: supportDir)) }
}

public enum RelayMigrationError: Error, Equatable {
    /// The copy read back differently from the source: nothing was replaced and nothing was deleted.
    case verificationFailed(String)
    /// The identity file exists but holds no enrollment while the source does: refuse to guess which one is right.
    case identityFileIncomplete
}

/// Moving the relay identity from one key store (the Keychain) to the identity file.
public enum RelayMigration {
    public enum Outcome: Equatable {
        /// The source holds no enrollment.
        case nothingToMigrate
        case migrated(items: Int)
        /// The file was already there; `cleaned` items of an interrupted earlier run were still in the source and are gone now.
        case alreadyMigrated(cleaned: Int)
    }

    public static let tempSuffix = ".migrating"

    /// Copies every item of `source` to `identityPath`, verifies the copy, puts it in place with one `rename`, marks it as excluded from backups, and only then deletes the
    /// source items. Safe to run again after any interruption: a stray temporary file is replaced; a source that is still full while the file is complete is emptied.
    @discardableResult
    public static func run(from source: KeyStore, identityPath: String) throws -> Outcome {
        let target = FileKeyStore(path: identityPath)
        let fileExists = FileManager.default.fileExists(atPath: identityPath)
        let names = try source.names()
        if fileExists {
            let hasConfig = try target.read("config") != nil
            guard names.isEmpty || hasConfig else { throw RelayMigrationError.identityFileIncomplete }
            excludeFromBackup(identityPath)      // a file an earlier run left: it must be out of backups for as long as it exists
            for n in names { try source.remove(n) }
            return .alreadyMigrated(cleaned: names.count)
        }
        guard names.contains("config") else { return .nothingToMigrate }
        let tmp = identityPath + tempSuffix
        try? FileManager.default.removeItem(atPath: tmp)
        let staging = FileKeyStore(path: tmp)
        try staging.secureDirectory()
        for n in names { if let d = try source.read(n) { try staging.write(n, d) } }
        for n in names {
            guard try staging.read(n) == (try source.read(n)) else { try? FileManager.default.removeItem(atPath: tmp); throw RelayMigrationError.verificationFailed(n) }
        }
        guard rename(tmp, identityPath) == 0 else { try? FileManager.default.removeItem(atPath: tmp); throw CocoaError(.fileWriteUnknown) }
        excludeFromBackup(identityPath)
        for n in names { try source.remove(n) }
        return .migrated(items: names.count)
    }

    /// The login keychain is carried by Time Machine and Migration Assistant; the identity file is not.
    public static func excludeFromBackup(_ path: String) { FileKeyStore.excludeFromBackup(path) }

    public static func isExcludedFromBackup(_ path: String) -> Bool { FileKeyStore.isExcludedFromBackup(path) }
}

/// Which key store a process uses for this Mac's relay identity.
public enum RelayKeyStoreChoice {
    public enum Kind: Equatable { case file, keychain }

    /// `WB_KEYSTORE=file` (end-to-end runs) and an existing identity file both mean the file; anything else is the Keychain.
    public static func kind(identityPath: String = RelayPaths.identity(), environment: [String: String] = ProcessInfo.processInfo.environment) -> Kind {
        environment["WB_KEYSTORE"] == "file" || FileManager.default.fileExists(atPath: identityPath) ? .file : .keychain
    }

    public static func fileStore(identityPath: String = RelayPaths.identity()) throws -> FileKeyStore {
        let store = FileKeyStore(path: identityPath)
        try store.secureDirectory()
        return store
    }

    /// True when the file holds an enrollment (a complete migration or a file-store setup).
    public static func fileHoldsEnrollment(identityPath: String = RelayPaths.identity()) -> Bool {
        guard FileManager.default.fileExists(atPath: identityPath) else { return false }
        return ((try? FileKeyStore(path: identityPath).read("config")) ?? nil) != nil
    }
}
