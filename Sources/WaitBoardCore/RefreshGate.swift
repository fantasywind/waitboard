// Decides which polls the panel shows as "refreshing". Background polls can take seconds and run every 15 s, so showing
// them would keep the refresh glyph spinning for good. Only a poll the user asked for (refresh button) or the first one
// after the panel opened is shown.
import Foundation

/// Thread-safe: armed from the main thread, taken on the engine queue.
public final class RefreshGate {
    /// Shortest time a visible refresh stays up, so a quick poll is still seen.
    public static let minimumVisible: TimeInterval = 0.6

    /// Longest a visible refresh stays up; a slower poll finishes in the background.
    public static let maximumVisible: TimeInterval = 8

    private var armed = false
    private let lock = NSLock()

    public init() {}

    /// The next poll should be shown.
    public func arm() { lock.lock(); armed = true; lock.unlock() }

    /// A poll is starting: whether to show it. Consumes the request, so later background polls stay hidden.
    public func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let was = armed
        armed = false
        return was
    }

    /// How much longer a visible refresh must stay up after a poll that started `elapsed` seconds ago finished.
    public static func remainingVisible(elapsed: TimeInterval) -> TimeInterval {
        max(0, minimumVisible - elapsed)
    }
}
