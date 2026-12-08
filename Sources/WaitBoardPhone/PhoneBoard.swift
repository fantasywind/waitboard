// Turns an `EngineView` (what the holder published, or what this phone's own round produced) into the board the screens draw.
// The Swift `Engine` is only the view reader here: it never has a network (docs/engine/DESIGN.md 1: the renderer stays in Core).
import Foundation
import WaitBoardCore

private struct NoNetwork: HTTPTransport {
    func send(_ request: URLRequest) throws -> HTTPReply { throw URLError(.notConnectedToInternet) }
}

public final class PhoneBoard {
    private let engine: Engine
    private let lock = NSLock()
    public private(set) var appliedAt: Date?

    /// `historyPath` is the SQLite file (app group container on the phone, a temporary file in tests).
    public init(historyPath: String, prefs: Prefs = Prefs()) {
        engine = Engine(client: GitHubClient(transport: NoNetwork(), tokenSource: { nil }), history: History(path: historyPath), prefs: prefs,
                        source: ManifestWatchSource(manifests: []))
        engine.mode = .follower
    }

    public func apply(_ view: EngineView, manifests: [SessionManifest], now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        engine.source = ManifestWatchSource(manifests: manifests, now: { now })
        engine.reloadSessions()
        engine.applyView(view, now: now)
        appliedAt = now
    }

    public func board(now: Date = Date()) -> BoardState { lock.lock(); defer { lock.unlock() }; return engine.board(now: now) }

    public var prefs: Prefs {
        get { lock.lock(); defer { lock.unlock() }; return engine.prefs }
        set { lock.lock(); engine.prefs = newValue; lock.unlock() }
    }
}
