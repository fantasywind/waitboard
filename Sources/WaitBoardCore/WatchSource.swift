// What the engine watches: today's local sessions, or the sessions other devices published (relay DESIGN 8.5).
import Foundation

public enum EngineMode: String, Codable, Equatable { case standalone, holder, follower, degraded }

public protocol WatchSource {
    func load() -> SessionLoadResult
    func contexts(for sessions: [Session]) -> [String: GitContext]
}

/// Today's behaviour: Claude Code's jobs directory and the repos on this machine.
public struct LocalWatchSource: WatchSource {
    public let loader: SessionLoader
    public init(loader: SessionLoader = SessionLoader()) { self.loader = loader }
    public func load() -> SessionLoadResult { loader.load() }
    public func contexts(for sessions: [Session]) -> [String: GitContext] {
        var out: [String: GitContext] = [:]
        for s in sessions { if let c = RepoResolver.resolve(cwd: s.cwd) { out[s.id] = c } }
        return out
    }
}

/// What a Mac publishes about its sessions (device manifest, type 4). `cwd` never leaves the Mac.
public struct SessionManifest: Codable, Equatable {
    public static let schema = 1
    public var sessions: [Session]
    public var contexts: [String: GitContext]
    public var formatUnreadable: Bool
    public var total: Int
    public var timeZone: String
    public var updatedAt: Date

    public init(sessions: [Session], contexts: [String: GitContext], formatUnreadable: Bool, total: Int, timeZone: String = TimeZone.current.identifier, updatedAt: Date) {
        self.sessions = sessions.map { var s = $0; s.cwd = ""; return s }
        self.contexts = contexts; self.formatUnreadable = formatUnreadable; self.total = total; self.timeZone = timeZone; self.updatedAt = updatedAt
    }

    public static func of(_ load: SessionLoadResult, contexts: [String: GitContext], now: Date) -> SessionManifest {
        SessionManifest(sessions: load.sessions, contexts: contexts, formatUnreadable: load.formatUnreadable, total: load.total, updatedAt: now)
    }
}

/// The union of the Mac manifests that are not older than 7 days. A session id seen twice keeps the entry that was updated last.
public struct ManifestWatchSource: WatchSource {
    public static let maxAge: TimeInterval = 7 * 86400
    public var manifests: [SessionManifest]
    public var now: () -> Date
    public init(manifests: [SessionManifest], now: @escaping () -> Date = { Date() }) { self.manifests = manifests; self.now = now }

    private var fresh: [SessionManifest] { manifests.filter { now().timeIntervalSince($0.updatedAt) <= Self.maxAge } }

    public func load() -> SessionLoadResult {
        var byId: [String: Session] = [:]
        for m in fresh {
            for s in m.sessions where (byId[s.id]?.updatedAt ?? .distantPast) <= (s.updatedAt ?? .distantPast) { byId[s.id] = s }
        }
        return SessionLoadResult(sessions: byId.values.sorted { $0.id < $1.id }, total: fresh.reduce(0) { $0 + $1.total }, failures: 0)
    }

    public func contexts(for sessions: [Session]) -> [String: GitContext] {
        var out: [String: GitContext] = [:]
        for m in fresh { for (id, c) in m.contexts { out[id] = out[id] ?? c } }
        return out.filter { id, _ in sessions.contains { $0.id == id } }
    }
}

/// A Mac holder: its own sessions plus the other Macs' (by session id, the local one wins).
public struct UnionWatchSource: WatchSource {
    public let primary: WatchSource
    public let secondary: WatchSource
    public init(primary: WatchSource, secondary: WatchSource) { self.primary = primary; self.secondary = secondary }

    public func load() -> SessionLoadResult {
        let a = primary.load(), b = secondary.load()
        let have = Set(a.sessions.map(\.id))
        return SessionLoadResult(sessions: a.sessions + b.sessions.filter { !have.contains($0.id) }, total: a.total + b.total, failures: a.failures + b.failures)
    }

    public func contexts(for sessions: [Session]) -> [String: GitContext] {
        let local = primary.contexts(for: sessions)
        return secondary.contexts(for: sessions).merging(local) { _, mine in mine }
    }
}
