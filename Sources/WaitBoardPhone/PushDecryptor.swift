// The Notification Service Extension's job (relay DESIGN 7.5): open the sealed event of a push, render it in the device language, and remember the id so the app does
// not show it a second time. Pure logic: the extension only copies the result into `UNMutableNotificationContent`.
import Foundation
import WaitBoardCore
import WaitBoardRelay

public struct PushContent: Codable, Equatable {
    public enum Level: String, Codable { case active, passive }
    public var eventId: String
    public var collapseId: String
    public var title: String
    public var body: String
    /// The row the notice belongs to; notices of one row stack under one thread.
    public var threadId: String?
    /// Failures play a sound, passes do not (as on the Mac).
    public var sound: Bool
    public var level: Level
    public var actionURL: String?
    public var failCount: Int
    public var passCount: Int

    public static func make(event: NoticeEvent, eventId: String) -> PushContent {
        let n = NoticeRenderer.render(event)
        // the URL comes from GitHub data inside the event: only what SafeURL lets through is ever opened from a banner
        let safe = SafeURL.check(n.actionURL)?.absoluteString
        let failed = event.hasFailure || event.kind == .trainStalled
        return PushContent(eventId: eventId, collapseId: event.id, title: n.title, body: n.body, threadId: event.rowKey, sound: failed, level: failed ? .active : .passive,
                           actionURL: safe, failCount: event.failCount, passCount: event.passCount)
    }
}

/// The text of what was shown for an event id, kept so a push that arrives after the app already showed the event can replace the banner with the same text.
public final class RenderedCache {
    private let dir: URL
    public init(directory: URL) { dir = directory; try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }

    private func url(_ id: String) -> URL? {
        // ids are base32 from the sender; refuse anything else instead of building a path from it
        id.isEmpty || id.count > 64 || !id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) ? nil : dir.appendingPathComponent("\(id).json")
    }

    /// `maxAge`: a cached text is only repeated shortly after it was shown, so a relay that sends an old id cannot make old content appear again.
    public func read(_ id: String, now: Date = Date(), maxAge: TimeInterval = RelayRuntime.staleEventAge) -> PushContent? {
        guard let u = url(id), let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, abs(now.timeIntervalSince(m)) <= maxAge else { return nil }
        return (try? Data(contentsOf: u)).flatMap { try? JSONDecoder().decode(PushContent.self, from: $0) }
    }

    /// The URL a tap on a notification may open. The plaintext `url` of a push is the relay's and is never used: only the action URL of content
    /// that was decrypted here (stored under the event id, kept as long as `prune` keeps it) counts. Unknown id: nil, the tap only opens the app.
    public func tapURL(userInfo: [AnyHashable: Any], now: Date = Date()) -> URL? {
        guard let id = (userInfo["wb"] as? [String: Any])?["id"] as? String,
              let c = read(id, now: now, maxAge: 7 * 86400) else { return nil }
        return SafeURL.check(c.actionURL)
    }

    public func write(_ c: PushContent, now: Date = Date()) {
        guard let u = url(c.eventId), let d = try? JSONEncoder().encode(c) else { return }
        try? d.write(to: u, options: .atomic)
        prune(now: now)
    }

    /// 7 days, like `delivered_events`.
    func prune(now: Date, keep: TimeInterval = 7 * 86400) {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(m) > keep { try? FileManager.default.removeItem(at: f) }
        }
    }
}

public enum PushOutcome: Equatable {
    /// Decrypted now.
    case rendered(PushContent)
    /// The app (or an earlier push) already showed this id: the same content again, so the banner is replaced under the same collapse id.
    case duplicate(PushContent)
    /// Could not open it (no enrollment, wrong key, not for this device): the placeholder the relay sent stays.
    case placeholder(reason: String)
}

public final class PushDecryptor {
    private let store: KeyStore
    private let history: History
    private let cache: RenderedCache
    private let clock: () -> Date
    private let transport: HTTPTransport

    public init(store: KeyStore, history: History, cache: RenderedCache, transport: HTTPTransport = URLSessionTransport(), clock: @escaping () -> Date = { Date() }) {
        self.store = store; self.history = history; self.cache = cache; self.transport = transport; self.clock = clock
    }

    /// `userInfo` of the push: `{"aps": …, "wb": {"v": 1, "id": "<event id>", "e": "<envelope, base64url>"}}`.
    public func handle(userInfo: [AnyHashable: Any]) -> PushOutcome {
        guard let wb = userInfo["wb"] as? [String: Any], wb["v"] as? Int == 1, let id = wb["id"] as? String, let envelope = wb["e"] as? String else { return .placeholder(reason: "payload") }
        let now = clock()
        if let c = cache.read(id, now: now) { return .duplicate(c) }
        // shown before (by the app or an earlier push) but too long ago to repeat: a replay
        if history.wasNotified("delivered:\(id)") { return .placeholder(reason: "already delivered") }
        guard let enrolled = try? Enrollment.restore(store: store), let session = try? enrolled.session(store: store, transport: transport) else { return .placeholder(reason: "not enrolled") }
        let opened: (event: NoticeEvent, header: EnvelopeHeader)?
        do { opened = try session.openNotice(id: id, envelope: envelope) } catch { return .placeholder(reason: "open: \(LogSafe.clean("\(error)"))") }
        guard let opened else { return .placeholder(reason: "schema") }
        switch RelayRuntime.eventAge(createdAtMs: opened.header.createdAt, now: now) {
        case .future: return .placeholder(reason: "dated in the future")
        case .stale: return .placeholder(reason: "stale")     // the app counts it into the away summary when it catches up
        case .fresh: break
        }
        let seenKey = "event:\(opened.header.senderId):\(id)"
        if history.wasNotified(seenKey) { return .placeholder(reason: "already seen") }
        history.markNotified("event:\(opened.header.senderId):\(id)", at: now)
        let content = PushContent.make(event: opened.event, eventId: id)
        history.markNotified("delivered:\(id)", at: now)
        cache.write(content, now: now)
        return .rendered(content)
    }
}
