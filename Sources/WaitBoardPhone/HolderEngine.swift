// The polling side of the phone: one round of the TypeScript engine, behind a protocol so the runtime can be tested without JavaScriptCore or a network.
import Foundation
import WaitBoardCore

/// What one round of the engine produced.
public struct PhoneRound {
    public var view: EngineView
    /// Raw notice candidates (every kind, no preferences applied); the runtime plans them per device.
    public var events: [NoticeEvent]
    public var nextInterval: TimeInterval
    public init(view: EngineView, events: [NoticeEvent] = [], nextInterval: TimeInterval) { self.view = view; self.events = events; self.nextInterval = nextInterval }
}

public struct RoundInputs {
    public var prefs: Prefs
    public var manifest: SessionManifest?
    public var waiters: [WaitRequest]
    public var demand: Bool
    public init(prefs: Prefs = Prefs(), manifest: SessionManifest? = nil, waiters: [WaitRequest] = [], demand: Bool = false) {
        self.prefs = prefs; self.manifest = manifest; self.waiters = waiters; self.demand = demand
    }
}

public protocol HolderEngine: AnyObject {
    /// Run the due poll. A previous holder's state (hand-over) is imported first when `warmStart` is given; it replaces whatever the engine knew.
    func round(now: Date, inputs: RoundInputs, warmStart: EngineState?) async throws -> PhoneRound
    /// The state to hand to the next holder, nil when no round has run yet.
    func exportState() async -> EngineState?
    /// Forget everything (lease lost, sign-out).
    func reset()
}

/// Merge the manifests of several Macs into one (the engine takes one): a session id seen twice keeps the entry that was updated last (relay DESIGN 8.5).
public enum ManifestMerge {
    public static func union(_ manifests: [SessionManifest], now: Date = Date()) -> SessionManifest? {
        let fresh = manifests.filter { now.timeIntervalSince($0.updatedAt) <= ManifestWatchSource.maxAge }
        guard !fresh.isEmpty else { return nil }
        var sessions: [String: Session] = [:], contexts: [String: GitContext] = [:]
        for m in fresh.sorted(by: { $0.updatedAt < $1.updatedAt }) {
            for s in m.sessions { sessions[s.id] = s; contexts[s.id] = m.contexts[s.id] ?? contexts[s.id] }
        }
        return SessionManifest(sessions: sessions.values.sorted { $0.id < $1.id }, contexts: contexts, formatUnreadable: fresh.contains { $0.formatUnreadable },
                               total: sessions.count, timeZone: fresh.last?.timeZone ?? TimeZone.current.identifier, updatedAt: fresh.map(\.updatedAt).max() ?? now)
    }
}
