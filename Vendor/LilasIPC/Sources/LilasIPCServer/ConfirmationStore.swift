import CryptoKit
import Foundation
import LilasIPC
import Security

/// Pending human confirmations of high-risk `invoke` calls, in memory only.
///
/// A high-risk call without a proof creates one entry bound to the action and
/// a SHA-256 digest of its args. The caller learns only the id; the nonce goes
/// out on a `confirmation.requested` event to explicitly subscribed clients (a
/// human-facing app). Retrying with id and nonce runs the action once: the
/// entry is removed on every attempt, successful or not.
final class ConfirmationStore: @unchecked Sendable {
    static let ttlSeconds = 120.0
    static let maxPending = 32

    struct Pending {
        let id: String
        let nonce: String
    }

    private struct Entry {
        let id: String
        let nonce: String
        let action: String
        let digest: String
        let expiresAt: Double
    }

    private let now: @Sendable () -> Double
    private let lock = NSLock()
    private var entries: [Entry] = []

    /// `now` returns epoch seconds.
    init(now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.now = now
    }

    var count: Int { lock.withLock { entries.count } }

    func create(action: String, args: ActionArgs) -> Pending {
        let entry = Entry(
            id: "cfm_" + Self.randomHex(16), nonce: Self.randomHex(16), action: action,
            digest: Self.digest(action: action, args: args), expiresAt: now() + Self.ttlSeconds
        )
        lock.withLock {
            entries.append(entry)
            if entries.count > Self.maxPending { entries.removeFirst(entries.count - Self.maxPending) }
        }
        return Pending(id: entry.id, nonce: entry.nonce)
    }

    /// True when the proof matches a live entry for this very action and args.
    /// The entry is gone afterwards either way.
    func consume(id: String, nonce: String, action: String, args: ActionArgs) -> Bool {
        let taken: Entry? = lock.withLock {
            guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
            return entries.remove(at: index)
        }
        guard let entry = taken else { return false }
        // Evaluate every check so the time taken does not depend on which failed.
        let live = now() < entry.expiresAt
        let nonceMatches = Self.constantTimeEquals(entry.nonce, nonce)
        let sameCall = entry.action == action && Self.constantTimeEquals(entry.digest, Self.digest(action: action, args: args))
        return live && nonceMatches && sameCall
    }

    static func digest(action: String, args: ActionArgs) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // A flat list of strings: unambiguous whatever the keys and values hold.
        var parts = [action]
        for key in args.keys.sorted() {
            parts.append(key)
            parts.append((try? encoder.encode(args[key])).map { String(decoding: $0, as: UTF8.self) } ?? "")
        }
        let payload = (try? JSONEncoder().encode(parts)) ?? Data()
        return SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        var difference = UInt8(truncatingIfNeeded: a.count ^ b.count)
        for index in 0..<max(a.count, b.count) {
            difference |= (index < a.count ? a[index] : 0) ^ (index < b.count ? b[index] : 0)
        }
        return difference == 0
    }

    static func randomHex(_ byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        if SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            bytes = bytes.map { _ in UInt8.random(in: 0...255, using: &generator) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
