// The Mac side of relay mode (relay DESIGN 12.1): enrollment, the runtime loop, the WebSocket, `state.json` and `relay.json`.
// Everything that touches the engine runs on the host's `work` queue. No AppKit or SwiftUI here: the app injects the host, the sensors, the key store and the observable model.
import Foundation
import WaitBoardCore

/// One row of the device list.
public struct RelayDeviceRow: Identifiable, Equatable, Codable {
    public var id: String
    public var name: String
    public var kind: String
    public var state: String
    public var isSelf: Bool
    public var canRevoke: Bool
    /// Names of the devices that lose access as well when this one is revoked (they are trusted only through it).
    public var dependents: [String] = []

    public init(id: String, name: String, kind: String, state: String, isSelf: Bool, canRevoke: Bool, dependents: [String] = []) {
        self.id = id; self.name = name; self.kind = kind; self.state = state; self.isSelf = isSelf; self.canRevoke = canRevoke; self.dependents = dependents
    }
}

public struct PendingClaim: Equatable, Codable {
    public var name: String
    public var kind: String
    public var fingerprint: String
    public init(name: String, kind: String, fingerprint: String) { self.name = name; self.kind = kind; self.fingerprint = fingerprint }
}

/// The claim the page shows and the one the manager would approve, always changed together on the main queue. Approving names the fingerprint on screen, so a second
/// claim that arrives while the first is being read can never be approved by mistake.
struct ClaimSlot<Pending> {
    private(set) var pending: Pending?
    private(set) var shown: PendingClaim?

    /// Takes the claim unless one is already there (a late answer for an older poll or a replaced host finds the slot taken or the host changed, and is dropped).
    mutating func offer(_ p: Pending, shown claim: PendingClaim) -> Bool {
        guard pending == nil, shown == nil else { return false }
        pending = p; shown = claim
        return true
    }

    /// The claim to approve, only when its fingerprint is the one the user was shown; it is handed out once.
    mutating func take(matching fingerprint: String) -> Pending? {
        guard let p = pending, shown?.fingerprint == fingerprint else { return nil }
        pending = nil
        return p
    }

    mutating func clear() { pending = nil; shown = nil }
}

/// A `ClaimSlot` that any queue may touch: `stopLocal()` runs on whichever thread stops the runtime, while the page and the poll work on the main queue.
final class LockedClaim<Pending> {
    private var slot = ClaimSlot<Pending>()
    private let lock = NSLock()
    func with<T>(_ body: (inout ClaimSlot<Pending>) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(&slot) }
    var shown: PendingClaim? { with { $0.shown } }
    func offer(_ p: Pending, shown claim: PendingClaim) -> Bool { with { $0.offer(p, shown: claim) } }
    func take(matching fingerprint: String) -> Pending? { with { $0.take(matching: fingerprint) } }
    func clear() { with { $0.clear() } }
}

/// What the Devices page shows of the relay's cloud agent (DESIGN 8.3).
public struct CloudAgentRow: Equatable {
    /// The relay runs a cloud agent at all (`features.cloudAgent` of `/v1/info`).
    public var offered: Bool
    public var enabled: Bool
    public var state: CloudAgentState
    public init(offered: Bool, enabled: Bool, state: CloudAgentState) { self.offered = offered; self.enabled = enabled; self.state = state }
    public var failed: Bool { state == .failed }
    public var stateText: String {
        switch state {
        case .off: return L("Idle, starts when no device is polling")
        case .starting: return L("Starting")
        case .running: return L("Running")
        case .linger: return L("Finishing up")
        case .stopping: return L("Stopping")
        case .failed: return L("Cloud agent failed to start")
        case .unknown: return L("Unknown")
        }
    }
}

/// What the Devices page shows and calls. Plain properties: `onWillChange` fires before each change, the app's subclass turns it into `objectWillChange`.
open class RelayModel {
    public var onWillChange: (() -> Void)?
    public init() {}

    public var configured = false { willSet { onWillChange?() } }
    public var syncing = true { willSet { onWillChange?() } }
    public var statusLine = "" { willSet { onWillChange?() } }
    public var devices: [RelayDeviceRow] = [] { willSet { onWillChange?() } }
    /// Devices the relay reports as revoked without anything that proves it (DESIGN 2.7): untrusted for now, the owner decides.
    public var unconfirmed: [RelayDeviceRow] = [] { willSet { onWillChange?() } }
    public var vaultLine = "" { willSet { onWillChange?() } }
    /// This Mac missed a vault key update (L-4): the relay is ahead and has no wrap for it.
    public var missedRotation = false { willSet { onWillChange?() } }
    public var pollHere = true { willSet { onWillChange?() } }
    public var notifyOn: NotifyOn = .activeDevice { willSet { onWillChange?() } }
    public var error: String? { willSet { onWillChange?() } }
    public var busy = false { willSet { onWillChange?() } }
    public var pairingLink: String? { willSet { onWillChange?() } }
    public var pairingFingerprint = "" { willSet { onWillChange?() } }
    public var pairingExpires: Date? { willSet { onWillChange?() } }
    public var pendingClaim: PendingClaim? { willSet { onWillChange?() } }
    public var isOwner = true { willSet { onWillChange?() } }
    /// Nil until the relay has answered.
    public var cloud: CloudAgentRow? { willSet { onWillChange?() } }
    /// The relay runs in the background service and this page only shows and steers it (docs/design/relay-in-agent.md 6).
    public var managedByAgent = false { willSet { onWillChange?() } }
    /// The identity of this Mac is in the background service's Keychain items and the service is not running: the page shows no set up and offers a restart.
    public var agentUnavailable = false { willSet { onWillChange?() } }
    /// Set while `agentUnavailable` and the service *does* answer: it is running but has not taken the relay over, and this is what it (or we) say about it (a localization key).
    /// Nil while it does not answer at all: only then the page says "not running" and offers the restart.
    public var agentWaitingReason: String? { willSet { onWillChange?() } }

    /// The page for what `RelayCoordinator` reports about the background service.
    public func apply(_ unavailable: AgentUnavailability?) {
        let down = unavailable != nil
        var reason: String?
        if case .waiting(let r)? = unavailable { reason = r ?? AgentUnavailability.defaultWaitingReason }
        if agentUnavailable != down { agentUnavailable = down }
        if agentWaitingReason != reason { agentWaitingReason = reason }
    }
    public var restartAgent: () -> Void = {}

    public var setUp: (String, String, String) -> Void = { _, _, _ in }
    public var join: (String, String) -> Void = { _, _ in }
    public var setSyncing: (Bool) -> Void = { _ in }
    public var setPollHere: (Bool) -> Void = { _ in }
    public var setNotifyOn: (NotifyOn) -> Void = { _ in }
    public var revoke: (String) -> Void = { _ in }
    public var confirmRevocation: (String) -> Void = { _ in }
    public var leave: () -> Void = {}
    public var startPairing: () -> Void = {}
    public var cancelPairing: () -> Void = {}
    /// Approves the claim whose fingerprint is given (the one the page shows); another claim, or none, is ignored.
    public var approvePairing: (String) -> Void = { _ in }
    public var rejectPairing: () -> Void = {}
    /// The GitHub token the user typed, after they accepted the trust statement. Never stored.
    public var enableCloudAgent: (String) -> Void = { _ in }
    public var disableCloudAgent: () -> Void = {}
}

/// What the relay manager needs from the app that owns it (the app's controller).
public protocol RelayHosting: AnyObject {
    var engine: Engine { get }
    /// The serial queue everything that touches the engine runs on.
    var work: DispatchQueue { get }
    var prefs: Prefs { get }
    /// The wait requests that are still active on this Mac.
    func activeWaitRequests() -> [WaitRequest]
    func writeState()
    func publish()
    func schedulePoll(after delay: TimeInterval)
    func update(_ change: (inout Prefs) -> Void)
    /// Show notices on this Mac (main queue).
    func deliver(_ notices: [Notice])
}

/// What this Mac reports to the election (relay DESIGN 4.5); the app implements it with AppKit, IOKit and Network.
public protocol RelaySensing: AnyObject {
    /// The panel is open (the Mac has a viewer).
    var viewing: Bool { get set }
    var githubState: GitHubState { get set }
    var userAllowsPolling: Bool { get set }
    var onChange: () -> Void { get set }
    func start()
    func conditions() -> DeviceConditions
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

#if canImport(Darwin)
// Apple platforms only: the push channel needs URLSessionWebSocketTask.
public final class RelayManager: NSObject, RelayRuntimeDelegate, LocalRelay {
    public var model = RelayModel()
    weak var controller: RelayHosting?
    public let sensors: RelaySensing
    private let makeKeyStore: () throws -> KeyStore
    private let hostName: () -> String?
    public private(set) var runtime: RelayRuntime?
    private var session: RelaySession?
    private var store: KeyStore?
    private var config: RelayConfig?
    private var timer: DispatchSourceTimer?
    private var socket: RelaySocket?
    private var host: PairingHost?
    private var forwarded = Set<String>()
    private var lastPolledAt: Date?
    private var viewApplied = false
    private let defaults = Defaults.store
    /// The process holds `relay-owner.lock` while it runs the relay of this Mac (docs/design/relay-in-agent.md 2). The agent takes the lock itself before it builds a manager.
    public var acquiresOwnerLock = true
    public var supportDir = MacHost.supportDir
    /// True for a key store that must hold a complete enrollment once `config` is there (the agent's Keychain items): see `Enrollment.restore(store:requireComplete:)`.
    public var requiresCompleteEnrollment: (KeyStore) -> Bool = { _ in false }
    /// Written to `relay.json` so `waitboard relay status` and the app can tell who runs the relay.
    public var ownerKind: RelayOwnerInfo.Owner = .app
    /// Whether something on this Mac can show a notice right now. The app always can; the agent only while the app is attached. When it cannot, the manifest says so and
    /// the holder's planner sends the notice to another device instead of dropping it here.
    public var canDisplayNotices: () -> Bool = { true }
    private let ownerLockGuard = NSLock()
    private var _ownerLock: AgentLock?
    private var ownerLock: AgentLock? {
        get { ownerLockGuard.lock(); defer { ownerLockGuard.unlock() }; return _ownerLock }
        set { ownerLockGuard.lock(); _ownerLock = newValue; ownerLockGuard.unlock() }
    }

    public init(sensors: RelaySensing, makeKeyStore: @escaping () throws -> KeyStore, hostName: @escaping () -> String?) {
        self.sensors = sensors; self.makeKeyStore = makeKeyStore; self.hostName = hostName
    }

    /// True while the runtime owns polling (the controller's own poll loop stays out of the way).
    public var active: Bool { runtime != nil && model.syncing }
    public var degraded: Bool { runtime?.status.degraded ?? false }

    private var work: DispatchQueue { controller?.work ?? .main }

    /// What the user sees for a failed relay call: our own sentence for the error's code, never text the relay sent (DESIGN 12.1).
    public static func text(_ error: Error) -> String { L(RelayErrorMessage.key(for: error)) }

    // MARK: setup

    /// Binds the host and the page. Nothing is opened: `startLocal()` takes the owner lock and starts the runtime.
    public func attach(_ c: RelayHosting, model: RelayModel) {
        controller = c
        self.model = model
        model.pollHere = defaults.object(forKey: "relay.pollHere") as? Bool ?? true
        model.syncing = defaults.object(forKey: "relay.syncing") as? Bool ?? true
        model.notifyOn = NotifyOn(rawValue: defaults.string(forKey: "relay.notifyOn") ?? "") ?? .activeDevice
        sensors.userAllowsPolling = model.pollHere
        sensors.onChange = { [weak self] in self?.work.async { self?.runtime?.conditionsChanged() } }
        sensors.start()
        installModelActions()
    }

    /// The page's actions on this manager (again after a remote mode has replaced them).
    public func installModelActions() {
        model.setUp = { [weak self] url, secret, name in self?.setUp(url: url, secret: secret, name: name) }
        model.join = { [weak self] link, name in self?.join(link: link, name: name) }
        model.setSyncing = { [weak self] on in self?.setSyncing(on) }
        model.setPollHere = { [weak self] on in
            guard let self else { return }
            self.defaults.set(on, forKey: "relay.pollHere"); self.sensors.userAllowsPolling = on
            self.work.async { self.runtime?.conditionsChanged() }
        }
        model.setNotifyOn = { [weak self] v in self?.defaults.set(v.rawValue, forKey: "relay.notifyOn"); self?.work.async { self?.runtime?.setNotifyOn(v) } }
        model.revoke = { [weak self] id in self?.revoke(id) }
        model.confirmRevocation = { [weak self] id in self?.confirmRevocation(id) }
        model.leave = { [weak self] in self?.leave() }
        model.startPairing = { [weak self] in self?.startPairing() }
        model.cancelPairing = { [weak self] in self?.endPairing(reject: false) }
        model.approvePairing = { [weak self] fingerprint in self?.approvePending(fingerprint: fingerprint) }
        model.rejectPairing = { [weak self] in self?.endPairing(reject: true) }
        model.enableCloudAgent = { [weak self] token in self?.enableCloudAgent(token) }
        model.disableCloudAgent = { [weak self] in self?.disableCloudAgent() }
    }

    // MARK: running the relay of this Mac (LocalRelay)

    /// True while this process holds the owner lock (with or without an enrollment: a Mac that is not enrolled yet may be set up on the page).
    public var isRunning: Bool { ownerLock != nil || !acquiresOwnerLock }

    public func startLocal() -> LocalStart {
        // the page's model and the cloud refresh belong to the main queue
        if Thread.isMainThread { return startLocalOnMain() }
        return DispatchQueue.main.sync { startLocalOnMain() }
    }

    private func startLocalOnMain() -> LocalStart {
        if acquiresOwnerLock, ownerLock == nil {
            guard let lock = AgentLock.tryAcquireRelayOwner(supportDir: supportDir) else { return .lockedElsewhere }
            ownerLock = lock
        }
        try? RelayOwnerInfo(owner: ownerKind).write(supportDir: supportDir)
        if runtime != nil || session != nil { return .started }
        do {
            let store = try makeKeyStore()
            self.store = store
            restoreLeftoverBackup()
            guard let device = try Enrollment.restore(store: store, requireComplete: requiresCompleteEnrollment(store)) else {
                model.configured = false
                setStartFailureKey(nil)
                return .notEnrolled
            }
            try open(device)
            setStartFailureKey(nil)
            return .started
        } catch {
            setStartFailureKey(RelayErrorMessage.key(for: error))
            model.error = L("Could not open the relay enrollment: ") + Self.text(error)
            return .failed(LogSafe.clean("\(error)"))
        }
    }

    /// Stops the runtime (the lease is released before this returns), drops the session and lets go of the owner lock. The identity stays where it is.
    public func stopLocal() {
        socket?.stop(); socket = nil
        DispatchQueue.main.async { self.pairingTimer?.invalidate(); self.pairingTimer = nil }
        host = nil; claim.clear()
        let rt = runtime
        runtime = nil
        let stopRuntime = {
            self.timer?.cancel(); self.timer = nil
            rt?.shutdown(); rt?.stop()
        }
        if work === DispatchQueue.main && Thread.isMainThread { stopRuntime() } else { work.sync(execute: stopRuntime) }
        session = nil; config = nil; store = nil
        ownerLock?.release(); ownerLock = nil
        RelayOwnerInfo.remove(supportDir: supportDir)
    }

    private func open(_ device: EnrolledDevice) throws {
        guard let store else { return }
        let session = try device.session(store: store)
        self.session = session; config = device.config
        model.configured = true
        model.isOwner = device.config.role == .owner
        refreshCloud()
        if model.syncing { startRuntime(session: session, config: device.config) } else { model.statusLine = L("Not syncing") }
    }

    private func startRuntime(session: RelaySession, config: RelayConfig) {
        guard let c = controller else { return }
        let rt = RelayRuntime(session: session, engine: c.engine, kind: config.kind, conditions: { [weak self] in self?.sensors.conditions() ?? DeviceConditions() },
                              sessionManifest: { [weak c] in
                                  guard let c else { return nil }
                                  let load = c.engine.loadedSessions()
                                  return SessionManifest.of(load, contexts: c.engine.contexts(for: load.sessions), now: Date())
                              },
                              localPrefs: { [weak c, weak self] in
                                  var p = DevicePrefs(c?.engine.prefs ?? Prefs())
                                  if self?.canDisplayNotices() == false { p.canDisplay = false }
                                  return p
                              })
        rt.delegate = self
        rt.log = { FileHandle.standardError.write(Data(("[relay] " + TerminalText.clean($0) + "\n").utf8)) }
        rt.notifyOn = model.notifyOn
        backUpLocalPrefs(c.prefs)
        rt.onSharedPrefs = { [weak self] shared, fields in self?.receiveShared(shared, fields) }
        rt.localWaiters = { [weak c] in c?.activeWaitRequests() ?? [] }
        runtime = rt
        work.async {
            rt.start()
            self.startTimer()
        }
        socket = RelaySocket(client: RelayHTTPClient(baseURL: config.relayURL, identity: session.identity), onMessage: { [weak self] m in self?.work.async { self?.runtime?.serverMessage(m) } })
        socket?.start()
        refreshModel()
    }

    private func startTimer() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        guard let rt = runtime, let c = controller else { return }
        sensors.githubState = c.engine.githubFailure == .notLoggedIn ? .authFailed : .ok
        rt.tick()
        let polled = c.engine.polledAtDate
        if polled != lastPolledAt || viewApplied {
            lastPolledAt = polled; viewApplied = false
            c.writeState()
            c.publish()
        }
        writeRelayJSON()
        ticks += 1
        if ticks % 15 == 0 { refreshCloud() }
        DispatchQueue.main.async { self.refreshModel() }
    }

    private var ticks = 0
    private let startFailureGuard = NSLock()
    private var _lastStartFailureKey: String?
    /// The sentence (a localization key) for why the last `startLocal()` could not open the identity; nil after a start that worked or never ran.
    public var lastStartFailureKey: String? { startFailureGuard.lock(); defer { startFailureGuard.unlock() }; return _lastStartFailureKey }
    private func setStartFailureKey(_ k: String?) { startFailureGuard.lock(); _lastStartFailureKey = k; startFailureGuard.unlock() }

    // MARK: actions

    private func deviceMeta(_ name: String) -> DeviceMeta { DeviceMeta(name: name.isEmpty ? (hostName() ?? "Mac") : name, model: "Mac") }

    /// The page's set up and join can arrive before `startLocal()` has opened the key store (the coordinator starts it on its own queue): say so instead of doing nothing.
    private func notReady() { model.busy = false; model.error = L("The relay is not ready yet. Try again in a moment.") }

    /// True once `startLocal()` has opened the key store, so that `setUp` and `join` have something to write to. Main queue.
    public var isReadyToEnroll: Bool { store != nil }

    private func setUp(url: String, secret: String, name: String) {
        guard let store else { notReady(); return }
        model.busy = true; model.error = nil
        DispatchQueue.global().async {
            do {
                let device = try Enrollment.setUp(relayURL: url.trimmingCharacters(in: .whitespaces), setupSecret: secret, meta: self.deviceMeta(name), store: store)
                DispatchQueue.main.async { self.finishEnrollment(device) }
            } catch { DispatchQueue.main.async { self.model.busy = false; self.model.error = Self.text(error) } }
        }
    }

    private func join(link: String, name: String) {
        guard let store else { notReady(); return }
        model.busy = true; model.error = nil
        DispatchQueue.global().async {
            do {
                let l = try PairingLink.parse(link.trimmingCharacters(in: .whitespacesAndNewlines))
                let device = try Enrollment.join(link: l, kind: .mac, meta: self.deviceMeta(name), store: store)
                DispatchQueue.main.async { self.finishEnrollment(device) }
            } catch { DispatchQueue.main.async { self.model.busy = false; self.model.error = Self.text(error) } }
        }
    }

    private func finishEnrollment(_ device: EnrolledDevice) {
        model.busy = false
        defaults.set(true, forKey: "relay.syncing"); model.syncing = true
        do { try open(device) } catch { model.error = Self.text(error) }
    }

    private func setSyncing(_ on: Bool) {
        defaults.set(on, forKey: "relay.syncing")
        model.syncing = on
        if on, let s = session, let c = config { startRuntime(session: s, config: c) } else { stopRuntime(); model.statusLine = L("Not syncing") }
    }

    private func stopRuntime() {
        socket?.stop(); socket = nil
        let rt = runtime
        runtime = nil
        work.async {
            self.timer?.cancel(); self.timer = nil
            rt?.shutdown(); rt?.stop()
            self.controller?.schedulePoll(after: 0)
        }
        restoreLocalPrefs()
    }

    // MARK: shared preferences (relay DESIGN 8.5)

    /// The shared preferences this Mac had before it joined the relay, kept while it is in relay mode and put back when it leaves. A relay that holds none takes these values
    /// as its first; one that holds some replaces them here.
    private struct PrefsBackup: Codable { var prefs: Prefs; var notifyOn: NotifyOn }
    private static let backupKey = "relay.prefsBackup"

    private func backUpLocalPrefs(_ prefs: Prefs) {
        guard defaults.data(forKey: Self.backupKey) == nil else { return }       // still in relay mode from an earlier run: that copy is the original
        if let d = try? JSONEncoder().encode(PrefsBackup(prefs: prefs, notifyOn: model.notifyOn)) { defaults.set(d, forKey: Self.backupKey) }
    }

    private func restoreLocalPrefs() {
        guard let d = defaults.data(forKey: Self.backupKey), let backup = try? JSONDecoder().decode(PrefsBackup.self, from: d) else { return }
        defaults.removeObject(forKey: Self.backupKey)
        let original = SharedPrefs(backup.prefs, notifyOn: backup.notifyOn)
        DispatchQueue.main.async {
            self.controller?.update { original.apply(to: &$0) }
            self.model.notifyOn = backup.notifyOn
            self.defaults.set(backup.notifyOn.rawValue, forKey: "relay.notifyOn")
        }
    }

    /// A relay session that was cut short (a crash, a force quit) with syncing off: the preferences go back to what they were.
    private func restoreLeftoverBackup() {
        if !model.syncing || (try? Enrollment.restore(store: store!)) == nil { restoreLocalPrefs() }
    }

    /// Another device changed a shared preference and it is already in the engine (the `work` queue): store it and redraw.
    private func receiveShared(_ shared: SharedPrefs, _ fields: Set<SharedPrefs.Field>) {
        DispatchQueue.main.async {
            self.controller?.update { shared.apply(to: &$0, fields: fields) }
            if fields.contains(.notifyOn) {
                self.model.notifyOn = shared.notifyOn
                self.defaults.set(shared.notifyOn.rawValue, forKey: "relay.notifyOn")
            }
        }
    }

    /// The user changed a preference on this Mac (any thread).
    public func localPrefsChanged(_ p: Prefs) { work.async { self.runtime?.localPrefsChanged(p) } }

    public func shutdown() { if let rt = runtime { work.sync { rt.shutdown() } } }

    private func revoke(_ id: String) {
        guard let s = session, let c = config else { return }
        model.busy = true
        DispatchQueue.global().async {
            do { try s.revoke(deviceId: id, client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity)) }
            catch { DispatchQueue.main.async { self.model.error = Self.text(error) } }
            DispatchQueue.main.async { self.model.busy = false; self.refreshModel() }
        }
    }

    /// The owner confirms a revocation the relay reported without proof: the ordinary owner revocation from here on (chain, rotation).
    private func confirmRevocation(_ id: String) {
        guard let rt = runtime else { return }
        model.busy = true
        work.async {
            let result = Result { try rt.confirmRevocation(id) }
            DispatchQueue.main.async {
                if case .failure(let error) = result { self.model.error = Self.text(error) }
                self.model.busy = false; self.refreshModel()
            }
        }
    }

    /// Called on the main queue after this Mac left the relay and its key store was wiped: the host removes what the store does not know about (hand over files, markers,
    /// the Keychain items of the agent). Returns false when something of the identity could not be removed.
    public var afterLeave: (() -> Bool)?

    private func leave() {
        guard let s = session, let c = config, let store else { return }
        stopRuntime()
        DispatchQueue.global().async {
            // the relay's answer does not matter here (a declaration that did not get through is revoked by an owner by hand); a store that could not be wiped does
            var wipeFailure: Error?
            do { _ = try s.leaveRelay(client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity), store: store) } catch { wipeFailure = error }
            DispatchQueue.main.async {
                self.session = nil; self.config = nil
                self.model.configured = false; self.model.devices = []; self.model.statusLine = ""; self.model.cloud = nil
                try? FileManager.default.removeItem(atPath: RelayPaths.relayJSON(supportDir: self.supportDir))
                let cleaned = self.afterLeave?() ?? true
                // a leave that left keys behind is not shown as a success
                if wipeFailure != nil || !cleaned { self.model.error = L(RelayErrorMessage.localSentences["identity_leave_pending"] ?? RelayErrorMessage.genericKey) }
                self.controller?.schedulePoll(after: 0)
            }
        }
    }

    // MARK: cloud agent (relay DESIGN 8.3)

    private var cloudRefreshing = false

    /// Ask the relay whether it runs a cloud agent and in what state (any thread; one call at a time, a failed call keeps what the page shows).
    public func refreshCloud() {
        guard let s = session, let c = config, s.config.role == .owner else { return }
        DispatchQueue.main.async {
            guard !self.cloudRefreshing else { return }
            self.cloudRefreshing = true
            DispatchQueue.global().async {
                let client = RelayHTTPClient(baseURL: c.relayURL, identity: s.identity)
                let row: CloudAgentRow? = (try? client.info()).flatMap { info in
                    guard info.features?.cloudAgent == true else { return CloudAgentRow(offered: false, enabled: false, state: .off) }
                    return (try? client.cloudAgentStatus()).map { CloudAgentRow(offered: true, enabled: $0.enabled, state: $0.state) }
                }
                DispatchQueue.main.async { self.cloudRefreshing = false; if let row { self.model.cloud = row } }
            }
        }
    }

    /// The token only lives in this call: it goes into the request body (no redirect is followed) and is not kept anywhere.
    private func enableCloudAgent(_ token: String) {
        guard let s = session, let c = config else { return }
        model.busy = true; model.error = nil
        DispatchQueue.global().async {
            do { try s.enableCloudAgent(githubToken: token, acceptedTrustStatement: true, client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity, transport: NoRedirectTransport())) }
            catch { DispatchQueue.main.async { self.model.error = Self.text(error) } }
            DispatchQueue.main.async { self.model.busy = false; self.refreshCloud(); self.refreshModel() }
        }
    }

    private func disableCloudAgent() {
        guard let s = session, let c = config else { return }
        model.busy = true; model.error = nil
        DispatchQueue.global().async {
            do { try s.disableCloudAgent(client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity)) }
            catch { DispatchQueue.main.async { self.model.error = Self.text(error) } }
            DispatchQueue.main.async { self.model.busy = false; self.refreshCloud(); self.refreshModel() }
        }
    }

    // MARK: pairing (this Mac shows the QR)

    private var pairingTimer: Timer?

    private func startPairing() {
        guard let s = session, let c = config else { return }
        do {
            let h = try PairingHost(session: s, client: RelayHTTPClient(baseURL: c.relayURL, identity: s.identity))
            host = h
            model.pairingLink = h.link.url
            model.pairingFingerprint = s.identity.fingerprint
            model.pairingExpires = Date().addingTimeInterval(300)
            model.error = nil
            pairingTimer?.invalidate()
            pairingTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.pollPairing() }
        } catch { model.error = Self.text(error) }
    }

    private func pollPairing() {
        guard let h = host else { return }
        if let end = model.pairingExpires, Date() > end { endPairing(reject: false); return }
        guard claim.shown == nil else { return }
        DispatchQueue.global().async {
            guard let p = try? h.pending() else { return }
            DispatchQueue.main.async {
                // an answer for a host that was cancelled or replaced, or one that comes after another claim is already on screen, is not shown
                guard self.host === h else { return }
                let shown = PendingClaim(name: p.meta?.name ?? L("Unnamed device"), kind: p.kind.rawValue, fingerprint: p.fingerprint)
                if self.claim.offer(p, shown: shown) { self.model.pendingClaim = shown }
            }
        }
    }

    /// `pending` and what the page shows change together, under one lock.
    private let claim = LockedClaim<PairingHost.Pending>()

    private func approvePending(fingerprint: String) {
        if !Thread.isMainThread { DispatchQueue.main.sync { approvePending(fingerprint: fingerprint) }; return }
        guard let h = host, let p = claim.take(matching: fingerprint) else { return }
        DispatchQueue.global().async {
            do { try h.approve(p) } catch { DispatchQueue.main.async { self.model.error = Self.text(error) } }
            DispatchQueue.main.async { self.endPairing(reject: false) }
        }
    }

    private func endPairing(reject: Bool) {
        if reject { host?.reject() }
        pairingTimer?.invalidate(); pairingTimer = nil
        host = nil; claim.clear()
        model.pairingLink = nil; model.pendingClaim = nil; model.pairingExpires = nil
        work.async { self.runtime?.manifestChanged() }
    }

    // MARK: model

    private func dependents(of id: String, in devices: [(record: DeviceRecord, meta: DeviceMeta?)]) -> [String] {
        guard let s = session, model.isOwner, id != config?.deviceId else { return [] }
        let lost = s.devicesLosingTrust(ifRevoking: id, devices: devices.map(\.record)).subtracting([id])
        return devices.filter { lost.contains($0.record.deviceId) }.map { $0.meta?.name ?? String($0.record.deviceId.prefix(8)) + "…" }.sorted()
    }

    public func refreshModel() {
        guard let rt = runtime, let c = config else { return }
        let st = rt.status
        let name: (String?) -> String = { id in id.flatMap { id in rt.devices.first { $0.record.deviceId == id } }.flatMap { $0.meta?.name } ?? L("another device") }
        var line: String
        if st.degraded { line = L("Relay unreachable · polling locally for your requests only") }
        else if st.holder == c.deviceId { line = L("Polling GitHub: this Mac") }
        else if st.holder != nil { line = LF("Polling GitHub: %@", name(st.holder)) }
        else { line = L("Nobody is polling GitHub yet") }
        model.statusLine = line
        model.missedRotation = rt.missedRotation
        let v = rt.vaultStatus
        model.vaultLine = LF("Epoch %1$d, issued by %2$@, code %3$@", Int(v.epoch), v.issuerName ?? v.issuerId.map { String($0.prefix(8)) + "…" } ?? L("unknown"), v.code)
        model.unconfirmed = model.isOwner ? rt.unconfirmedRevocations.map { d in
            RelayDeviceRow(id: d.record.deviceId, name: d.meta?.name ?? d.record.deviceId.prefix(8) + "…", kind: d.record.kind.rawValue, state: L("Not confirmed"),
                           isSelf: false, canRevoke: true, dependents: dependents(of: d.record.deviceId, in: rt.devices))
        } : []
        let nameOf: (DeviceRecord, DeviceMeta?) -> String = { r, meta in meta?.name ?? (r.kind == .agentCF ? L("Cloud agent") : r.deviceId.prefix(8) + "…") }
        model.devices = rt.devices.filter { $0.record.revoked != true }.map { d in
            let isHolder = d.record.deviceId == st.holder
            let state = d.record.deviceId == c.deviceId ? (isHolder ? L("Polling") : L("Standby")) : (isHolder ? L("Polling") : (d.record.eligible == false ? L("Not eligible") : L("Standby")))
            return RelayDeviceRow(id: d.record.deviceId, name: nameOf(d.record, d.meta), kind: d.record.kind.rawValue, state: state,
                                  isSelf: d.record.deviceId == c.deviceId, canRevoke: model.isOwner && d.record.deviceId != c.deviceId,
                                  dependents: dependents(of: d.record.deviceId, in: rt.devices))
        }
    }

    // MARK: state.json and relay.json

    /// The `source` and, for a follower, what it knows about forwarded waits (relay DESIGN 5.3).
    public func decorate(_ state: inout WaitState) {
        guard active, let rt = runtime, let c = config else { return }
        let st = rt.status
        let holderName = rt.devices.first { $0.record.deviceId == st.holder }?.meta?.name
        state.source = WaitState.Source(mode: st.degraded || st.holder == nil ? "local" : "relay", holder: st.holder == c.deviceId ? hostName() : holderName,
                                        holderKind: st.holderKind?.rawValue, degraded: st.degraded)
        if st.state != .holder {
            state.pid = ProcessInfo.processInfo.processIdentifier
            if let at = st.lastViewAt { state.updatedAt = at }
            for id in forwarded where !state.waits.contains(where: { $0.id == id }) { state.waits.append(WaitState.Ack(id: id, status: "tracking")) }
        }
    }

    private func writeRelayJSON() {
        guard let rt = runtime, let c = config else { return }
        let st = rt.status
        let o: [String: Any] = ["mode": "relay", "owner": ownerKind.rawValue, "device": c.deviceId, "relay": c.relayURL, "state": st.state.rawValue, "holder": st.holder as Any, "leaseEpoch": st.leaseEpoch,
                                "lastViewAt": st.lastViewAt.map { ISO8601DateFormatter().string(from: $0) } as Any, "degraded": st.degraded]
        if let d = try? JSONSerialization.data(withJSONObject: o.compactMapValues { $0 is NSNull ? nil : $0 }, options: [.sortedKeys]) {
            let path = RelayPaths.relayJSON(supportDir: supportDir)
            // the same content is written again only often enough for the file to stay fresh (readers allow 60 s)
            if let last = relayWritten, last.data == d, -last.at.timeIntervalSinceNow < Self.relayJSONRefresh, FileManager.default.fileExists(atPath: path) { return }
            relayWritten = (try? WaitJSON.writeAtomically(d, to: path)) == nil ? nil : (d, Date())
        }
    }

    static let relayJSONRefresh: TimeInterval = 10
    private var relayWritten: (data: Data, at: Date)?

    // MARK: waits (5.2)

    /// Engine queue. Forward new request files, cancel the ones that are gone, and return what the engine should track.
    public func waiters(local: [WaitRequest]) -> [WaitRequest] {
        guard active, let rt = runtime else { return local }
        let ids = Set(local.map(\.id))
        for r in local where !forwarded.contains(r.id) { if rt.forward(r) { forwarded.insert(r.id) } }
        for id in forwarded.subtracting(ids) { rt.cancelWait(id: id); forwarded.remove(id) }
        return rt.mergedWaiters(local: local)
    }

    public func poke() { work.async { self.runtime?.pokePoll() } }

    // MARK: headless (end-to-end runs)

    /// `--relay-setup <url> <secret>`, `--relay-join <link>`, `--relay-add-device <file>` (writes the pairing link there and approves the first claim), `--relay-enable-cloud <token file> --relay-accept-cloud-trust`, `--relay-disable-cloud-on <file>`. For scripted runs only.
    public func runHeadless(_ args: [String]) {
        func value(_ flag: String, _ n: Int = 1) -> [String]? { args.firstIndex(of: flag).flatMap { $0 + n < args.count ? Array(args[($0 + 1)...($0 + n)]) : nil } }
        func say(_ s: String) { FileHandle.standardError.write(Data(("[relay-headless] " + TerminalText.clean(s) + "\n").utf8)) }
        let name = value("--relay-name")?.first ?? "E2E Mac"
        let setup = value("--relay-setup", 2), join = value("--relay-join")
        if setup != nil || join != nil {
            // the coordinator opens the key store on its own queue: wait for it, then enroll, and leave with a status when that does not work out
            func fail(_ why: String) -> Never { say("failed: " + why); exit(1) }
            let deadline = Date().addingTimeInterval(30)
            var requested = false
            let waiter = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { t in
                if !requested {
                    guard self.isReadyToEnroll else {
                        if Date() > deadline { fail("the relay did not open its key store within 30 s (the background service may hold the identity or the owner lock)") }
                        return
                    }
                    requested = true
                    if self.model.configured { say("already enrolled"); t.invalidate(); return }
                    if let v = setup { say("setting up"); self.model.setUp(v[0], v[1], name) } else if let v = join { say("joining"); self.model.join(v[0], name) }
                    return
                }
                if let e = self.model.error { fail(e) }
                if self.model.configured && !self.model.busy { say("enrolled"); t.invalidate() }
                else if Date() > deadline.addingTimeInterval(60) { fail("enrolling did not finish within 90 s") }
            }
            _ = waiter
        }
        // scripted runs only, with a fake token in a file: the app has no other way to enable the cloud agent without the dialog
        if let file = value("--relay-enable-cloud")?.first, args.contains("--relay-accept-cloud-trust") {
            let waiter = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
                guard self.model.configured, self.model.cloud?.offered == true else { return }
                t.invalidate()
                guard let token = try? String(contentsOfFile: file, encoding: .utf8) else { say("token file unreadable"); return }
                say("enabling the cloud agent"); self.model.enableCloudAgent(token)
            }
            _ = waiter
        }
        // `--relay-disable-cloud-on <file>`: turn the cloud agent off once that file exists
        if let file = value("--relay-disable-cloud-on")?.first {
            let waiter = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
                guard FileManager.default.fileExists(atPath: file), self.model.cloud?.enabled == true else { return }
                t.invalidate()
                say("turning the cloud agent off"); self.model.disableCloudAgent()
            }
            _ = waiter
        }
        guard let out = value("--relay-add-device")?.first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            let waiter = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
                guard self.model.configured else { return }
                t.invalidate()
                self.model.startPairing()
                if let l = self.model.pairingLink { try? l.write(toFile: out, atomically: true, encoding: .utf8); say("pairing link written") }
                Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t2 in
                    if let c = self.model.pendingClaim { say("approving \(c.name) (\(c.kind))"); self.model.approvePairing(c.fingerprint); t2.invalidate() }
                }
            }
            _ = waiter
        }
    }

    // MARK: RelayRuntimeDelegate

    public func runtime(_ r: RelayRuntime, didApply view: EngineView, receivedAt: Date) { viewApplied = true }

    public func runtime(_ r: RelayRuntime, deliver event: NoticeEvent) {
        let notice = NoticeRenderer.render(event)
        DispatchQueue.main.async { self.controller?.deliver([notice]) }
    }

    public func runtime(_ r: RelayRuntime, awaySummary pass: Int, fail: Int) {
        var parts: [String] = []
        if pass > 0 { parts.append(LF("%d passed", pass)) }
        if fail > 0 { parts.append(LF("%d failed", fail)) }
        let n = Notice(id: "away-\(Int(Date().timeIntervalSince1970))", kind: .summary, title: L("While you were away"), body: LF("While you were away: %@", parts.localizedList()),
                       actionTitle: L("Open panel"), actionURL: nil, rowKey: nil, passCount: 0, failCount: 0)
        DispatchQueue.main.async { self.controller?.deliver([n]) }
    }
}

/// The relay's push channel (7.1). Only hints: everything it announces is fetched and verified over HTTP.
final class RelaySocket {
    private let client: RelayHTTPClient
    private let onMessage: ([String: Any]) -> Void
    private var task: URLSessionWebSocketTask?
    private var stopped = false
    private var backoff: TimeInterval = 1
    private var pingTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "waitboard.relaysocket")

    init(client: RelayHTTPClient, onMessage: @escaping ([String: Any]) -> Void) { self.client = client; self.onMessage = onMessage }

    func start() { queue.async { self.connect() } }
    func stop() { stopped = true; pingTimer?.cancel(); task?.cancel(with: .goingAway, reason: nil) }

    private func connect() {
        guard !stopped, let req = try? client.webSocketRequest() else { return }
        let t = URLSession.shared.webSocketTask(with: req)
        task = t
        t.resume()
        receive(t)
        pingTimer?.cancel()
        let p = DispatchSource.makeTimerSource(queue: queue)
        p.schedule(deadline: .now() + 30, repeating: 30)
        p.setEventHandler { t.send(.string("{\"t\":\"ping\"}")) { _ in } }
        p.resume()
        pingTimer = p
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self, !self.stopped else { return }
            switch result {
            case .success(let m):
                self.backoff = 1
                var data: Data?
                switch m { case .string(let s): data = Data(s.utf8); case .data(let d): data = d; @unknown default: break }
                if let data, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], (o["t"] as? String) != "pong" { self.onMessage(o) }
                self.receive(t)
            case .failure:
                self.queue.asyncAfter(deadline: .now() + self.backoff) { self.backoff = min(self.backoff * 2, 60); self.connect() }
            }
        }
    }
}
#endif
