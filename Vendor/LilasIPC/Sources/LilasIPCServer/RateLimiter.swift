import Foundation

/// Token bucket per caller identity. Each identity starts with `capacity`
/// tokens and regains `refillPerSecond` per second up to `capacity`. An empty
/// bucket refuses the request (the server answers rate-limited).
///
/// Buckets belong to an identity, never to a connection: reconnecting does
/// not hand out a fresh bucket. A bucket is not dropped when its connection
/// closes; it ages out by itself (it is full again after `capacity /
/// refillPerSecond` seconds, so forgetting it loses nothing) and the least
/// recently used ones are evicted once `maxKeys` is exceeded.
public final class RateLimiter: @unchecked Sendable {
    public static let defaultCapacity = 50.0
    public static let defaultRefillPerSecond = 25.0
    public static let defaultMaxKeys = 1024

    private struct Bucket {
        var tokens: Double
        var at: Double
    }

    private let capacity: Double
    private let refillPerSecond: Double
    private let maxKeys: Int
    private let now: @Sendable () -> Double
    private let lock = NSLock()
    private var buckets: [String: Bucket] = [:]

    /// `now` returns milliseconds on any monotonic clock.
    public init(
        capacity: Double = RateLimiter.defaultCapacity,
        refillPerSecond: Double = RateLimiter.defaultRefillPerSecond,
        maxKeys: Int = RateLimiter.defaultMaxKeys,
        now: @escaping @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
    ) {
        precondition(capacity >= 1 && refillPerSecond > 0 && maxKeys >= 1, "invalid rate limit")
        self.capacity = capacity
        self.refillPerSecond = refillPerSecond
        self.maxKeys = maxKeys
        self.now = now
    }

    /// `key` names the caller: see `IPCServer.rateLimitKey`.
    public func tryTake(key: String) -> Bool {
        lock.withLock {
            let at = now()
            let available: Double
            if let previous = buckets[key] {
                available = min(capacity, previous.tokens + max(0, at - previous.at) / 1000 * refillPerSecond)
            } else {
                available = capacity
            }
            let allowed = available >= 1
            buckets[key] = Bucket(tokens: allowed ? available - 1 : available, at: at)
            if buckets.count > maxKeys { evict(keeping: key) }
            return allowed
        }
    }

    /// Drops the least recently used quarter, never the bucket in use.
    private func evict(keeping key: String) {
        let drop = max(1, maxKeys / 4)
        buckets.filter { $0.key != key }
            .sorted { $0.value.at < $1.value.at }
            .prefix(drop)
            .forEach { buckets.removeValue(forKey: $0.key) }
    }

    var keyCount: Int { lock.withLock { buckets.count } }
}
