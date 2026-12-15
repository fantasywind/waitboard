import CryptoKit
import Darwin
import Foundation
import LilasIPC

/// Pairing tokens, read side. The daemon (TS `lilas ipc pair`) writes
/// `pairings.json`; a Swift server only reads it. The format, the token shape
/// and the hash follow `pairing-token.golden.json`, shared with the TS side.
public enum PairingToken {
    public static let prefix = "lipc_"
    private static let bodyLength = 43

    /// `lipc_` + 43 base64url characters (32 bytes, no padding).
    public static func isWellFormed(_ value: String) -> Bool {
        guard value.hasPrefix(prefix) else { return false }
        let body = value.dropFirst(prefix.count)
        return body.utf8.count == bodyLength && body.utf8.allSatisfy { byte in
            (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D || byte == 0x5F
        }
    }

    /// SHA-256 of the UTF-8 token as lowercase hex.
    public static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct PairingRecord: Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let hash: String
    public let scopes: [String]
    /// Epoch milliseconds, as the TS side writes them.
    public let createdAt: Double
    public let expiresAt: Double
    public let revokedAt: Double?

    public init(
        id: String, label: String = "", hash: String, scopes: [String] = [],
        createdAt: Double, expiresAt: Double, revokedAt: Double? = nil
    ) {
        self.id = id
        self.label = label
        self.hash = hash
        self.scopes = scopes
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
    }
}

public protocol PairingStore: Sendable {
    /// A snapshot of every record. Unreadable, insecure or corrupt means empty.
    func load() -> [PairingRecord]
}

/// Reads the daemon's `pairings.json` on every call, so a revocation or an
/// expiry applies to the very next request. The file must be a regular file
/// (not a symlink) owned by the current user with no group or other access.
public struct FilePairingStore: PairingStore {
    public let path: String
    private let uid: uid_t

    public init(path: String, uid: uid_t = getuid()) {
        self.path = path
        self.uid = uid
    }

    private struct FileShape: Decodable {
        let version: Int
        let pairings: [PairingRecord]
    }

    public func load() -> [PairingRecord] {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return [] }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == uid,
              info.st_mode & 0o077 == 0,
              info.st_size <= 4 * 1024 * 1024
        else { return [] }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let data = try? handle.readToEnd(),
              let shape = try? JSONDecoder().decode(FileShape.self, from: data),
              shape.version == 1
        else { return [] }
        return shape.pairings
    }
}

/// Scope rules, the same as the TS authorizer:
/// a token always grants read; write is limited to the action ids (and
/// optionally `config.set`) in its scopes; a high-risk action is never allowed.
public struct PairingAuthorizer: Authorizer {
    public static let configSetScope = "config.set"

    private let store: PairingStore
    private let highRiskActions: Set<String>
    private let now: @Sendable () -> Date

    public init(
        store: PairingStore,
        highRiskActions: Set<String> = ActionRegistry.provisionalHighRiskActions,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.highRiskActions = highRiskActions
        self.now = now
    }

    public func authorize(_ request: AuthRequest) -> AuthDecision {
        guard let token = request.credentials.pairingToken else {
            return .denied(reason: "no token")
        }
        guard PairingToken.isWellFormed(token) else { return .denied(reason: "invalid token") }
        guard let record = Self.match(store.load(), token: token) else {
            return .denied(reason: "unknown token")
        }
        let nowMs = now().timeIntervalSince1970 * 1000
        if record.revokedAt != nil { return .denied(reason: "revoked") }
        if record.expiresAt <= nowMs { return .denied(reason: "expired") }
        return allows(record, request)
            ? .allowed(.pairingToken)
            : .denied(reason: "outside token scope")
    }

    private func allows(_ record: PairingRecord, _ request: AuthRequest) -> Bool {
        switch request.level {
        case .read: return true
        case .highRisk: return false
        case .write:
            if request.method == IPCProtocol.Method.configSet {
                return record.scopes.contains(Self.configSetScope)
            }
            guard request.method == IPCProtocol.Method.invoke, let action = request.action else { return false }
            return !highRiskActions.contains(action) && record.scopes.contains(action)
        }
    }

    /// Every stored hash is compared in constant time and the loop never exits
    /// early, so timing does not reveal which record (if any) matched.
    static func match(_ records: [PairingRecord], token: String) -> PairingRecord? {
        let presented = Array(PairingToken.hash(token).utf8)
        var found: PairingRecord?
        for record in records {
            let stored = Array(record.hash.utf8)
            let same = constantTimeEqual(stored, presented)
            if same && found == nil { found = record }
        }
        return found
    }

    static func constantTimeEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
        return difference == 0
    }
}
