// The relay of this Mac, running in the agent (docs/design/relay-in-agent.md 1, 2): the same `RelayManager` the app used to run, hosted by the agent's engine,
// sensors and files. The agent holds `relay-owner.lock` for as long as this object lives; the app (if any) only looks and sends actions.
#if os(macOS)
import Foundation
import WaitBoardAgentIPC
import WaitBoardCore
import WaitBoardHost
import WaitBoardRelay

public final class RelayHost: RelayHosting {
    public let engine: Engine
    public let work = DispatchQueue(label: "waitboard.agent.relay")
    public let manager: RelayManager
    public let model = RelayModel()
    public let sensors = AgentSensors()
    private let supportDir: String
    private let ownerLock: AgentLock
    private let ipc: AgentIPCService?
    private let log: (String) -> Void
    private let lock = NSLock()
    private var _prefs: Prefs
    private var lastSavedPrefs: Prefs
    private var ring = NoticeRing()
    private var consumer = NoticeConsumerTracker()
    private var _prefsRevision = 0
    private var lane: DispatchSourceTimer?
    private var hostLock: AgentLock?
    private var hostStateAt: Date?
    private let pid = ProcessInfo.processInfo.processIdentifier

    /// `ownerLock` is the already held `relay-owner.lock`: the host never takes it, it only keeps it until `stop()`.
    public init(ownerLock: AgentLock, supportDir: String = MacHost.supportDir, githubAPI: String, tokens: GitHubTokenProvider = GhCLIToken(), ipc: AgentIPCService?, identity: AgentIdentityStore,
                log: @escaping (String) -> Void) {
        self.ownerLock = ownerLock; self.supportDir = supportDir; self.ipc = ipc; self.log = log
        let history = History(path: supportDir + "/history.sqlite")      // the app's file: see the design note, "history.sqlite"
        let prefs = PrefsStore.load()
        _prefs = prefs; lastSavedPrefs = prefs
        engine = Engine(client: GitHubClient(tokens: tokens, usage: UsageMeter(history: history), baseURL: githubAPI), history: history, prefs: prefs, source: LocalWatchSource())
        manager = RelayManager(sensors: sensors, makeKeyStore: { try identity.open() },
                               hostName: { Host.current().localizedName })
        manager.afterLeave = { identity.destroyAll() }       // false: something is left, the state is kept and the removal is retried
        manager.acquiresOwnerLock = false
        manager.requiresCompleteEnrollment = { !($0 is FileKeyStore) }      // the agent's Keychain items: `config` there means keys, vault key and trust record are there; the hand over file is the old reading
        manager.supportDir = supportDir
        manager.ownerKind = .agent
        // nobody reads the notice ring unless the app is attached: say so, and the planner sends the notices to another device instead
        manager.canDisplayNotices = { [weak self] in self?.hasNoticeConsumer ?? false }
    }

    public var prefsRevision: Int { lock.lock(); defer { lock.unlock() }; return _prefsRevision }

    /// Attaches the manager, starts the relay (the runtime ticks on `work` once a second) and the five second lane.
    @discardableResult
    public func start() -> LocalStart {
        manager.attach(self, model: model)
        let result = manager.startLocal()
        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in self?.fiveSeconds() }
        t.resume()
        lane = t
        return result
    }

    public func stop() {
        lane?.cancel(); lane = nil
        manager.stopLocal()
        sensors.stop()
        work.sync { hostLock?.release(); hostLock = nil; AgentPresence.remove(path: supportDir + "/agent-alive.json") }
        ownerLock.release()
    }

    /// What the page shows now (main queue).
    public func snapshot() -> RelayModelSnapshot { RelayModelSnapshot(model) }

    public func notices(after seq: Int?) -> (notices: [RemoteNotice], last: Int) { lock.lock(); defer { lock.unlock() }; consumer.fetched(); return ring.since(seq) }

    /// True while the app fetches notices (docs/design/relay-in-agent.md 4).
    public var hasNoticeConsumer: Bool { lock.lock(); defer { lock.unlock() }; return consumer.isPresent() }

    // MARK: RelayHosting

    public var prefs: Prefs { lock.lock(); defer { lock.unlock() }; return _prefs }

    public func activeWaitRequests() -> [WaitRequest] { WaitRequestStore().loadActive() }

    public func writeState() {
        var state = engine.waitState()
        manager.decorate(&state)
        try? state.write()
        try? engine.boardSummary(previous: BoardSummary.read()).write()
    }

    public func publish() { ipc?.tick() }

    public func schedulePoll(after delay: TimeInterval) {}   // the runtime decides who polls; there is no poll loop of the host's own

    public func update(_ change: (inout Prefs) -> Void) {
        var p = prefs
        change(&p)
        lock.lock(); _prefs = p; lastSavedPrefs = p; _prefsRevision += 1; lock.unlock()
        PrefsStore.save(p)
        work.async { [weak self] in self?.engine.prefs = p; self?.publish() }
        manager.localPrefsChanged(p)
    }

    public func deliver(_ notices: [Notice]) { lock.lock(); ring.append(notices); lock.unlock() }

    // MARK: the five second lane (the work queue)

    private func fiveSeconds() {
        reloadPrefs()
        applyRequestFiles()
        engine.waiters = manager.waiters(local: activeWaitRequests())
        if engine.waitersDue() { engine.pollWaiters(); writeState() }
        presence()
    }

    /// The app changed a preference (it saves to the same defaults domain): the engine and the relay follow.
    private func reloadPrefs() {
        let fresh = PrefsStore.load()
        lock.lock(); let changed = fresh != lastSavedPrefs; if changed { _prefs = fresh; lastSavedPrefs = fresh }; lock.unlock()
        guard changed else { return }
        engine.prefs = fresh
        manager.localPrefsChanged(fresh)
        publish()
    }

    /// `waitboard ack`, `watch` and `notify-session` hand over request files; the app used to apply them.
    private func applyRequestFiles() {
        let acked = AckCLI.pendingKeys()
        if !acked.isEmpty { engine.seenFailures.formUnion(acked); writeState() }
        let changes = RunCLI.pending()
        if !changes.isEmpty {
            changes.forEach(engine.runChanged)
            writeState()
            manager.poke()
        }
        let watch = WatchCLI.pending()
        if !watch.isEmpty {
            update { p in
                for w in watch {
                    let key = w.repo.lowercased()
                    p.extraRepos.removeAll { $0.lowercased() == key }
                    p.removedRepos.removeAll { $0.lowercased() == key }
                    if w.op == .add { p.extraRepos.append(w.repo) } else { p.removedRepos.append(w.repo) }
                }
            }
        }
        let notes = NotifySessionCLI.pending().map {
            Notice(id: "session-\($0.session)", kind: .summary, title: $0.title, body: $0.message, actionTitle: nil, actionURL: nil, rowKey: nil, passCount: 0, failCount: 0)
        }
        if !notes.isEmpty { deliver(notes) }
    }

    /// `agent.lock` and the presence file keep their 0.7.0 meaning ("this process polls for the Mac") for `waitboard daemon status` and older apps.
    private func presence() {
        let st = manager.runtime?.status
        if st?.state == .holder {
            if hostLock == nil { hostLock = AgentLock.tryAcquire() }
            if hostLock != nil { try? AgentPresence(pid: pid, updatedAt: Date()).write() }
        } else if hostLock != nil {
            hostLock?.release(); hostLock = nil
            AgentPresence.remove()
        }
    }
}
#endif
