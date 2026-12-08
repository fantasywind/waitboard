// The device side of the lease protocol (DESIGN 4.2, 4.4, 4.6, 4.10): standalone, connecting, follower, acquiring, holder, yielding, degraded.
// Every deadline runs on a monotonic clock (`ContinuousClock`); wall-clock time is never used for lease decisions.
import Foundation

public enum LeaseTiming {
    public static let ttl: Duration = .seconds(45)
    /// The TTL a relay may grant: never longer than the design's `LEASE_TTL`, so a relay cannot stretch the self-fencing deadline (DESIGN 4.7) and let two holders overlap.
    public static func clampedTTL(ms: Int) -> Duration { .milliseconds(max(0, min(ms, 45_000))) }
    public static let renewEvery: Duration = .seconds(15)
    public static let fenceMargin: Duration = .seconds(15)
    /// The holder stops starting GitHub requests this long before the fence deadline (in-flight requests end first).
    public static let fenceGuard: Duration = .seconds(2)
    public static let statusEveryEligible: Duration = .seconds(15)
    public static let statusEveryIdle: Duration = .seconds(60)
    public static let handoffDeadline: Duration = .seconds(20)
    public static let releaseHandoffBudget: Duration = .seconds(3)
    public static let handoffPeriodic: Duration = .seconds(300)
    public static let degradedAfter: Duration = .seconds(120)
    public static let reacquireDebounce: Duration = .seconds(10)
    public static let retryAfterFailure: Duration = .seconds(5)
    /// A lease epoch the relay announces may be this far above the highest one this device has seen, plus `epochsPerSecondLimit` for every second since: the relay
    /// raises it once per takeover (a takeover takes at least an offer timeout), so a jump of thousands in a moment is not honest. Without a limit a relay could
    /// announce an epoch near 2^40 and make views and handoffs sealed under it exhaust the receivers' counter range (DESIGN 4.3).
    public static let maxEpochJump: UInt64 = 1000
    public static let epochsPerSecondLimit: Double = 0.2
}

/// A monotonic clock the tests can drive. The default counts sleep on Darwin (`ContinuousClock`).
public protocol LeaseClock: AnyObject { var now: ContinuousClock.Instant { get } }
public final class SystemLeaseClock: LeaseClock {
    public init() {}
    public var now: ContinuousClock.Instant { ContinuousClock.now }
}

public enum LeaseState: String, Equatable { case standalone, connecting, follower, acquiring, holder, yielding, degraded }

public enum StopReason: String, Equatable {
    case ineligible, yielded, fenced, lost, released, relayUnreachable, revoked
}

public struct LeaseGrant: Equatable {
    public var epoch: UInt64
    public var handoff: HandoffRef?
}

public struct LeaseHooks {
    /// Current conditions of this device; read at every tick.
    public var conditions: () -> DeviceConditions
    /// This device became the holder: start polling (import `grant.handoff` first when there is one).
    public var didBecomeHolder: (LeaseGrant) -> Void
    /// This device is no longer the holder: stop polling and discard unpublished results.
    public var didStopHolding: (StopReason) -> Void
    /// Upload a handoff within `budget` and return its blob id, or nil when none could be made. Called while releasing or yielding.
    public var prepareHandoff: (Duration) -> String?
    /// The periodic handoff (every 300 s while holding).
    public var periodicHandoff: () -> Void
    public var demandChanged: (Demand) -> Void
    public var waitsCursorChanged: (Int64) -> Void
    /// The relay's view of the lease, after every status reply and server message.
    public var leaseChanged: (LeaseInfo) -> Void
    /// The relay has not been reachable for 120 s and this device may poll for local demand only (humans), or stops (agents).
    public var degradedChanged: (Bool) -> Void
    /// The encrypted raw conditions for the Devices UI (optional; needs a vault key).
    public var statusEnvelope: (DeviceConditions) -> String?
    /// A status reply said the vault rotation is pending (owners complete it).
    public var rotationPending: () -> Void

    public init(conditions: @escaping () -> DeviceConditions,
                didBecomeHolder: @escaping (LeaseGrant) -> Void = { _ in },
                didStopHolding: @escaping (StopReason) -> Void = { _ in },
                prepareHandoff: @escaping (Duration) -> String? = { _ in nil },
                periodicHandoff: @escaping () -> Void = {},
                demandChanged: @escaping (Demand) -> Void = { _ in },
                waitsCursorChanged: @escaping (Int64) -> Void = { _ in },
                leaseChanged: @escaping (LeaseInfo) -> Void = { _ in },
                degradedChanged: @escaping (Bool) -> Void = { _ in },
                statusEnvelope: @escaping (DeviceConditions) -> String? = { _ in nil },
                rotationPending: @escaping () -> Void = {}) {
        self.conditions = conditions; self.didBecomeHolder = didBecomeHolder; self.didStopHolding = didStopHolding; self.prepareHandoff = prepareHandoff
        self.periodicHandoff = periodicHandoff; self.demandChanged = demandChanged; self.waitsCursorChanged = waitsCursorChanged; self.leaseChanged = leaseChanged
        self.degradedChanged = degradedChanged; self.statusEnvelope = statusEnvelope; self.rotationPending = rotationPending
    }
}

/// Messages the relay pushes over the WebSocket that matter to the lease (`offer`, `yield`, `lease`, `demand`).
public enum LeaseServerMessage: Equatable {
    case offer, yield(successor: String?), lease(LeaseInfo), demand(Demand), revoked
}

public final class LeaseClient {
    public let kind: DeviceKind
    public let deviceId: String
    private let api: RelayAPI
    private let clock: LeaseClock
    private let hooks: LeaseHooks
    private let lock = NSRecursiveLock()

    private var _state: LeaseState = .standalone
    private var epoch: UInt64 = 0
    private var ttl: Duration = LeaseTiming.ttl
    private var lastRenewSentAt: ContinuousClock.Instant?
    private var lastRenewAttemptAt: ContinuousClock.Instant?
    private var lastStatusAt: ContinuousClock.Instant?
    private var lastStatusSignature: String?
    private var lastAcquireAttemptAt: ContinuousClock.Instant?
    private var lastHandoffAt: ContinuousClock.Instant?
    private var lastSuccessAt: ContinuousClock.Instant?
    private var yieldStartedAt: ContinuousClock.Instant?
    private var wasEligible = false
    private var debounceUntil: ContinuousClock.Instant?
    private var releasedForIneligibility = false
    private var pendingOffer = false
    private var lastLease: LeaseInfo?
    private var highestEpoch: UInt64?
    private var highestEpochAt: ContinuousClock.Instant?
    /// The highest lease epoch this device recorded when it applied a view or handoff under the vault epoch it holds (persisted by the receiver), nil when there is
    /// none. It seeds the baseline after a restart: otherwise the first epoch a relay announces to a fresh process would count as the baseline, whatever it is.
    public var persistedEpochFloor: () -> UInt64? = { nil }
    /// One line when an announced lease epoch is refused; never the relay's text.
    public var log: (String) -> Void = { _ in }
    private var lastDemand = Demand()
    private var lastWaitsCursor: Int64 = 0

    public init(deviceId: String, kind: DeviceKind, api: RelayAPI, clock: LeaseClock = SystemLeaseClock(), hooks: LeaseHooks) {
        self.deviceId = deviceId; self.kind = kind; self.api = api; self.clock = clock; self.hooks = hooks
    }

    public var state: LeaseState { lock.lock(); defer { lock.unlock() }; return _state }
    public var leaseEpoch: UInt64 { lock.lock(); defer { lock.unlock() }; return epoch }
    public var lastKnownLease: LeaseInfo? { lock.lock(); defer { lock.unlock() }; return lastLease }
    /// True while the relay is out of reach for 120 s or more (devices keep local demand polling; agents stop).
    public var isDegraded: Bool { state == .degraded }

    // MARK: control

    /// Leave standalone: the next `tick` connects.
    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard _state == .standalone else { return }
        _state = .connecting
        lastSuccessAt = clock.now
    }

    /// Back to standalone (the relay was left). A holder stops polling first.
    public func stop() {
        lock.lock(); defer { lock.unlock() }
        let wasHolding = _state == .holder || _state == .yielding
        if wasHolding { try? api.release(epoch: epoch, reason: "left", handoffBlobId: nil) }
        _state = .standalone
        if wasHolding { hooks.didStopHolding(.released) }
    }

    /// The Mac is about to sleep, or the user switched polling off: give the lease up now (with a handoff when it can be uploaded in 3 s).
    public func releaseNow(reason: String) {
        lock.lock(); defer { lock.unlock() }
        guard _state == .holder || _state == .yielding else { return }
        releaseHeldLease(reason: reason, budget: LeaseTiming.releaseHandoffBudget, stop: .ineligible)
        releasedForIneligibility = true
    }

    /// Whether the holder may start a GitHub request batch right now (fence check, 4.4). False for every other state.
    public var mayRequestGitHub: Bool {
        lock.lock(); defer { lock.unlock() }
        guard _state == .holder, let sent = lastRenewSentAt else { return false }
        return clock.now < sent + ttl - LeaseTiming.fenceMargin - LeaseTiming.fenceGuard
    }

    public func conditionsChanged() { lock.lock(); lastStatusSignature = nil; lock.unlock() }

    public func handle(_ message: LeaseServerMessage) {
        lock.lock(); defer { lock.unlock() }
        switch message {
        case .offer: pendingOffer = true
        case .yield: if _state == .holder { beginYield() }
        case .lease(let l): if acceptEpoch(l.epoch) { lastLease = l; hooks.leaseChanged(l) }
        case .demand(let d): applyDemand(d)
        case .revoked: if _state == .holder || _state == .yielding { stopHolding(.revoked) }; _state = .standalone
        }
    }

    // MARK: the loop

    /// Do whatever is due. Call about once a second from one serial queue.
    public func tick() {
        lock.lock(); defer { lock.unlock() }
        let now = clock.now
        let c = hooks.conditions()
        let status = LeaseScore.compute(c, kind: kind)
        trackEligibility(status, now: now)
        switch _state {
        case .standalone: return
        case .connecting: connect(status: status, conditions: c, now: now)
        case .follower, .acquiring: follow(status: status, conditions: c, now: now)
        case .holder: hold(status: status, conditions: c, now: now)
        case .yielding: yield(status: status, conditions: c, now: now)
        case .degraded: recover(status: status, conditions: c, now: now)
        }
        checkReachability(now: now)
    }

    // MARK: states

    private func trackEligibility(_ s: ElectionStatus, now: ContinuousClock.Instant) {
        if s.eligible && !wasEligible && releasedForIneligibility { debounceUntil = now + LeaseTiming.reacquireDebounce }
        wasEligible = s.eligible
    }

    private func connect(status: ElectionStatus, conditions: DeviceConditions, now: ContinuousClock.Instant) {
        if sendStatus(status, conditions: conditions, now: now) { _state = .follower }
    }

    private func follow(status: ElectionStatus, conditions: DeviceConditions, now: ContinuousClock.Instant) {
        if statusDue(status, now: now) { _ = sendStatus(status, conditions: conditions, now: now) }
        guard _state == .follower else { return }
        guard status.eligible, canAcquire(now: now) else { return }
        let wantsFree = lastLease?.state == "FREE"
        let retryOK = lastAcquireAttemptAt.map { now - $0 >= LeaseTiming.retryAfterFailure } ?? true
        if pendingOffer || (wantsFree && retryOK) { attemptAcquire(now: now) }
        pendingOffer = false
    }

    /// False (and a log line) when `e` is more than `maxEpochJump` plus the time-based allowance above the highest lease epoch seen so far, or beyond what a receiver
    /// records at all. The first epoch ever seen sets the baseline when nothing was recorded before (a device may join a relay that has long been running); after a restart the baseline is what the receiver persisted.
    private func acceptEpoch(_ e: UInt64) -> Bool {
        guard e <= EnvelopeReceiver.maxCounter else { log("lease epoch refused: out of range"); return false }
        let now = clock.now
        if highestEpoch == nil, let floor = persistedEpochFloor(), floor <= EnvelopeReceiver.maxCounter { highestEpoch = floor; highestEpochAt = now }
        if let high = highestEpoch, let at = highestEpochAt, e > high {
            let (sec, atto) = (now - at).components
            let elapsed = max(0, Double(sec) + Double(atto) / 1e18)
            let allowed = LeaseTiming.maxEpochJump + UInt64(min(elapsed * LeaseTiming.epochsPerSecondLimit, 1e12))
            guard e - high <= allowed else { log("lease epoch refused: jumped from \(high) to \(e)"); return false }
        }
        if highestEpoch.map({ e > $0 }) ?? true { highestEpoch = e; highestEpochAt = now }
        return true
    }

    private func canAcquire(now: ContinuousClock.Instant) -> Bool {
        if let d = debounceUntil, now < d { return false }
        return true
    }

    private func attemptAcquire(now: ContinuousClock.Instant) {
        _state = .acquiring
        lastAcquireAttemptAt = now
        do {
            let reply = try api.acquire()
            noteSuccess(now: clock.now)
            // the relay thinks this device holds the lease; without a believable epoch it will not act on it, and the grant runs out on its own
            guard acceptEpoch(reply.epoch) else { _state = .follower; return }
            epoch = reply.epoch
            ttl = LeaseTiming.clampedTTL(ms: reply.ttlMs)
            lastRenewSentAt = now
            lastRenewAttemptAt = now
            lastHandoffAt = now
            _state = .holder
            releasedForIneligibility = false
            hooks.didBecomeHolder(LeaseGrant(epoch: reply.epoch, handoff: reply.handoff))
        } catch let e as RelayAPIError {
            _state = .follower
            if e.isUnreachable { noteFailure() } else { noteSuccess(now: clock.now) }
        } catch { _state = .follower }
    }

    private func hold(status: ElectionStatus, conditions: DeviceConditions, now: ContinuousClock.Instant) {
        guard let sent = lastRenewSentAt else { return }
        // self-fence: the relay may hand the lease to someone else 15 s after this
        if now >= sent + ttl - LeaseTiming.fenceMargin - LeaseTiming.fenceGuard {
            stopHolding(.fenced)
            return
        }
        if !status.eligible {
            releaseHeldLease(reason: status.reason?.rawValue ?? "ineligible", budget: LeaseTiming.releaseHandoffBudget, stop: .ineligible)
            releasedForIneligibility = true
            return
        }
        if let la = lastHandoffAt, now - la >= LeaseTiming.handoffPeriodic { lastHandoffAt = now; hooks.periodicHandoff() }
        let due = (lastRenewAttemptAt.map { now - $0 >= LeaseTiming.renewEvery } ?? true)
        let retry = (lastRenewAttemptAt.map { now - $0 >= LeaseTiming.retryAfterFailure } ?? true)
        guard due || (retry && now - sent >= LeaseTiming.renewEvery) else { return }
        lastRenewAttemptAt = now
        do {
            let reply = try api.renew(epoch: epoch, status: StatusBody(status, statusEnv: hooks.statusEnvelope(conditions)))
            noteSuccess(now: clock.now)
            lastRenewSentAt = now
            ttl = LeaseTiming.clampedTTL(ms: reply.ttlMs)
            applyDemand(reply.demand)
            if let w = reply.waitsCursor, w != lastWaitsCursor { lastWaitsCursor = w; hooks.waitsCursorChanged(w) }
            if reply.yield { beginYield(); yield(status: status, conditions: conditions, now: now) }
        } catch let e as RelayAPIError {
            switch e.code {
            case "lease_lost", "stale_epoch", "not_holder": stopHolding(.lost)
            case "revoked": stopHolding(.revoked); _state = .standalone
            default: noteFailure()
            }
        } catch { noteFailure() }
    }

    private func beginYield() {
        guard _state == .holder else { return }
        _state = .yielding
        yieldStartedAt = clock.now
    }

    private func yield(status: ElectionStatus, conditions: DeviceConditions, now: ContinuousClock.Instant) {
        guard let started = yieldStartedAt else { return }
        if now - started >= LeaseTiming.handoffDeadline {
            // the relay returns the lease to HELD at the deadline; keep renewing like a holder
            _state = .holder
            return
        }
        releaseHeldLease(reason: "yield", budget: LeaseTiming.handoffDeadline - (now - started), stop: .yielded)
    }

    private func recover(status: ElectionStatus, conditions: DeviceConditions, now: ContinuousClock.Instant) {
        if sendStatus(status, conditions: conditions, now: now) {
            _state = .follower
            hooks.degradedChanged(false)
        }
    }

    // MARK: pieces

    private func releaseHeldLease(reason: String, budget: Duration, stop: StopReason) {
        let blob = hooks.prepareHandoff(budget)
        do { try api.release(epoch: epoch, reason: reason, handoffBlobId: blob); noteSuccess(now: clock.now) } catch let e as RelayAPIError { if e.isUnreachable { noteFailure() } } catch {}
        stopHolding(stop)
    }

    private func stopHolding(_ reason: StopReason) {
        let was = _state == .holder || _state == .yielding
        if _state != .standalone { _state = .follower }
        lastRenewSentAt = nil
        pendingOffer = false
        lastStatusSignature = nil
        if was { hooks.didStopHolding(reason) }
    }

    private func statusDue(_ s: ElectionStatus, now: ContinuousClock.Instant) -> Bool {
        if lastStatusSignature != s.signature { return true }
        guard let at = lastStatusAt else { return true }
        return now - at >= (s.eligible ? LeaseTiming.statusEveryEligible : LeaseTiming.statusEveryIdle)
    }

    @discardableResult
    private func sendStatus(_ s: ElectionStatus, conditions: DeviceConditions, now: ContinuousClock.Instant) -> Bool {
        do {
            let reply = try api.postStatus(StatusBody(s, statusEnv: hooks.statusEnvelope(conditions)))
            lastStatusAt = now
            lastStatusSignature = s.signature
            noteSuccess(now: clock.now)
            if acceptEpoch(reply.lease.epoch) { lastLease = reply.lease; hooks.leaseChanged(reply.lease) }
            if reply.offer { pendingOffer = true }
            if reply.pendingRotation == true { hooks.rotationPending() }
            applyDemand(reply.demand)
            if let w = reply.waitsCursor, w != lastWaitsCursor { lastWaitsCursor = w; hooks.waitsCursorChanged(w) }
            return true
        } catch let e as RelayAPIError {
            if e.code == "revoked" || e.code == "unknown_device" { if _state == .holder { stopHolding(.revoked) }; _state = .standalone; hooks.degradedChanged(false); return false }
            if e.isUnreachable { noteFailure() } else { noteSuccess(now: clock.now) }
            return false
        } catch { noteFailure(); return false }
    }

    private func applyDemand(_ d: Demand) {
        guard d != lastDemand else { return }
        lastDemand = d
        hooks.demandChanged(d)
    }

    private func noteSuccess(now: ContinuousClock.Instant) { lastSuccessAt = now }
    private func noteFailure() {}

    /// 4.10: unreachable for 120 s. Humans fall back to degraded polling for local demand; agents just stop (they stay `follower`, never holder).
    private func checkReachability(now: ContinuousClock.Instant) {
        guard _state != .standalone, _state != .degraded, let ok = lastSuccessAt, now - ok >= LeaseTiming.degradedAfter else { return }
        if _state == .holder || _state == .yielding { stopHolding(.relayUnreachable) }
        guard !kind.isAgent else { _state = .connecting; return }
        _state = .degraded
        hooks.degradedChanged(true)
    }
}
