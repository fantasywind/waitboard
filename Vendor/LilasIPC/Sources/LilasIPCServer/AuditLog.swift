import Darwin
import Foundation
import LilasIPC

public enum AuditOutcome: String, Sendable, Equatable {
    case ok
    case denied
    case rateLimited = "rate-limited"
    case confirmationRequired = "confirmation-required"
    case invalid
    case error
}

/// One audited request. Never carries params, args, results or a token: only
/// who asked for what at which level, and the outcome.
public struct AuditEntry: Sendable, Equatable {
    public var connectionId: Int
    public var method: String
    public var action: String?
    public var level: AuthLevel?
    public var source: AuthSource?
    /// Signing identifier of the verified peer, when known.
    public var peer: String?
    public var outcome: AuditOutcome
    public var code: Int?

    public init(
        connectionId: Int, method: String, action: String? = nil, level: AuthLevel? = nil,
        source: AuthSource? = nil, peer: String? = nil, outcome: AuditOutcome, code: Int? = nil
    ) {
        self.connectionId = connectionId
        self.method = method
        self.action = action
        self.level = level
        self.source = source
        self.peer = peer
        self.outcome = outcome
        self.code = code
    }
}

public protocol AuditLog: Sendable {
    func record(_ entry: AuditEntry)
}

/// JSONL file, mode 0600, rotated by size. Same line shape as the TS audit
/// (`ts` in epoch milliseconds). A symlink or a file of another user is never
/// written; the entry is dropped instead.
public final class FileAuditLog: AuditLog, @unchecked Sendable {
    public static let defaultMaxBytes = 1024 * 1024
    public static let defaultKeep = 3

    public let path: String
    private let maxBytes: Int
    private let keep: Int
    private let now: @Sendable () -> Double
    private let lock = NSLock()

    public init(
        path: String,
        maxBytes: Int = FileAuditLog.defaultMaxBytes,
        keep: Int = FileAuditLog.defaultKeep,
        now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 }
    ) {
        self.path = path
        self.maxBytes = maxBytes
        self.keep = max(1, keep)
        self.now = now
        try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    public func record(_ entry: AuditEntry) {
        var object: [String: Any] = [
            "ts": now(), "connectionId": entry.connectionId, "method": entry.method, "outcome": entry.outcome.rawValue,
        ]
        if let action = entry.action { object["action"] = action }
        if let level = entry.level { object["level"] = level.rawValue }
        if let source = entry.source { object["source"] = source.rawValue }
        if let peer = entry.peer { object["peer"] = peer }
        if let code = entry.code { object["code"] = code }
        guard var line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        line.append(UInt8(ascii: "\n"))
        lock.withLock {
            if let size = fileSize(), size > 0, size + line.count > maxBytes { rotate() }
            append(line)
        }
    }

    private func fileSize() -> Int? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Int(info.st_size)
    }

    private func rotate() {
        try? FileManager.default.removeItem(atPath: "\(path).\(keep)")
        for index in stride(from: keep - 1, through: 1, by: -1) {
            rename("\(path).\(index)", "\(path).\(index + 1)")
        }
        rename(path, "\(path).1")
    }

    private func append(_ line: Data) {
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return }
        fchmod(descriptor, 0o600)
        line.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written <= 0 { return }
                offset += written
            }
        }
    }
}
