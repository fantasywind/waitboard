// The relay-mode loop shared by the Mac app and the agent: lease client, holder polling and publishing, follower view applying, events, waits,
// manifests. A host (app or agent) calls `tick()` about once a second from ONE serial queue and feeds WebSocket messages to `serverMessage`.
import Foundation
import WaitBoardActivity
import WaitBoardCore

/// What a device publishes about itself (DESIGN 8.5, type 4): its sessions (Macs) and the preferences that stay on the device.
/// The manifests of the other devices as this device last read them. A rotation makes every one of them unreadable until its device seals it again under the new
/// epoch; until then the old one stands, so the union of sessions does not drop out for a period. Only for a device this one still trusts, and not past `maxAge`.
public struct ManifestCache {
    public private(set) var items: [String: DeviceManifest] = [:]
    public init() {}
    public mutating func merge(_ fresh: [String: DeviceManifest], trusted: Set<String>, now: Date, maxAge: TimeInterval = 7 * 86400) {
        var out = fresh
        for (id, old) in items where out[id] == nil && trusted.contains(id) && now.timeIntervalSince(old.publishedAt) <= maxAge { out[id] = old }
        items = out
    }
}

public struct DeviceManifest: Codable, Equatable {
    public static let schema = 1
    public var sessions: SessionManifest?
    public var prefs: DevicePrefs
    public var timeZone: String
    public var publishedAt: Date
    /// The departure log of the merge trains (at most 64 KiB). Only the device that holds the lease attaches it; absent in a manifest of an older build.
    public var trainLog: TrainLogSnapshot?
    public init(sessions: SessionManifest?, prefs: DevicePrefs, timeZone: String = TimeZone.current.identifier, publishedAt: Date, trainLog: TrainLogSnapshot? = nil) {
        self.sessions = sessions; self.prefs = prefs; self.timeZone = timeZone; self.publishedAt = publishedAt; self.trainLog = trainLog
    }
}

/// What the host needs to react to.
public protocol RelayRuntimeDelegate: AnyObject {
    /// A follower applied a view (draw, write `state.json`).
    func runtime(_ r: RelayRuntime, didApply view: EngineView, receivedAt: Date)
    /// A notification this device must show now (already de-duplicated by id).
    func runtime(_ r: RelayRuntime, deliver event: NoticeEvent)
    /// Events older than 10 minutes, counted into one "while you were away" summary.
    func runtime(_ r: RelayRuntime, awaySummary pass: Int, fail: Int)
}

public struct RuntimeStatus: Equatable {
    public var state: LeaseState
    public var holder: String?
    public var holderName: String?
    public var holderKind: DeviceKind?
    public var leaseEpoch: UInt64
    public var lastViewAt: Date?
    public var degraded: Bool
}

public final class RelayRuntime {
    public static let followerViewEvery: TimeInterval = 5
    public static let eventsEvery: TimeInterval = 5
    public static let manifestEvery: TimeInterval = 300
    public static let manifestsFetchEvery: TimeInterval = 60
    public static let staleEventAge: TimeInterval = 600
    /// The clock skew the relay itself tolerates (DESIGN 4.8, 120 s): an event dated further ahead is refused, so a sealed date cannot keep it fresh for ever.
    public static let eventClockSkew: TimeInterval = 120

    /// An error as it may be logged: what the relay put into its own error replies is cleaned (`LogSafe`).
    static func loggable(_ error: Error) -> String { (error as? RelayAPIError)?.logText ?? LogSafe.clean("\(error)") }

    public enum EventAge: Equatable { case fresh, stale, future }

    /// Age of an event from the `createdAt` the sender sealed into its header (never the relay's `receivedAt`).
    public static func eventAge(createdAtMs: Int64, now: Date) -> EventAge {
        let age = now.timeIntervalSince(Date(timeIntervalSince1970: Double(createdAtMs) / 1000))
        if age < -eventClockSkew { return .future }
        return age > staleEventAge ? .stale : .fresh
    }

    public let session: RelaySession
    public let engine: Engine
    public private(set) var lease: LeaseClient!
    public let deviceKind: DeviceKind
    public weak var delegate: RelayRuntimeDelegate?
    public var conditions: () -> DeviceConditions
    /// A Mac supplies its sessions; an agent does not.
    public var sessionManifest: () -> SessionManifest?
    public var localPrefs: () -> DevicePrefs
    public var notifyOn: NotifyOn = .activeDevice
    /// The preferences the owners share (DESIGN 8.5): written when this device changes one of them, read back whatever the lease state.
    public let sharedPrefs: SharedPrefsSync
    /// A shared preference arrived from another device and is already in `engine.prefs` and `notifyOn`: the host stores it and redraws. Runs on the queue of `tick`.
    public var onSharedPrefs: (SharedPrefs, Set<SharedPrefs.Field>) -> Void = { _, _ in }
    /// One line per notable step (lease changes, hand-over); never a secret or a header.
    public var log: (String) -> Void = { _ in }
    /// The wait requests of this device's own CLI (request files); the holder tracks them together with the ones that came through the relay.
    public var localWaiters: () -> [WaitRequest] = { [] }
    private var remoteWaiters: [WaitRequest] = []

    private let notify: NotifyEngine
    private let planner = DeliveryPlanner()
    /// Which Live Activity stage to post next (relay DESIGN 7.5); forgotten with the lease.
    private let liveStages = LiveStagePlanner()
    private var holding = false
    private var nextPollAt = Date.distantPast
    private var pollNow = false
    private var waitsDue = false
    private var waitsCursor: Int64 = 0
    private var knownWaitsCursor: Int64 = 0
    private var eventsCursor: Int64 = 0
    private var lastViewFetch = Date.distantPast
    private var lastEventsFetch = Date.distantPast
    private var lastManifestPublish = Date.distantPast
    private var lastManifestFetch = Date.distantPast
    private var lastViewSeq: UInt64 = 0
    private var lastViewAt: Date?
    private var lastHolderSeq: Int64 = 0
    private var manifestCache = ManifestCache()
    private var lastTrainLogMerge = Date.distantPast
    private var manifests: [String: DeviceManifest] { manifestCache.items }
    private var metaNames: [String: DeviceMeta] = [:]
    private let metaLock = NSLock()
    private var deviceRecords: [DeviceRecord] = []
    private var lastDevicesFetch = Date.distantPast
    private var lastPlannedAt: Date?
    private var degradedNow = false
    private var rotationDue = false
    private var holderByEpoch: [UInt64: String] = [:]
    private var nextRotationTry = Date.distantPast

    public init(session: RelaySession, engine: Engine, kind: DeviceKind, clock: LeaseClock = SystemLeaseClock(),
                conditions: @escaping () -> DeviceConditions, sessionManifest: @escaping () -> SessionManifest? = { nil },
                localPrefs: @escaping () -> DevicePrefs = { DevicePrefs() }) {
        self.session = session; self.engine = engine; self.deviceKind = kind; self.conditions = conditions
        self.sessionManifest = sessionManifest; self.localPrefs = localPrefs
        self.notify = NotifyEngine(store: engine.history)
        self.sharedPrefs = SharedPrefsSync(session: session)
        let hooks = LeaseHooks(
            conditions: { [unowned self] in self.conditions() },
            didBecomeHolder: { [unowned self] g in self.becameHolder(g) },
            didStopHolding: { [unowned self] r in self.stoppedHolding(r) },
            prepareHandoff: { [unowned self] budget in self.makeHandoff(budget: budget) },
            periodicHandoff: { [unowned self] in _ = self.makeHandoff(budget: .seconds(10)) },
            demandChanged: { [unowned self] d in self.demand(d) },
            waitsCursorChanged: { [unowned self] c in if c > self.knownWaitsCursor { self.knownWaitsCursor = c; self.waitsDue = true } },
            degradedChanged: { [unowned self] d in self.degradedNow = d; if self.deviceKind == .mac { self.engine.mode = d ? .degraded : (self.holding ? .holder : .follower) } },
            rotationPending: { [unowned self] in self.rotationDue = true })
        self.lease = LeaseClient(deviceId: session.deviceId, kind: kind, api: session.api, clock: clock, hooks: hooks)
        self.lease.log = { [unowned self] line in self.log(line) }
        self.lease.persistedEpochFloor = { [unowned self] in self.session.receiver.leaseEpochFloor(vaultEpoch: self.session.keyring.epoch) }
        self.sharedPrefs.log = { [unowned self] line in self.log(line) }
        self.sharedPrefs.onRemote = { [unowned self] shared, fields in self.applyShared(shared, fields: fields) }
    }

    // MARK: shared preferences

    private func applyShared(_ shared: SharedPrefs, fields: Set<SharedPrefs.Field>) {
        var p = engine.prefs
        shared.apply(to: &p, fields: fields)
        engine.prefs = p
        if fields.contains(.notifyOn) { notifyOn = shared.notifyOn }
        onSharedPrefs(shared, fields)
    }

    /// The host changed its own preferences (the queue of `tick`): the shared fields among them go to the relay.
    public func localPrefsChanged(_ p: Prefs) {
        sharedPrefs.localChanged(SharedPrefs(p, notifyOn: notifyOn, ownerLogin: sharedPrefs.current.ownerLogin))
    }

    public func setNotifyOn(_ v: NotifyOn) {
        notifyOn = v
        localPrefsChanged(engine.prefs)
    }

    // MARK: control

    public func start() {
        sharedPrefs.seed(SharedPrefs(engine.prefs, notifyOn: notifyOn))
        engine.mode = .follower; lease.start()
    }

    /// Leave relay mode and go back to what the app did before.
    public func stop() {
        lease.stop()
        holding = false
        engine.mode = .standalone; engine.fence = nil; engine.externalDemand = false
    }

    public var status: RuntimeStatus {
        let l = lease.lastKnownLease
        let holder = lease.state == .holder || lease.state == .yielding ? session.deviceId : (l?.state == "HELD" ? l?.holder : nil)
        let record = deviceRecords.first { $0.deviceId == holder }
        return RuntimeStatus(state: lease.state, holder: holder, holderName: record.flatMap(meta(of:))?.name, holderKind: record?.kind, leaseEpoch: lease.leaseEpoch,
                             lastViewAt: lastViewAt, degraded: lease.isDegraded)
    }

    /// The vault epoch this device holds, the owner that issued it and a short code of the chain digest. Owners compare these on each device: a relay that hid a
    /// revocation from one device shows up as a different code (DESIGN 13.1).
    public struct VaultStatus: Equatable {
        public var epoch: UInt32
        public var issuerId: String?
        public var issuerName: String?
        public var code: String
    }

    public var vaultStatus: VaultStatus {
        let issuer = session.keyring.issuer
        let name = issuer.flatMap { id in deviceRecords.first { $0.deviceId == id } }.flatMap(meta(of:))?.name
        let hex = session.vaultDigest.map { Hex.encode($0.prefix(4)) } ?? "--------"
        return VaultStatus(epoch: session.keyring.epoch, issuerId: issuer, issuerName: name, code: "\(hex.prefix(4))-\(hex.suffix(4))")
    }

    /// The devices of the relay with their decrypted names, for the Devices page.
    /// A name sealed under the epoch before a rotation cannot be opened until its device seals it again; the last name this device read for a device it still
    /// trusts stands in meanwhile.
    public var devices: [(record: DeviceRecord, meta: DeviceMeta?)] { deviceRecords.map { ($0, meta(of: $0)) } }

    /// `trusted` defaults to what this device trusts; a device that is only flagged by the relay is named through the trust without the relay's flags.
    private func meta(of record: DeviceRecord) -> DeviceMeta? { meta(of: record, trusted: nil) }
    private func meta(of record: DeviceRecord, trusted: Set<String>?) -> DeviceMeta? {
        metaLock.lock(); defer { metaLock.unlock() }
        let who = trusted ?? session.trustedDevices
        if let m = session.openMeta(record, trusted: who) { metaNames[record.deviceId] = m; return m }
        return who.contains(record.deviceId) ? metaNames[record.deviceId] : nil
    }

    /// Devices the relay reports as revoked without anything this device can verify (only devices this device trusts otherwise: an id the relay made up is not listed; the name is read like any other device's) (no signed leave declaration, not in the vault chain): untrusted for now, not
    /// revoked. The owner decides on the Devices page (`confirmRevocation`).
    public var unconfirmedRevocations: [(record: DeviceRecord, meta: DeviceMeta?)] {
        let records = deviceRecords
        let ids = session.unconfirmedRevocations(among: records), trusted = session.trustedIgnoringRelayFlags(devices: records)
        return records.filter { ids.contains($0.deviceId) && $0.revoked == true }.map { ($0, meta(of: $0, trusted: trusted)) }
    }

    /// The owner confirms that a device the relay reported as revoked is revoked: it and its subtree go into the chain, and a rotation is made when the relay waits for one.
    public func confirmRevocation(_ id: String) throws {
        try session.confirmRevocation(of: id)
        lastDevicesFetch = .distantPast
    }

    /// Something the holder should act on now: the panel opened, a request arrived.
    public func pokePoll() { pollNow = true }

    public func conditionsChanged() { lease.conditionsChanged() }

    /// Release the lease with a handoff (quit, sleep, leave).
    public func shutdown() { lease.releaseNow(reason: "released") }

    // MARK: WebSocket

    /// A message from the relay socket, already parsed. Everything here is only a hint: the data is fetched and verified over HTTP.
    public func serverMessage(_ m: [String: Any]) {
        switch m["t"] as? String {
        case "offer": lease.handle(.offer)
        case "yield": lease.handle(.yield(successor: m["successor"] as? String))
        case "lease": if let d = try? JSONSerialization.data(withJSONObject: m["lease"] ?? [:]), let l = try? JSONDecoder().decode(LeaseInfo.self, from: d) { lease.handle(.lease(l)) }
        case "demand": lease.handle(.demand(Demand(viewers: m["viewers"] as? Int ?? 0, waits: m["waits"] as? Int ?? 0)))
        case "wait": waitsDue = true
        case "view", "viewAlive": lastViewFetch = .distantPast
        case "event": lastEventsFetch = .distantPast
        case "devices", "vault": lastDevicesFetch = .distantPast
        case "prefs": sharedPrefs.hint()
        case "rotationPending": rotationDue = true
        case "hello": if m["pendingRotation"] as? Bool == true { rotationDue = true }
        case "revoked": lease.handle(.revoked)
        default: break
        }
    }

    // MARK: the loop

    public func tick(now: Date = Date()) {
        lease.tick()
        if let l = lease.lastKnownLease, l.state != "FREE", let h = l.holder {
            holderByEpoch[l.epoch] = h
            if holderByEpoch.count > 16, let oldest = holderByEpoch.keys.min() { holderByEpoch[oldest] = nil }
        }
        completeRotation(now: now)
        resealAfterRotation(now: now)
        refreshDevices(now: now)
        if lease.state != .standalone { sharedPrefs.tick(now: now) }
        switch lease.state {
        case .holder: holderStep(now: now)
        case .follower, .degraded, .acquiring, .yielding, .connecting: followerStep(now: now)
        case .standalone: break
        }
        publishManifest(now: now)
        fetchEvents(now: now)
    }

    /// A device revoked itself (2.7): the relay waits for an owner to rotate the vault key. Every owner that hears of it tries, but only for a device that
    /// proves it left with a declaration it signed; the relay takes the first rotation and answers `409 vault_conflict` to the rest, which then pick up the new
    /// epoch. A flag without a proof rotates nothing (the Devices page offers it to the user). Agents never do this: they cannot admit or exclude anyone.
    private func completeRotation(now: Date) {
        guard rotationDue, now >= nextRotationTry, session.config.role == .owner else { return }
        nextRotationTry = now.addingTimeInterval(15)
        do {
            let did = try session.completePendingRotation()
            rotationDue = false
            lastDevicesFetch = .distantPast
            log(did ? "vault rotated to epoch \(session.keyring.epoch) after a device left" : "no vault rotation made (no signed leave declaration, or already handled)")
        } catch { log("vault rotation failed, retrying: \(Self.loggable(error))") }
    }

    private func refreshDevices(now: Date) {
        guard now.timeIntervalSince(lastDevicesFetch) >= 30 else { return }
        lastDevicesFetch = now
        guard let list = try? session.api.devices() else { return }
        deviceRecords = list.devices
        try? session.updateTrust(list.devices)
        // a device that joined before this build kept no copy of its own name: take it from the relay while it can still be read (a rotation makes it unreadable)
        if session.ownMeta == nil, let me = list.devices.first(where: { $0.deviceId == session.deviceId }), let m = session.openMeta(me) { try? session.rememberMeta(m) }
        if list.vaultEpoch > session.keyring.epoch { try? session.refreshVaultKey() }
        let missed = session.missedRotation
        if missed && !missedRotationLogged { log("missed a vault key update (the relay is at epoch \(list.vaultEpoch), this device holds \(session.keyring.epoch) and has no wrap for the next one): pair this device again") }
        missedRotationLogged = missed
    }

    private var missedRotationLogged = false
    /// The relay has a newer vault epoch than this device holds and no wrap for it: the device missed a key update and has to be paired again.
    public var missedRotation: Bool { session.missedRotation }

    // MARK: holder

    private func becameHolder(_ g: LeaseGrant) {
        holding = true
        engine.mode = .holder
        engine.fence = { [unowned self] in self.lease.mayRequestGitHub }
        session.resetViewState()
        liveStages.reset()
        if let ref = g.handoff {
            // the handoff must come from whoever held the lease of that epoch (as this device saw it), not from any trusted device
            if case .state(let st, _) = session.downloadHandoff(EngineState.self, ref: ref, expectedSender: holderByEpoch[ref.leaseEpoch], ownLeaseEpoch: g.epoch) {
                engine.importState(st)
                liveStages.restore(handoff: st.liveSummary)
                log("hand-over: warm start from epoch \(ref.leaseEpoch) (\(ref.size) bytes), quota interval \(Int(engine.nextInterval())) s")
            } else { log("hand-over: previous state unusable, cold start") }
        } else { log("hand-over: none, cold start") }
        pollNow = true; nextPollAt = .distantPast; waitsDue = true
    }

    private func stoppedHolding(_ r: StopReason) {
        log("lease lost: \(r.rawValue)")
        holding = false
        liveStages.reset()
        engine.fence = nil
        engine.mode = degradedNow && deviceKind == .mac ? .degraded : .follower
    }

    private func makeHandoff(budget: Duration) -> String? {
        guard holding else { return nil }
        var state = engine.exportState()
        state.liveSummary = liveStages.handoff
        return try? session.uploadHandoff(state, leaseEpoch: lease.leaseEpoch)
    }

    private func demand(_ d: Demand) {
        let before = engine.externalDemand
        engine.externalDemand = d.viewers > 0 || d.waits > 0
        if d.viewers > 0, !before, lastViewAt.map({ Date().timeIntervalSince($0) > 5 }) ?? true { pollNow = true }
    }

    private func holderStep(now: Date) {
        guard lease.mayRequestGitHub else { return }
        // the holder plans for every device with that device's own preferences and watches the sessions in the other devices' manifests: it keeps reading them
        if now.timeIntervalSince(lastManifestFetch) >= Self.manifestsFetchEvery { lastManifestFetch = now; fetchManifests(now: now) }
        if waitsDue { waitsDue = false; fetchWaits(now: now) }
        if now >= nextPollAt || pollNow {
            pollNow = false
            engine.reloadSessions()
            engine.poll(now: now)
            nextPollAt = now.addingTimeInterval(engine.nextInterval())
            publish(now: now)
            plan(now: now)
        } else if engine.waitersDue(now: now) {
            engine.pollWaiters(now: now)
            publish(now: now)
        }
    }

    private func publish(now: Date) {
        guard lease.mayRequestGitHub else { return }
        try? session.publishView(engine.exportView(now: now), leaseEpoch: lease.leaseEpoch, polledAt: now)
        lastViewAt = now
    }

    private func fetchWaits(now: Date) {
        guard let r = try? session.fetchWaits(after: waitsCursor) else { return }
        waitsCursor = r.cursor
        let have = Set(remoteWaiters.map(\.id))
        let fresh = r.waits.filter { $0.expiresAt > now && !have.contains($0.id) }
        remoteWaiters = (remoteWaiters + fresh).filter { $0.expiresAt > now }
        engine.waiters = mergedWaiters(local: localWaiters(), now: now)
        if !fresh.isEmpty { engine.pollWaiters(now: now); publish(now: now) }
    }

    /// Local request files plus the waits that reached this holder through the relay (by id).
    public func mergedWaiters(local: [WaitRequest], now: Date = Date()) -> [WaitRequest] {
        let ids = Set(local.map(\.id))
        return local + remoteWaiters.filter { $0.expiresAt > now && !ids.contains($0.id) }
    }

    // MARK: events (holder side, 7.2 and 7.4)

    private func plan(now: Date) {
        var open = Prefs()
        open.notifyCIFailed = true; open.notifyCIDone = true; open.notifyRunnerQueue = true; open.notifyTrainStall = true; open.ciScope = .all
        open.quietStartMinute = nil; open.quietEndMinute = nil; open.mutedUntil = nil
        let board = engine.board(now: now)
        let events = notify.events(board: board, now: now, prefs: open)
        let me = session.deviceId
        var devices: [PlannerDevice] = []
        for r in deviceRecords where r.revoked != true && session.trustedDevices.contains(r.deviceId) {
            let human = r.kind != .agentVM && r.kind != .agentCF
            let prefs = r.deviceId == me ? localPrefs() : (manifests[r.deviceId]?.prefs ?? DevicePrefs())
            devices.append(PlannerDevice(id: r.deviceId, isHuman: human, prefs: prefs, userActive: r.deviceId == me && conditions().userActive, isPhone: r.kind == .ios))
        }
        let marked = Set(engine.prefs.markedTargets)
        let planned = planner.plan(events: events, devices: devices, notifyOn: notifyOn, markedTargets: marked, now: now)
        var posts: [EventPost] = []
        for p in planned {
            if let post = try? session.makeEvent(p.event, collapseId: p.event.id, dedupeKeys: p.event.dedupeKeys.isEmpty ? [p.event.id] : p.event.dedupeKeys, targets: p.targets, leaseEpoch: lease.leaseEpoch) {
                posts.append(post)
                if p.targets.contains(me) { deliverLocally(p.event, eventId: post.id) }
            }
        }
        // Live Activity stages: the clear `live` field only tells the relay which push token to use. The card is sealed for each phone under that phone's own widget
        // key (the widget cannot read the keychain), one post per phone. A phone with no key in its metadata (an older build) is not a target: it could not draw the
        // card, and the planner's memory must not count a `start` it never got.
        let liveBefore = liveStages.track
        var liveSent = false
        var liveKeys: [String: Data] = [:]
        for r in deviceRecords where r.kind == .ios && r.revoked != true && session.trustedDevices.contains(r.deviceId) { liveKeys[r.deviceId] = meta(of: r)?.liveKeyBytes }
        let targets = LiveStagePlanner.targets(devices: devices.filter { !$0.isPhone || liveKeys[$0.id] != nil }, holderId: me, now: now)
        if targets.isEmpty { /* nobody to draw it, or the device list is not loaded yet: the memory stays, so a hand-over is not undone by a gap */ }
        else {
            // a phone that was never sent this activity's start (it joined, or published its key, while it ran) is sent a start, also when nothing else is planned
            let deliveries = liveStages.deliveries(step: liveStages.plan(board: board, now: now), targets: targets)
            if !deliveries.isEmpty {
                let live = session.makeLivePosts(deliveries, keys: liveKeys, leaseEpoch: lease.leaseEpoch, now: now)
                if live.isEmpty { liveStages.restore(liveBefore) } else { posts.append(contentsOf: live); liveSent = true }
            }
        }
        guard !posts.isEmpty else { return }
        // a stage that did not reach the relay is planned again on the next round
        if (try? session.postEvents(posts, leaseEpoch: lease.leaseEpoch)) == nil, liveSent { liveStages.restore(liveBefore) }
    }

    private func deliverLocally(_ e: NoticeEvent, eventId: String) {
        let key = "delivered:\(eventId)"
        guard !engine.history.wasNotified(key) else { return }
        engine.history.markNotified(key, at: Date())
        delegate?.runtime(self, deliver: e)
    }

    // MARK: follower

    private func followerStep(now: Date) {
        guard lease.state == .follower || lease.state == .degraded || lease.state == .acquiring else { return }
        if now.timeIntervalSince(lastViewFetch) >= Self.followerViewEvery {
            lastViewFetch = now
            fetchView(now: now)
        }
        if now.timeIntervalSince(lastManifestFetch) >= Self.manifestsFetchEvery { lastManifestFetch = now; fetchManifests(now: now) }
    }

    private func fetchView(now: Date) {
        guard let latest = try? session.api.latestView() else { return }
        let data = Base64URL.decode(latest.viewEnv) ?? Data()
        let offset = session.api.clockOffsetMs
        do {
            let holder = lease.lastKnownLease?.holder
            if let r = try session.acceptView(EngineView.self, data: data, receivedAt: latest.receivedAt, holder: holder, now: now) {
                // "last updated" is the older of the relay's receive time and the time the holder sealed into the envelope
                let at = ViewFreshness.updatedAt(sealedAtMs: r.header.createdAt, receivedAtMs: latest.receivedAt, alive: false, offsetMs: offset, now: now) ?? .distantPast
                engine.applyView(r.view, now: now)
                lastViewAt = at
                delegate?.runtime(self, didApply: r.view, receivedAt: at)
            }
        } catch EnvelopeError.staleSequence {
            // nothing new: the relay says the holder polled again. That only counts as far as the sealed time of the envelope we already have vouches for it.
            if let sealed = session.sealedTime(ofView: data, holder: lease.lastKnownLease?.holder, now: now),
               let at = ViewFreshness.updatedAt(sealedAtMs: sealed, receivedAtMs: latest.receivedAt, alive: true, offsetMs: offset, now: now) { lastViewAt = at }
        } catch EnvelopeError.futureDated {
            log("view refused: sealed in the future")
        } catch {}
    }

    private func fetchManifests(now: Date) {
        if let m = try? session.fetchManifests(DeviceManifest.self, now: now) { manifestCache.merge(m, trusted: session.trustedDevices, now: now) }
        // the departure log of the device that holds the lease (a follower only; the holder trusts what it read from GitHub itself): a device that holds the
        // lease later then needs only an increment. A manifest dated far ahead is ignored, or it would block every later one.
        if !holding, let holder = lease.lastKnownLease?.holder, let m = manifests[holder], let log = m.trainLog, m.publishedAt > lastTrainLogMerge, m.publishedAt <= now.addingTimeInterval(86400) {
            lastTrainLogMerge = m.publishedAt
            engine.mergeTrainLog(log, now: now)
        }
        let macs = manifests.compactMap { $0.value.sessions }
        if deviceKind == .mac { engine.source = UnionWatchSource(primary: LocalWatchSource(loader: engine.loader), secondary: ManifestWatchSource(manifests: macs)) }
        else { engine.source = ManifestWatchSource(manifests: macs) }
    }

    // MARK: manifests

    private func publishManifest(now: Date) {
        guard now.timeIntervalSince(lastManifestPublish) >= Self.manifestEvery, lease.state != .standalone else { return }
        lastManifestPublish = now
        try? session.publishManifest(currentManifest(now: now))
    }

    private func currentManifest(now: Date) -> DeviceManifest {
        DeviceManifest(sessions: sessionManifest(), prefs: localPrefs(), publishedAt: now, trainLog: holding ? engine.history.trainLogSnapshot(now: now) : nil)
    }

    /// A new vault epoch (this device installed it, whoever rotated): what the relay holds for this device under the epoch before can no longer be read by anyone, so
    /// seal the device's metadata and manifest again (and, for an owner, the shared preferences it carried over) at once, instead of waiting for the next period.
    private func resealAfterRotation(now: Date) {
        guard lease.state != .standalone, session.keyring.epoch != session.publishedEpoch else { return }
        do {
            try session.resealAfterRotation(manifest: currentManifest(now: now))
            lastManifestPublish = now; lastDevicesFetch = .distantPast; lastManifestFetch = .distantPast
            log("sealed metadata and manifest again under vault epoch \(session.keyring.epoch)")
        } catch { log("sealing again under the new vault epoch failed, retrying: \(Self.loggable(error))") }
    }

    /// Publish now (sessions changed, debounced by the caller).
    public func manifestChanged() { lastManifestPublish = .distantPast }

    // MARK: events (receiver side, 7.3 and 7.6)

    private func fetchEvents(now: Date) {
        guard lease.state != .standalone, now.timeIntervalSince(lastEventsFetch) >= Self.eventsEvery else { return }
        lastEventsFetch = now
        guard let page = try? session.api.events(after: eventsCursor, limit: 100) else { return }
        var awayPass = 0, awayFail = 0
        for stored in page.events {
            eventsCursor = max(eventsCursor, stored.cursor)
            guard !engine.history.wasNotified("delivered:\(stored.id)") else { continue }
            let opened: (event: NoticeEvent, header: EnvelopeHeader)?
            do { opened = try session.openNotice(id: stored.id, envelope: stored.eventEnv) } catch { log("event \(LogSafe.clean(stored.id)) refused: \(Self.loggable(error))"); continue }
            guard let opened else { continue }
            let age = Self.eventAge(createdAtMs: opened.header.createdAt, now: now)
            if age == .future { log("event \(LogSafe.clean(stored.id)) refused: dated in the future"); continue }
            // one event from one sender is applied once, however often the relay lists it
            let seenKey = "event:\(opened.header.senderId):\(stored.id)"
            guard !engine.history.wasNotified(seenKey) else { continue }
            engine.history.markNotified(seenKey, at: now)
            engine.history.markNotified("delivered:\(stored.id)", at: now)
            log("event \(LogSafe.clean(stored.id)) from \(opened.header.senderId) \(opened.event.kind)")
            // age comes from the sealed createdAt, not from the relay's receivedAt (the relay could make an old event look fresh)
            if age == .stale {
                awayPass += opened.event.passCount; awayFail += opened.event.failCount
            } else { delegate?.runtime(self, deliver: opened.event) }
        }
        if awayPass + awayFail > 0 { delegate?.runtime(self, awaySummary: awayPass, fail: awayFail) }
        if page.more { lastEventsFetch = .distantPast }
    }

    // MARK: waits forwarding (5.2)

    /// A `waitboard wait` request file appeared on this device: hand it to the relay so the holder tracks it. Returns whether the relay has it.
    @discardableResult
    public func forward(_ request: WaitRequest) -> Bool { (try? session.forwardWait(request)) != nil }

    public func cancelWait(id: String) { session.cancelWait(id: id) }
}
