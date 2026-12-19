// The app's side of "who runs the relay" (docs/design/relay-in-agent.md 3.2): remote mode when the agent owns the relay, local mode (the 0.7.0 behaviour)
// otherwise, a hand over to the agent when one shows up, and a fall back to the app when that fails or the agent dies.
// Never two owners: a process runs a RelayRuntime only while it holds `relay-owner.lock`, and the app lets go of it before it asks the agent to take over.
#if canImport(Darwin)
import Foundation
import WaitBoardCore

public enum LocalStart: Equatable {
    case started
    /// No identity in the store the app would use (nothing to run).
    case notEnrolled
    /// Another process holds `relay-owner.lock`.
    case lockedElsewhere
    case failed(String)
}

/// The relay the app can run itself (`RelayManager`).
public protocol LocalRelay: AnyObject {
    var isRunning: Bool { get }
    /// Takes the owner lock, then opens the identity (the file store when it exists, the Keychain otherwise) and starts the runtime.
    func startLocal() -> LocalStart
    /// Blocks until the runtime has released the lease, then releases the owner lock. The identity stays where it is.
    func stopLocal()
    /// Puts the page's actions back on the local manager (after a remote mode).
    func installModelActions()
}

/// Why the app runs no relay while the identity is in the background service's Keychain items.
public enum AgentUnavailability: Equatable {
    /// The service does not answer (not running): the page says so and offers a restart.
    case notRunning
    /// The service answers but has not taken the relay over (its Keychain is locked, say). `reason` is its own sentence, a localization key; nil when it gave none.
    /// A restart would not help, so none is offered.
    case waiting(reason: String?)

    public static let defaultWaitingReason = "The background service is running but has not taken over the relay yet. WaitBoard keeps checking."
}

public final class RelayCoordinator {
    /// `agentDown`: the identity lives in the agent's Keychain items and the agent does not own the relay (not running, or not there yet). The app runs nothing and
    /// offers no set up; it keeps probing and goes remote when the agent owns the relay again.
    public enum Mode: Equatable { case undecided, local, remote, agentDown }

    public private(set) var mode: Mode = .undecided
    private let local: LocalRelay
    private let remote: RemoteRelayControl
    private let probe: () -> RelayControlReply?
    private let adopt: () -> RelayControlReply?
    private let keychain: () -> KeyStore
    private let agentHoldsIdentity: () -> Bool
    private let identityPath: String
    private let clock: () -> Date
    private let pause: (TimeInterval) -> Void
    private let queue = DispatchQueue(label: "waitboard.relay-coordinator")
    private var timer: DispatchSourceTimer?
    private var misses = 0
    private var retryAt = Date.distantPast
    private var viewing = false
    public var log: (String) -> Void = { _ in }
    private let stateLock = NSLock()
    private var _agentState: AgentRelayState?
    /// What the agent last said about itself (nil: no answer). Read from any thread.
    public var agentState: AgentRelayState? { stateLock.lock(); defer { stateLock.unlock() }; return _agentState }
    /// Called (on the coordinator's queue) when the agent's state changes, so the app can start or stop polling for itself.
    public var onAgentState: ((AgentRelayState?) -> Void)?
    /// Called (on the coordinator's queue) when what the page should say about the service changes: why there is no relay while the service holds the identity, or nil when
    /// there is no such reason (any more).
    public var onAgentUnavailable: ((AgentUnavailability?) -> Void)?
    private var reportedUnavailability: AgentUnavailability?
    private func report(_ u: AgentUnavailability?) {
        guard u != reportedUnavailability else { return }
        reportedUnavailability = u
        onAgentUnavailable?(u)
    }
    /// Consecutive failed probes before a remote relay counts as lost (2 s apart: about 6 s).
    public var missLimit = 3
    /// How long the app waits for the agent to say it owns the relay after `adopt`.
    public var adoptAttempts = 30
    /// After a failed hand over the app runs the relay itself and tries again no sooner than this; every further failure doubles it, up to `maxRetryDelay`.
    public var retryDelay: TimeInterval = 60
    public var maxRetryDelay: TimeInterval = 3600
    /// A remote relay that has run this long counts as healthy again: the next failure starts from `retryDelay`.
    public var healthyAfter: TimeInterval = 600
    private var failures = 0
    private var remoteSince = Date.distantFuture

    public init(local: LocalRelay, remote: RemoteRelayControl, probe: @escaping () -> RelayControlReply?, adopt: @escaping () -> RelayControlReply?,
                keychain: @escaping () -> KeyStore, agentHoldsIdentity: @escaping () -> Bool = { false }, identityPath: String = RelayPaths.identity(), clock: @escaping () -> Date = Date.init,
                pause: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.local = local; self.remote = remote; self.probe = probe; self.adopt = adopt; self.keychain = keychain; self.agentHoldsIdentity = agentHoldsIdentity
        self.identityPath = identityPath; self.clock = clock; self.pause = pause
    }

    public convenience init(local: LocalRelay, remote: RemoteRelayControl, control: RelayControlClient = RelayControlClient(), keychain: @escaping () -> KeyStore,
                            agentHoldsIdentity: @escaping () -> Bool = { false }) {
        self.init(local: local, remote: remote, probe: { control.hello() }, adopt: { try? control.send(RelayControlRequest(op: "adopt")) }, keychain: keychain,
                  agentHoldsIdentity: agentHoldsIdentity)
    }

    /// Looks once at once (not on the caller's thread: starting the relay hops to the main queue) and then every `interval`.
    public func start(every interval: TimeInterval = 2) {
        queue.async { self.step() }
        queue.async {
            self.timer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + interval, repeating: interval)
            t.setEventHandler { [weak self] in self?.step() }
            t.resume()
            self.timer = t
        }
    }

    public func stop() {
        queue.async { self.timer?.cancel(); self.timer = nil }
        remote.stop()
    }

    /// The panel is open: a remote relay reports it as a viewer of this Mac.
    public func setViewing(_ on: Bool) { queue.async { self.viewing = on; if self.mode == .remote { self.remote.setViewing(on) } } }

    /// One look at the world (blocks until done; tests call it directly).
    public func tick() { queue.sync { step() } }

    // MARK: decisions (the queue)

    private func step() {
        let agent = probe()
        record(agent?.state)
        // The identity is in the agent's Keychain items and the app cannot read it: whatever the agent is doing, the app never runs a relay of its own for it.
        if agent?.state != .owner, agentHoldsIdentity() { stepAgentDown(agent); return }
        if mode == .agentDown { mode = .undecided }
        report(nil)
        switch mode {
        case .undecided:
            if agent?.state == .owner { enterRemote() } else { enterLocal(); stepLocal(agent) }
        case .remote:
            if agent?.state == .owner {
                misses = 0
                if clock().timeIntervalSince(remoteSince) >= healthyAfter { failures = 0 }
                return
            }
            misses += 1
            guard misses >= missLimit else { return }
            log("relay: the agent no longer owns the relay (\(agent?.state?.rawValue ?? "no answer")); the app takes it back")
            backOff()      // a restarting agent is not asked to take the relay straight back
            enterLocal()
        case .local:
            stepLocal(agent)
        case .agentDown:
            break
        }
    }

    private func stepAgentDown(_ agent: RelayControlReply?) {      // `agent` is nil when nothing answers; either way the page offers no set up
        switch mode {
        case .agentDown:
            report(Self.unavailability(agent))
        case .remote:
            // a few missed answers are a hiccup, not a dead agent
            misses += 1
            guard misses >= missLimit else { return }
            log("relay: the agent no longer owns the relay and holds the identity; the app waits for it")
            enterAgentDown(agent)
        case .local, .undecided:
            enterAgentDown(agent)
        }
    }

    private func enterAgentDown(_ agent: RelayControlReply?) {
        if local.isRunning { local.stopLocal() }
        remote.stop()
        mode = .agentDown; misses = 0
        report(Self.unavailability(agent))
    }

    /// An agent that answers is not "not running": it is up and has a reason of its own (or none) for not owning the relay.
    private static func unavailability(_ agent: RelayControlReply?) -> AgentUnavailability {
        guard let agent else { return .notRunning }
        return .waiting(reason: agent.reason)
    }

    private func record(_ state: AgentRelayState?) {
        stateLock.lock(); let changed = _agentState != state; _agentState = state; stateLock.unlock()
        if changed { onAgentState?(state) }
    }

    private func stepLocal(_ agent: RelayControlReply?) {
        if agent?.state == .owner {
            // the agent took the lock the moment the app let go of it, or the app never had it
            if local.isRunning { local.stopLocal() }
            enterRemote(); return
        }
        if !local.isRunning { _ = startLocal() }
        // Only an agent that is waiting for the identity (`unmigrated`: the app enrolled in the Keychain) or for the lock (`waiting`: the identity is in the file) can take
        // the relay. A `standalone` agent (`--no-relay`, or nothing enrolled) never will: handing over to it would only move the identity and fail every minute.
        guard let agent, agent.state == .unmigrated || agent.state == .waiting, hasEnrollment(), clock() >= retryAt else { return }
        handOver()
    }

    /// The next hand over is not tried before `retryDelay`, then twice that, and so on.
    private func backOff() {
        let delay = min(maxRetryDelay, retryDelay * pow(2, Double(min(failures, 16))))
        failures += 1
        retryAt = clock().addingTimeInterval(delay)
    }

    private func startLocal() -> LocalStart {
        let r = local.startLocal()
        if case .failed(let why) = r { log("relay: could not start locally: \(why)") }
        return r
    }

    private func enterLocal() {
        remote.stop()
        mode = .local; misses = 0
        local.installModelActions()
        _ = startLocal()
    }

    private func enterRemote(noticesAfter: Int? = nil) {
        mode = .remote; misses = 0; remoteSince = clock()
        remote.start(noticesAfter: noticesAfter)
        remote.setViewing(viewing)
    }

    private func hasEnrollment() -> Bool {
        if RelayKeyStoreChoice.fileHoldsEnrollment(identityPath: identityPath) { return true }
        return ((try? keychain().names()) ?? []).contains("config")
    }

    /// After a hand over that did not work: the app runs the relay itself again, unless the agent took the identity into its own Keychain items on the way (the move
    /// from the hand over file happens in the agent, before it can answer as owner). Then the app cannot open it, so it waits for the agent like any other time the
    /// agent holds the identity, instead of starting a runtime on nothing.
    private func fallBackToLocal() {
        if agentHoldsIdentity() {
            log("relay: the agent holds the identity in its own Keychain items now; the app waits for it")
            enterAgentDown(probe())
            return
        }
        _ = startLocal()
    }

    /// App stops, identity moves, agent starts; any failure ends with the app running the relay again (or waiting, when the agent has taken the identity).
    private func handOver() {
        log("relay: handing the relay over to the agent")
        if local.isRunning { local.stopLocal() }
        do { try RelayMigration.run(from: keychain(), identityPath: identityPath) }
        catch {
            log("relay: could not move the identity (\(error)); the app keeps the relay")
            backOff(); fallBackToLocal(); return
        }
        guard RelayKeyStoreChoice.fileHoldsEnrollment(identityPath: identityPath) else { fallBackToLocal(); return }
        _ = adopt()
        for _ in 0..<adoptAttempts {
            // the agent's ring starts empty when it becomes the owner: read it from its first entry, not from "now"
            if probe()?.state == .owner { enterRemote(noticesAfter: 0); return }
            pause(0.5)
        }
        log("relay: the agent did not take the relay; the app runs it again")
        backOff()
        fallBackToLocal()
    }
}
#endif
