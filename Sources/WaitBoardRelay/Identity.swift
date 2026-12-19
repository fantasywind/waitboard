// Device identity (DESIGN 2.1): an Ed25519 signing key and an X25519 key agreement key, an id derived from both public keys,
// and the stores that keep them (the Mac app adds a Keychain store, the agent uses a 0600 file).
import Foundation
import Crypto
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum DeviceKind: String, Codable, Equatable {
    case mac, ios
    case agentVM = "agent-vm"
    case agentCF = "agent-cf"
    public var isAgent: Bool { self == .agentVM || self == .agentCF }
    public var tier: DeviceTier { isAgent ? .agent : .human }
}

public enum DeviceRole: String, Codable, Equatable { case owner, agent }
public enum DeviceTier: String, Codable, Equatable { case human, agent }

public struct DeviceIdentity {
    public let signKey: Curve25519.Signing.PrivateKey
    public let kxKey: Curve25519.KeyAgreement.PrivateKey

    public init(signKey: Curve25519.Signing.PrivateKey = .init(), kxKey: Curve25519.KeyAgreement.PrivateKey = .init()) {
        self.signKey = signKey; self.kxKey = kxKey
    }

    public var signPub: Data { signKey.publicKey.rawRepresentation }
    public var kxPub: Data { kxKey.publicKey.rawRepresentation }
    public var deviceId: String { Self.deviceId(signPub: signPub, kxPub: kxPub) }
    public var deviceIdBytes: Data { Self.hash(signPub: signPub, kxPub: kxPub).prefix(16) }
    public var fingerprint: String { Self.fingerprint(signPub: signPub, kxPub: kxPub) }

    static func hash(signPub: Data, kxPub: Data) -> Data { Data(SHA256.hash(data: signPub + kxPub)) }

    /// First 16 bytes of SHA-256(signPub || kxPub) as 26 base32 characters.
    public static func deviceId(signPub: Data, kxPub: Data) -> String { Base32.encode(hash(signPub: signPub, kxPub: kxPub).prefix(16)) }

    /// First 10 bytes of the same hash as 16 base32 characters in four groups of four: `k7qm-2xra-b4cd-e5fg`.
    public static func fingerprint(signPub: Data, kxPub: Data) -> String {
        let s = Base32.encode(hash(signPub: signPub, kxPub: kxPub).prefix(10))
        return stride(from: 0, to: s.count, by: 4).map { i in String(s.dropFirst(i).prefix(4)) }.joined(separator: "-")
    }

    /// The 16 bytes of a device id, only for the canonical spelling (decoding then encoding gives the same string back).
    public static func idBytes(of deviceId: String) -> Data? {
        guard let d = Base32.decode(deviceId), d.count == 16, Base32.encode(d) == deviceId else { return nil }
        return d
    }

    public static func isCanonical(_ deviceId: String) -> Bool { idBytes(of: deviceId) != nil }
}

/// Where a device keeps its private keys, vault keys and trusted-device list.
public protocol KeyStore: AnyObject {
    func read(_ name: String) throws -> Data?
    func write(_ name: String, _ data: Data) throws
    func remove(_ name: String) throws
    func names() throws -> [String]
}

public extension KeyStore {
    func loadIdentity() throws -> DeviceIdentity? {
        guard let s = try read("signKey"), let k = try read("kxKey") else { return nil }
        return DeviceIdentity(signKey: try .init(rawRepresentation: s), kxKey: try .init(rawRepresentation: k))
    }

    func saveIdentity(_ id: DeviceIdentity) throws {
        try write("signKey", id.signKey.rawRepresentation)
        try write("kxKey", id.kxKey.rawRepresentation)
    }

    /// The stored identity, or a fresh one that is stored first.
    func identity() throws -> DeviceIdentity {
        if let id = try loadIdentity() { return id }
        let id = DeviceIdentity()
        try saveIdentity(id)
        return id
    }

    func wipe() throws { for n in try names() { try remove(n) } }
}

public final class MemoryKeyStore: KeyStore {
    private var items: [String: Data] = [:]
    private let lock = NSLock()
    public init() {}
    public func read(_ name: String) throws -> Data? { lock.lock(); defer { lock.unlock() }; return items[name] }
    public func write(_ name: String, _ data: Data) throws { lock.lock(); items[name] = data; lock.unlock() }
    public func remove(_ name: String) throws { lock.lock(); items[name] = nil; lock.unlock() }
    public func names() throws -> [String] { lock.lock(); defer { lock.unlock() }; return Array(items.keys) }
}

/// The C `write`, which the store's own `write(_:_:)` would otherwise shadow.
private func posixWrite(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Int { write(fd, p, n) }

/// One JSON file (mode 0600) holding every item base64url encoded: the agent's `/data/identity.json`.
public final class FileKeyStore: KeyStore {
    private let path: String
    private let lock = NSLock()
    public init(path: String) { self.path = path }

    /// The directory the file lives in, created (0700) if needed and forced to 0700 if it exists with another mode. Call it at start-up.
    public func secureDirectory() throws {
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent().path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(dir, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        // Earlier builds excluded the whole folder, which also kept history.sqlite and state.json out of backups: lift that, keep only the key file excluded.
        Self.includeInBackup(dir)
        if FileManager.default.fileExists(atPath: path) { Self.excludeFromBackup(path) }
    }

    /// The extended attribute Time Machine and Migration Assistant look at. `URLResourceValues.isExcludedFromBackup` answers from a cache and is also true for children of
    /// an excluded folder, so neither the guards nor the tests rely on it: the attribute itself is read and written.
    static let backupExclusionAttribute = "com.apple.metadata:com_apple_backup_excludeItem"

    /// Marks `path` as excluded from Time Machine and Migration Assistant. The flag lives on the inode, so a file that is replaced by `rename` needs it again.
    /// Only the identity file gets it, never its folder: the folder also holds data that belongs in a backup.
    public static func excludeFromBackup(_ path: String) {
        #if canImport(Darwin)
        var url = URL(fileURLWithPath: path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        #endif
    }

    /// Removes the exclusion from `path` (a folder that an earlier build excluded as a whole). A no-op when the flag is not set.
    public static func includeInBackup(_ path: String) {
        #if canImport(Darwin)
        guard isExcludedFromBackup(path) else { return }
        // dropping the attribute itself is exact; setting the resource value to false can leave a marker that merely says "not excluded"
        removexattr(path, backupExclusionAttribute, XATTR_NOFOLLOW)
        #endif
    }

    /// True when `path` itself carries the exclusion attribute (read with `getxattr`, never from the resource value cache).
    public static func isExcludedFromBackup(_ path: String) -> Bool {
        #if canImport(Darwin)
        return getxattr(path, backupExclusionAttribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
        #else
        return false
        #endif
    }

    /// A missing file is an empty store; a file that cannot be read or does not parse is an error (an empty answer would look like "never enrolled" and a later
    /// write would then replace the real keys).
    private func load() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: path) else { return [:] }
        guard let d = FileManager.default.contents(atPath: path) else { throw CocoaError(.fileReadNoPermission) }
        return try JSONDecoder().decode([String: String].self, from: d)
    }

    private func save(_ o: [String: String]) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
        // the private file is created exclusively with its final mode (never readable by others, never following a planted link), filled, synced and renamed over
        // the old one (replaceItemAt is not dependable on Linux)
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var done = false
        defer { if !done { close(fd); unlink(tmp) } }
        let data = try JSONEncoder().encode(o)
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = posixWrite(fd, raw.baseAddress! + offset, raw.count - offset)
                guard n > 0 else { throw CocoaError(.fileWriteUnknown) }
                offset += n
            }
        }
        guard fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
        guard close(fd) == 0 else { done = false; throw CocoaError(.fileWriteUnknown) }
        done = true
        // the new inode has no exclusion flag of its own: set it before the rename so the key is never in a backup, not even for an instant
        Self.excludeFromBackup(tmp)
        guard rename(tmp, path) == 0 else { unlink(tmp); throw CocoaError(.fileWriteUnknown) }
    }

    public func read(_ name: String) throws -> Data? { lock.lock(); defer { lock.unlock() }; return try load()[name].flatMap(Base64URL.decode) }
    public func write(_ name: String, _ data: Data) throws { lock.lock(); defer { lock.unlock() }; var o = try load(); o[name] = Base64URL.encode(data); try save(o) }
    public func remove(_ name: String) throws { lock.lock(); defer { lock.unlock() }; var o = try load(); guard o[name] != nil else { return }; o[name] = nil; try save(o) }
    public func names() throws -> [String] { lock.lock(); defer { lock.unlock() }; return Array(try load().keys) }
}
