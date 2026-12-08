// Seals and opens the content state of the Live Activity (relay DESIGN 7.5). The widget cannot read the keychain or write the app group, so it opens the card
// with the phone's own widget key from a file of the app group container (`LiveKeyFiles`), checks it, and keeps what it drew in memory (it can read the
// container, not write it). The app writes the key, seals its own card with it, and records the card it last saw into the ledger the widget reads.
import Foundation
import WaitBoardCore

public enum LiveStateOpener {
    /// The same horizon as the push's `stale-date` (8 h): an older state is not drawn.
    public static var maxAge: TimeInterval { LiveSeal.maxAge }
    /// A state sealed this far ahead of the device clock is refused.
    public static var maxAhead: TimeInterval { LiveSeal.maxAhead }
    /// The collapse id of the card the app itself starts (a holder's activities have their own).
    public static let localCollapseId = "live-local"

    /// The card the wire holds, with the time it was sealed at, or why it cannot be drawn (the caller shows `LiveActivityState.placeholder`). Fails closed: no key
    /// file, no device id, a wire of another version, a card sealed for another phone, activity or stage, a card of another activity than the one the activity is bound to, changed, expired or empty are all refusals.
    static func verified(_ wire: LiveActivityWire, files: LiveKeyFiles, now: Date) -> Result<(state: LiveActivityState, sealedAt: Date), LiveSealRefusal> {
        guard wire.v == LiveActivityWire.version else { return .failure(.wire) }
        guard let key = files.readKey(), let me = files.readDeviceId() else { return .failure(.wire) }
        return LiveSeal.open(wire.w, key: key, context: LiveSealContext(target: me, collapseId: wire.c, stage: wire.s), now: now)
    }

    /// `nil` when it cannot be opened for any reason.
    public static func open(_ wire: LiveActivityWire, files: LiveKeyFiles, now: Date = Date()) -> LiveActivityState? {
        if case .success(let v) = verified(wire, files: files, now: now) { return v.state }
        return nil
    }

    /// Seals `state` for this device's own widget (the app's own card). `stage` is what the activity is doing: start, update or end. nil without a key.
    public static func seal(_ state: LiveActivityState, stage: LiveStage, files: LiveKeyFiles, now: Date = Date()) -> LiveActivityWire? {
        guard let key = files.readKey(), let me = files.readDeviceId() else { return nil }
        let ctx = LiveSealContext(target: me, collapseId: localCollapseId, stage: stage.rawValue)
        guard let w = try? LiveSeal.seal(state, sealedAt: now, key: key, context: ctx) else { return nil }
        return LiveActivityWire(id: "local-\(Int64(state.updatedAt.timeIntervalSince1970 * 1000))", c: ctx.collapseId, s: ctx.stage, w: w)
    }
}

/// Where the app and the widget remember what an activity last drew (the app group defaults: the app writes, the widget reads; memory in tests).
public protocol LiveLedger: AnyObject {
    func load(_ key: String) -> Data?
    func save(_ key: String, _ data: Data)
    func remove(_ key: String)
    func removeAll()
}

public final class MemoryLiveLedger: LiveLedger {
    private var items: [String: Data] = [:]
    public init() {}
    public func load(_ key: String) -> Data? { items[key] }
    public func save(_ key: String, _ data: Data) { items[key] = data }
    public func remove(_ key: String) { items[key] = nil }
    public func removeAll() { items = [:] }
    public var isEmpty: Bool { items.isEmpty }
}

public final class DefaultsLiveLedger: LiveLedger {
    private static let prefix = "live."
    private let defaults: UserDefaults
    public init(_ defaults: UserDefaults) { self.defaults = defaults }
    public func load(_ key: String) -> Data? { defaults.data(forKey: Self.prefix + key) }
    public func save(_ key: String, _ data: Data) { defaults.set(data, forKey: Self.prefix + key) }
    public func remove(_ key: String) { defaults.removeObject(forKey: Self.prefix + key) }
    public func removeAll() { for k in defaults.dictionaryRepresentation().keys where k.hasPrefix(Self.prefix) { defaults.removeObject(forKey: k) } }
}

/// What the widget extension's process remembers about each activity it drew. A rendering widget cannot write anything that lasts, so this is memory of the
/// process only: it protects while the process lives; the ledger the app wrote is the floor that outlives it.
public final class LiveCardMemory {
    public static let shared = LiveCardMemory()
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    public init() {}
    func load(_ id: String) -> Data? { lock.lock(); defer { lock.unlock() }; return items[id] }
    func save(_ id: String, _ d: Data) { lock.lock(); items[id] = d; lock.unlock() }
    public func removeAll() { lock.lock(); items = [:]; lock.unlock() }
}

extension LiveStateOpener {
    /// What an activity drew: the card, when it was sealed, and the collapse id (`c`) of the card that was accepted (nil in a record an older build wrote).
    struct Record: Codable { var state: LiveActivityState; var sealedAt: Date; var c: String? }

    private static func decode(_ data: Data?) -> Record? { data.flatMap { try? JSONDecoder().decode(Record.self, from: $0) } }

    /// The newest card drawn before (this process, or what the app recorded), if it is still young enough to be shown (an old one is as good as none).
    private static func current(_ id: String, ledger: LiveLedger, memory: LiveCardMemory, now: Date) -> Record? {
        [decode(memory.load(id)), decode(ledger.load(id))].compactMap { $0 }
            .filter { now.timeIntervalSince($0.sealedAt) <= maxAge }
            .max { $0.state.updatedAt < $1.state.updatedAt }
    }

    /// The collapse id an activity is bound to: the first one accepted, remembered by the app's ledger and this process (age does not matter: the binding lasts as long
    /// as the activity, which is what lets a relay not move a genuine card of this phone into another activity). The one change allowed is from the app's own card
    /// (`live-local`) to a holder's, once: a holder's collapse id, once recorded, is the binding. nil when nothing was accepted yet.
    static func binding(_ id: String, ledger: LiveLedger, memory: LiveCardMemory?) -> String? {
        let seen = [decode(ledger.load(id))?.c, memory.flatMap { decode($0.load(id))?.c }].compactMap { $0 }
        return seen.first { $0 != localCollapseId } ?? seen.first
    }

    /// Whether a card of collapse id `c` may follow what the activity is bound to.
    static func admits(_ c: String, bound: String?) -> Bool { bound == nil || bound == c || bound == localCollapseId }

    /// The widget's entry. Opens `wire` and accepts it only if its `updatedAt` is strictly greater than what the activity drew last (this process's memory, the
    /// app's ledger): a relay can resend an older card. A card that opened and verified but is not newer gives the card as it is (while it is within `maxAge`);
    /// a wire that cannot be opened (an older build's `{v: 1, id, e}` included) gives nil, the placeholder, never a remembered card. Nothing here logs the card.
    /// There is one summary card, so any genuine, newer card is the card: the app's own card and a holder's updates, or a push-to-start card beside an app card,
    /// must be able to follow each other; the monotonic `updatedAt` is what keeps an older one out.
    public static func resolve(_ wire: LiveActivityWire, files: LiveKeyFiles, activityId: String, ledger: LiveLedger, memory: LiveCardMemory = .shared, now: Date = Date()) -> LiveActivityState? {
        guard case .success(let v) = verified(wire, files: files, now: now) else { return nil }
        let last = current(activityId, ledger: ledger, memory: memory, now: now)
        // the card opened, but `c` is not the activity's: a relay moved a card of this phone from another activity. The card the activity has stays.
        guard admits(wire.c, bound: binding(activityId, ledger: ledger, memory: memory)) else { return last?.state }
        if let last, v.state.updatedAt <= last.state.updatedAt { return last.state }
        if let data = try? JSONEncoder().encode(Record(state: v.state, sealedAt: v.sealedAt, c: wire.c)) { memory.save(activityId, data) }
        return v.state
    }

    /// The app (foreground): records the card an activity shows now into the ledger, so the widget, whose own memory is gone when its process is, will not take an
    /// older one that the relay replays. Only a card that opens and is newer than the one recorded.
    public static func record(_ wire: LiveActivityWire, files: LiveKeyFiles, activityId: String, ledger: LiveLedger, now: Date = Date()) {
        guard case .success(let v) = verified(wire, files: files, now: now) else { return }
        guard admits(wire.c, bound: binding(activityId, ledger: ledger, memory: nil)) else { return }
        if let last = decode(ledger.load(activityId)), v.state.updatedAt <= last.state.updatedAt { return }
        if let data = try? JSONEncoder().encode(Record(state: v.state, sealedAt: v.sealedAt, c: wire.c)) { ledger.save(activityId, data) }
    }

    /// Debug builds only: which check refused `wire`, as a short reason without any of the card (for a card that shows the placeholder).
    public static func diagnose(_ wire: LiveActivityWire, files: LiveKeyFiles, now: Date = Date()) -> String {
        guard wire.v == LiveActivityWire.version else { return "wire version \(wire.v)" }
        guard files.readKey() != nil else { return "key file: missing or not 32 bytes" }
        guard let me = files.readDeviceId() else { return "device-id file: missing" }
        if wire.w.isEmpty { return "wire has no card" }
        switch LiveSeal.open(wire.w, key: files.readKey() ?? Data(), context: LiveSealContext(target: me, collapseId: wire.c, stage: wire.s), now: now) {
        case .success: return "ok (key file protection: \(files.keyProtection() ?? "n/a"))"
        case .failure(let r): return "refused: \(r.rawValue)"
        }
    }
}
