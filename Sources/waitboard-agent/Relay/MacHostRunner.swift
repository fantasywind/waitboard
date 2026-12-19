// `waitboard-agent run --mac-host` without a paired agent identity: one process that is, in turn, the Mac's single-machine poller, an idle observer, or the owner of
// the Mac's relay (docs/design/relay-in-agent.md 3.1). It looks again every two seconds, so a hand over from the app (identity file written, owner lock released)
// is picked up without a restart. The control socket answers in every state.
#if os(macOS)
import Foundation
import WaitBoardAgentIPC
import WaitBoardCore
import WaitBoardHost
import WaitBoardRelay

public struct MacHostConfig {
    public var agentDir: String
    public var supportDir: String
    public var githubAPI: String
    public var noRelay: Bool
    /// Where the relay identity lives. Nil: the agent's own Keychain items (`AgentIdentityStore.standard`); tests pass a fake Keychain and never reach the real one.
    public var identity: AgentIdentityStore?
    public var log: (String) -> Void
    public init(agentDir: String = MacHost.agentDir, supportDir: String = MacHost.supportDir, githubAPI: String, noRelay: Bool = false, identity: AgentIdentityStore? = nil, log: @escaping (String) -> Void) {
        self.agentDir = agentDir; self.supportDir = supportDir; self.githubAPI = githubAPI; self.noRelay = noRelay; self.identity = identity; self.log = log
    }
}

public final class MacHostRunner: @unchecked Sendable {
    private let config: MacHostConfig
    private let queue = DispatchQueue(label: "waitboard.agent")
    private let stateLock = NSLock()
    private var _state: AgentRelayState = .standalone
    private var _waitingReason: String?
    /// Why the agent is `waiting` (a localization key of `RelayErrorMessage`): the Keychain is locked, the identity cannot be used. Nil when it only waits for the owner lock.
    private var waitingReason: String? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _waitingReason }
        set { stateLock.lock(); _waitingReason = newValue; stateLock.unlock() }
    }
    private var _relay: RelayHost?
    /// Read by the control socket's threads and written by the queue.
    private var relay: RelayHost? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _relay }
        set { stateLock.lock(); _relay = newValue; stateLock.unlock() }
    }
    private var standalone: (loop: MacHostLoop, engine: Engine)?
    private var ipc: AgentIPCService?
    private var control: RelayControlServer?
    private var _stopRequested = false
    /// Set from the signal handler on the main queue and read by the loop on `queue`: the queue is busy with the loop itself, so a block queued on it would never run.
    private var stopRequested: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _stopRequested }
        set { stateLock.lock(); _stopRequested = newValue; stateLock.unlock() }
    }
    /// After a stop request the agent leaves within this long whatever it is still doing (a poll that waits on `gh` or the network); the lock files are flocks and go with the process.
    public var stopGrace: TimeInterval = 1.5
    private var relayRetryAt = Date.distantPast
    private var destroyRetryAt = Date.distantPast
    private var fileMoveRetryAt = Date.distantPast
    private var fileMoveRetryDelay: TimeInterval?
    /// While the relay runs on the identity file because the Keychain could not take it, how often the agent looks again (it then restarts the relay on the Keychain). After a
    /// restart that ends on the file again the delay doubles, up to `maxFileMoveRetry`, so a copy that never verifies does not restart the relay every half minute.
    public var fileMoveRetryEvery: TimeInterval = 30
    public var maxFileMoveRetry: TimeInterval = 3600
    /// How long the agent waits before it opens the identity again after a failure that waiting does not clear (a Keychain that refuses).
    public var permanentRetry: TimeInterval = 600
    var relayRetryAtForTests: Date { relayRetryAt }
    private var lastEvaluation = Date.distantPast
    private var lastLoggedState: AgentRelayState?
    /// How often the agent asks itself who should run the relay.
    public var evaluateEvery: TimeInterval = 2

    private let identityStore: AgentIdentityStore

    public init(_ config: MacHostConfig) {
        self.config = config
        identityStore = config.identity ?? AgentIdentityStore.standard(supportDir: config.supportDir, log: config.log)
    }

    /// Stops the relay and the poller (the queue), as the loop does when it is told to quit.
    func stopForTests() { stopRelay(); stopStandalone() }

    var isPollingStandalone: Bool { standalone != nil }
    var runsRelay: Bool { relay != nil }
    var relayHostForTests: RelayHost? { relay }

    public var state: AgentRelayState { stateLock.lock(); defer { stateLock.unlock() }; return _state }
    private func setState(_ s: AgentRelayState) {
        stateLock.lock(); _state = s; stateLock.unlock()
        if lastLoggedState != s { lastLoggedState = s; config.log("relay: \(s.rawValue)") }
    }

    // MARK: lifecycle

    public func run() -> Never {
        Defaults.useAppDomain = true
        try? FileManager.default.createDirectory(atPath: config.agentDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        startIPC()
        startControl()
        signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main), intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        term.setEventHandler { [self] in requestStop() }
        intr.setEventHandler { [self] in requestStop() }
        term.resume(); intr.resume()
        queue.async { [self] in loop() }
        RunLoop.main.run()
        exit(0)
    }

    /// SIGTERM and SIGINT, in every state: the loop notices within a tenth of a second, and if it is still stuck in a poll after `stopGrace` the process exits anyway.
    func requestStop() {
        stopRequested = true
        DispatchQueue.global().asyncAfter(deadline: .now() + stopGrace) { [config] in
            config.log("stopping: did not finish in time, exiting")
            exit(0)
        }
    }

    var stopRequestedForTests: Bool { stopRequested }

    private func loop() {
        while !stopRequested {
            let now = Date()
            if now.timeIntervalSince(lastEvaluation) >= evaluateEvery { lastEvaluation = now; evaluate() }
            if let s = standalone, s.loop.step() {
                config.log("poll: requests this hour=\(s.engine.usedThisHour) interval=\(Int(s.engine.nextInterval())) s")
                ipc?.tick()
            }
            // one second between rounds, in slices so that a stop request is not waited out
            for _ in 0..<10 where !stopRequested { Thread.sleep(forTimeInterval: 0.1) }
        }
        config.log("stopping")
        stopRelay(); stopStandalone()
        ipc?.stop(); control?.stop()
        exit(0)
    }

    // MARK: who runs what (the queue)

    func evaluate() {
        let supportDir = config.supportDir
        // a leave that could not remove everything is finished before anything else looks at the identity
        if identityStore.destroyPending, Date() >= destroyRetryAt {
            destroyRetryAt = Date().addingTimeInterval(30)
            if relay == nil { identityStore.retryPendingDestroy() }
        }
        let intent = AgentRelayIntent.decide(identity: identityStore.presence(), relayJSONSaysRelay: AgentRelayIntent.relayJSONSaysRelay(supportDir: supportDir),
                                             enrolledElsewhere: AgentRelayIntent.enrolledElsewhere(supportDir: supportDir), noRelay: config.noRelay)
        switch intent {
        case .runRelay:
            if relay != nil {
                guard fileMoveIsDue() else { return }
                config.log("relay: the Keychain answers again; restarting the relay on it (the identity file moves into the Keychain)")
                stopRelay()
                relayRetryAt = .distantPast
            }
            stopStandalone()
            guard Date() >= relayRetryAt else { return }
            guard let lock = AgentLock.tryAcquireRelayOwner(supportDir: supportDir) else { waitingReason = nil; setState(.waiting); return }
            startRelay(lock)
        case .idleUnmigrated:
            stopRelay(); stopStandalone()
            setState(.unmigrated)
        case .standalone:
            stopRelay()
            setState(.standalone)
            startStandalone()
        }
    }

    /// The relay runs on the identity file while the Keychain could not take the identity: true when it is time, and the Keychain can be listed, to try the move again.
    private func fileMoveIsDue() -> Bool {
        guard identityStore.isOnFileFallback else { fileMoveRetryDelay = nil; return false }
        guard Date() >= fileMoveRetryAt else { return false }
        guard identityStore.keychainAnswers() else { fileMoveRetryAt = Date().addingTimeInterval(fileMoveRetryEvery); return false }
        let delay = fileMoveRetryDelay ?? fileMoveRetryEvery
        fileMoveRetryAt = Date().addingTimeInterval(delay)
        fileMoveRetryDelay = min(maxFileMoveRetry, delay * 2)
        return true
    }

    private func startRelay(_ lock: AgentLock) {
        let host = RelayHost(ownerLock: lock, supportDir: config.supportDir, githubAPI: config.githubAPI, ipc: ipc, identity: identityStore, log: config.log)
        let result = DispatchQueue.main.sync { host.start() }
        switch result {
        case .started:
            relay = host
            waitingReason = nil
            if identityStore.isOnFileFallback { fileMoveRetryAt = Date().addingTimeInterval(fileMoveRetryDelay ?? fileMoveRetryEvery) }
            setState(.owner)
            config.log("relay: this agent runs the relay of this Mac (data \(config.supportDir))")
        case .notEnrolled, .lockedElsewhere, .failed:
            waitingReason = host.manager.lastStartFailureKey
            let delay: TimeInterval = identityStore.lastFailureWasPermanent ? permanentRetry : 30
            config.log("relay: the identity could not be used (\(result)); trying again in \(Int(delay)) s")
            DispatchQueue.main.sync { host.stop() }
            relayRetryAt = Date().addingTimeInterval(delay)
            setState(.waiting)
        }
    }

    private func stopRelay() {
        guard let host = relay else { return }
        relay = nil
        DispatchQueue.main.sync { host.stop() }
    }

    private func startStandalone() {
        guard standalone == nil else { return }
        let history = History(path: config.agentDir + "/history.sqlite")
        let client = GitHubClient(tokens: GhCLIToken(), usage: UsageMeter(history: history), baseURL: config.githubAPI)
        let engine = Engine(client: client, history: history, prefs: PrefsStore.load(), source: LocalWatchSource())
        standalone = (MacHostLoop(engine: engine), engine)
        config.log("mac-host agent polling for this Mac against \(config.githubAPI) (no relay)")
    }

    private func stopStandalone() {
        guard let s = standalone else { return }
        s.loop.stop()
        standalone = nil
    }

    // MARK: IPC and control

    private func startIPC() {
        let statusPath = MacHostStatus.path(agentDir: config.agentDir)
        let facts: @Sendable () -> AgentFacts = { [weak self] in
            let m = FileManager.default.contents(atPath: statusPath).flatMap { try? WaitJSON.decoder.decode(MacHostStatus.self, from: $0) }
            return AgentFacts(pollCount: m?.pollCount, githubRequestsThisHour: m?.githubRequestsThisHour, relayPaired: self?.state == .owner)
        }
        do {
            let service = try AgentIPCService(socketPath: AgentIPCPaths.socketPath(agentDir: config.agentDir), supportDir: config.supportDir, facts: facts)
            try service.start()
            config.log("ipc: listening on \(service.socketPath)")
            ipc = service
        } catch { config.log("ipc: not started (\(LogSafe.clean("\(error)")))") }
    }

    /// What the control socket answers; a test calls it directly.
    lazy var controlService = RelayControlService(RelayControlService.Hooks(
            state: { [weak self] in self?.state ?? .standalone },
            model: { [weak self] in DispatchQueue.main.sync { self?.relay?.snapshot() } },
            perform: { [weak self] name, args in DispatchQueue.main.sync { self?.relay.map { RelayModelActions.invoke(name, args: args, on: $0.model) } ?? false } },
            setViewing: { [weak self] on in self?.relay?.sensors.viewing = on },
            adopt: { [weak self] in self.map { me in me.queue.async { me.lastEvaluation = Date(); me.relayRetryAt = .distantPast; me.evaluate() } } },
            notices: { [weak self] after in self?.relay?.notices(after: after) ?? ([], 0) },
            prefsRevision: { [weak self] in self?.relay?.prefsRevision ?? 0 },
            reason: { [weak self] in self?.waitingReason }))

    private func startControl() {
        let server = RelayControlServer(path: RelayPaths.controlSocket(agentDir: config.agentDir), handler: controlService.handle)
        do { try server.start(); control = server; config.log("control: listening on \(server.path)") }
        catch { config.log("control: not started (\(error))") }
    }
}
#endif
