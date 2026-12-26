// The unpaired (no relay) loop of `waitboard-agent run --mac-host`: poll GitHub for this Mac, publish what the app would publish
// (state.json, board-summary.json) and a heartbeat that tells the app to stop polling. Called about once a second from one queue.
import Foundation
import WaitBoardCore

public struct MacHostStatus: Codable, Equatable {
    public var updatedAt: Date
    public var pid: Int32
    public var mode: String
    public var lastPollAt: Date?
    public var pollCount: Int
    public var githubRequestsThisHour: Int
    public init(updatedAt: Date, pid: Int32, mode: String, lastPollAt: Date?, pollCount: Int, githubRequestsThisHour: Int) {
        self.updatedAt = updatedAt; self.pid = pid; self.mode = mode; self.lastPollAt = lastPollAt; self.pollCount = pollCount; self.githubRequestsThisHour = githubRequestsThisHour
    }
    public static func path(agentDir: String = MacHost.agentDir) -> String { agentDir + "/agent-status.json" }
}

public final class MacHostLoop {
    public let engine: Engine
    public let supportDir: String
    public let pid: Int32
    public private(set) var pollCount = 0
    public private(set) var lastPollAt: Date?
    private var lock: AgentLock?
    private var nextPollAt = Date.distantPast
    private var lastSessionReload = Date.distantPast
    private let loadPrefs: () -> Prefs
    private let savePrefs: (Prefs) -> Void

    public init(engine: Engine, supportDir: String = MacHost.supportDir, pid: Int32 = ProcessInfo.processInfo.processIdentifier,
                loadPrefs: @escaping () -> Prefs = { PrefsStore.load() }, savePrefs: @escaping (Prefs) -> Void = { PrefsStore.save($0) }) {
        self.engine = engine; self.supportDir = supportDir; self.pid = pid
        self.loadPrefs = loadPrefs; self.savePrefs = savePrefs
    }

    public var lockPath: String { supportDir + "/agent.lock" }
    public var holdsLock: Bool { lock != nil }

    /// One turn: take the poller lock first (held for the whole poll, however long it runs, so the app never polls beside it), poll when due, then the files.
    /// Returns false without polling when another process holds the lock.
    @discardableResult
    public func step(now: Date = Date()) -> Bool {
        if lock == nil { lock = AgentLock.tryAcquire(path: lockPath) }
        guard lock != nil else { return false }
        try? AgentPresence(pid: pid, updatedAt: now).write(path: supportDir + "/agent-alive.json")
        var polled = false
        let changes = RunCLI.pending(directory: supportDir + "/run-requests", now: now)
        if !changes.isEmpty {
            changes.forEach(engine.runChanged)
            nextPollAt = now
        }
        // `notify-session` is left for the app: this process cannot show a notification
        let acked = AckCLI.pendingKeys(directory: supportDir + "/ack-requests", now: now)
        engine.seenFailures.formUnion(acked)
        let watch = WatchCLI.pending(directory: supportDir + "/watch-requests", now: now)
        if !watch.isEmpty {
            var prefs = loadPrefs()      // as saved now: the app may have changed them since this process started
            WatchCLI.apply(watch, to: &prefs)
            savePrefs(prefs)
            engine.prefs = prefs
            nextPollAt = now
        }
        if now >= nextPollAt {
            if now.timeIntervalSince(lastSessionReload) >= 30 || pollCount == 0 { engine.reloadSessions(); lastSessionReload = now }
            engine.poll(now: now)
            pollCount += 1; lastPollAt = now; polled = true
            nextPollAt = now.addingTimeInterval(engine.nextInterval())
            try? engine.waitState(now: now).write(path: supportDir + "/state.json")
            writeSummary(now: now)
        } else if !acked.isEmpty, pollCount > 0 {
            writeSummary(now: now)
        }
        let s = MacHostStatus(updatedAt: now, pid: pid, mode: "standalone", lastPollAt: lastPollAt, pollCount: pollCount, githubRequestsThisHour: engine.usedThisHour)
        try? WaitJSON.writeAtomically(try WaitJSON.encoder.encode(s), to: MacHostStatus.path(agentDir: supportDir + "/agent"), privateToOwner: true)
        return polled
    }

    private func writeSummary(now: Date) {
        let path = supportDir + "/board-summary.json"
        try? engine.boardSummary(now: now, previous: BoardSummary.read(path: path)).write(path: path)
    }

    /// The agent stops: the lock goes so the app takes the polling back at once.
    public func stop() {
        AgentPresence.remove(path: supportDir + "/agent-alive.json")
        lock?.release(); lock = nil
    }
}
