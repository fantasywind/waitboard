// The relay loop of the phone: lease client, foreground holder on the TypeScript engine, follower view applying, events, manifest.
// It is the iPhone counterpart of `RelayRuntime` (Mac and agent), which is tied to the Swift engine; this one polls through `HolderEngine`.
// The host calls `tick()` about once a second from ONE serial queue and feeds WebSocket messages to `serverMessage`.
import Foundation
import WaitBoardActivity
import WaitBoardCore
import WaitBoardRelay

public protocol PhoneRuntimeDelegate: AnyObject {
    /// A board is ready to draw (own round or the holder's view).
    func phoneRuntime(_ r: PhoneRuntime, didUpdate board: BoardState, at: Date)
    /// A notification to show now (foreground; already de-duplicated by id).
    func phoneRuntime(_ r: PhoneRuntime, deliver event: NoticeEvent, eventId: String)
    func phoneRuntime(_ r: PhoneRuntime, awaySummary pass: Int, fail: Int)
}

public struct PhoneStatus: Equatable {
    public var state: LeaseState
    public var holder: String?
    public var holderName: String?
    public var holderKind: DeviceKind?
    public var leaseEpoch: UInt64
    public var lastViewAt: Date?
    public var degraded: Bool
}

public final class PhoneRuntime {
    public static let followerViewEvery: TimeInterval = 5
    public static let eventsEvery: TimeInterval = 5
    public static let manifestEvery: TimeInterval = 300

    public let session: RelaySession
    public private(set) var lease: LeaseClient!
    public weak var delegate: PhoneRuntimeDelegate?
    /// The relay says this device was revoked: what the Live Activity remembers must go.
    public var onSelfRevoked: (() -> Void)?
    /// The files of the widget key (relay DESIGN 7.5). With them the runtime keeps the key made for the current vault epoch and published in this device's sealed
    /// metadata; without them (tests, a host with no widget) it does nothing about it.
    public var liveFiles: LiveKeyFiles?
    /// What stays on this device (relay DESIGN 8.5).
    public var prefs = DevicePrefs()
    /// The preferences the owners share: `notifyOn`, "notify me when done" (`markedTargets`: the holder reports a pass for these only to a device whose scope is
    /// `marked`), the extra repos to watch and the rest. The host seeds them before `start` and reports a change the user made with `sharedPrefsChanged`.
    public let sharedPrefs: SharedPrefsSync
    public var shared: SharedPrefs { sharedPrefs.current }
    /// A value that came from another device (or settled after a conflict): the host stores it and redraws. Runs on the queue of `tick`.
    public var onSharedPrefs: (SharedPrefs, Set<SharedPrefs.Field>) -> Void = { _, _ in }
    public var log: (String) -> Void = { _ in }
    /// Text of what was shown, shared with the Notification Service Extension so a push for an already shown event can repeat it.
    public var rendered: RenderedCache?

    private let engine: HolderEngine
    private let board: PhoneBoard
    private let history: History
    private let conditions: () -> DeviceConditions
    private let planner = DeliveryPlanner()
    /// Which Live Activity stage to post next for the user's other iPhones (relay DESIGN 7.5); forgotten with the lease.
    private let liveStages = LiveStagePlanner()
    private let clock: () -> Date

    private var holding = false
    private var polling = false
    private var generation = 0                 // bumped when the lease is lost: a round that finishes later is dropped
    private var warmStart: EngineState?
    private var nextPollAt = Date.distantPast
    private var pollNow = false
    private var eventsCursor: Int64 = 0
    private var lastViewFetch = Date.distantPast, lastEventsFetch = Date.distantPast
    private var lastManifestPublish = Date.distantPast, lastManifestFetch = Date.distantPast, lastDevicesFetch = Date.distantPast
    private var lastViewAt: Date?
    private var viewers = false
    private var rotationDue = false
    private var nextRotationTry = Date.distantPast
    private var manifestCache = ManifestCache()
    private var deviceRecords: [DeviceRecord] = []
    private var holderByEpoch: [UInt64: String] = [:]

    public init(session: RelaySession, engine: HolderEngine, board: PhoneBoard, history: History, leaseClock: LeaseClock = SystemLeaseClock(),
                clock: @escaping () -> Date = { Date() }, conditions: @escaping () -> DeviceConditions) {
        self.session = session; self.engine = engine; self.board = board; self.history = history; self.conditions = conditions; self.clock = clock
        self.sharedPrefs = SharedPrefsSync(session: session)
        let hooks = LeaseHooks(
            conditions: { [unowned self] in self.conditions() },
            didBecomeHolder: { [unowned self] g in self.becameHolder(g) },
            didStopHolding: { [unowned self] r in self.stoppedHolding(r) },
            prepareHandoff: { [unowned self] budget in self.makeHandoff() },
            periodicHandoff: { [unowned self] in _ = self.makeHandoff() },
            demandChanged: { [unowned self] d in self.viewers = d.viewers > 0 || d.waits > 0; if d.viewers > 0 { self.pollNow = self.pollNow || self.lastViewAt.map { self.clock().timeIntervalSince($0) > 5 } ?? true } },
            rotationPending: { [unowned self] in self.rotationDue = true })
        lease = LeaseClient(deviceId: session.deviceId, kind: .ios, api: session.api, clock: leaseClock, hooks: hooks)
        lease.log = { [unowned self] in self.log($0) }
        lease.persistedEpochFloor = { [unowned self] in self.session.receiver.leaseEpochFloor(vaultEpoch: self.session.keyring.epoch) }
        sharedPrefs.log = { [unowned self] in self.log($0) }
        sharedPrefs.onRemote = { [unowned self] s, fields in self.onSharedPrefs(s, fields) }
    }

    /// The user changed a shared preference on this phone (any queue).
    public func sharedPrefsChanged(_ s: SharedPrefs) { sharedPrefs.localChanged(s) }

    // MARK: control

    public func start() { lease.start() }
    public func conditionsChanged() { lease.conditionsChanged() }
    /// Poll now (pull to refresh, the app came to the foreground).
    public func pokePoll() { pollNow = true }
    /// Release the lease with a hand-over (the app goes to the background, quit).
    public func shutdown() { lease.releaseNow(reason: "released") }
    public func stop() { lease.stop(); holding = false; generation += 1 }
    public func manifestChanged() { lastManifestPublish = .distantPast }

    public var unconfirmedRevocations: [(record: DeviceRecord, meta: DeviceMeta?)] {
        let ids = session.unconfirmedRevocations(among: deviceRecords), trusted = session.trustedIgnoringRelayFlags(devices: deviceRecords)
        return deviceRecords.filter { ids.contains($0.deviceId) && $0.revoked == true }.map { ($0, session.openMeta($0, trusted: trusted)) }
    }

    public func confirmRevocation(_ id: String) throws { try session.confirmRevocation(of: id); lastDevicesFetch = .distantPast }

    public var status: PhoneStatus {
        let l = lease.lastKnownLease
        let holder = lease.state == .holder || lease.state == .yielding ? session.deviceId : (l?.state == "HELD" ? l?.holder : nil)
        let record = deviceRecords.first { $0.deviceId == holder }
        return PhoneStatus(state: lease.state, holder: holder, holderName: record.flatMap { session.openMeta($0)?.name }, holderKind: record?.kind, leaseEpoch: lease.leaseEpoch,
                             lastViewAt: lastViewAt, degraded: lease.isDegraded)
    }

    public var devices: [(record: DeviceRecord, meta: DeviceMeta?)] { deviceRecords.map { ($0, session.openMeta($0, trusted: session.trustedDevices)) } }
    public var missedRotation: Bool { session.missedRotation }

    public struct VaultLine: Equatable { public var epoch: UInt32; public var issuer: String?; public var code: String }
    public var vault: VaultLine {
        let name = session.keyring.issuer.flatMap { id in deviceRecords.first { $0.deviceId == id } }.flatMap { session.openMeta($0)?.name }
        let hex = session.vaultDigest.map { Hex.encode($0.prefix(4)) } ?? "--------"
        return VaultLine(epoch: session.keyring.epoch, issuer: name, code: "\(hex.prefix(4))-\(hex.suffix(4))")
    }

    // MARK: WebSocket

    public func serverMessage(_ m: [String: Any]) {
        switch m["t"] as? String {
        case "offer": lease.handle(.offer)
        case "yield": lease.handle(.yield(successor: m["successor"] as? String))
        case "lease": if let d = try? JSONSerialization.data(withJSONObject: m["lease"] ?? [:]), let l = try? JSONDecoder().decode(LeaseInfo.self, from: d) { lease.handle(.lease(l)) }
        case "demand": lease.handle(.demand(Demand(viewers: m["viewers"] as? Int ?? 0, waits: m["waits"] as? Int ?? 0)))
        case "view", "viewAlive": lastViewFetch = .distantPast
        case "event": lastEventsFetch = .distantPast
        case "devices", "vault": lastDevicesFetch = .distantPast
        case "prefs": sharedPrefs.hint()
        case "rotationPending": rotationDue = true
        case "hello": if m["pendingRotation"] as? Bool == true { rotationDue = true }
        case "revoked": lease.handle(.revoked); onSelfRevoked?()
        default: break
        }
    }

    // MARK: the loop

    public func tick() {
        let now = clock()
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

    /// A device left and the relay waits for an owner to rotate the vault key (2.7). The phone is an owner when the approving Mac made it one; the relay takes the
    /// first rotation and answers `409 vault_conflict` to the rest. Only for a device that proves it left with a signed declaration.
    private func completeRotation(now: Date) {
        guard rotationDue, now >= nextRotationTry, session.config.role == .owner else { return }
        nextRotationTry = now.addingTimeInterval(15)
        do {
            let did = try session.completePendingRotation()
            rotationDue = false; lastDevicesFetch = .distantPast
            log(did ? "vault rotated to epoch \(session.keyring.epoch) after a device left" : "no vault rotation made")
        } catch { log("vault rotation failed, retrying: \(LogSafe.clean("\(error)"))") }
    }

    private func refreshDevices(now: Date) {
        guard now.timeIntervalSince(lastDevicesFetch) >= 30 else { return }
        lastDevicesFetch = now
        guard let list = try? session.api.devices() else { return }
        deviceRecords = list.devices
        try? session.updateTrust(list.devices)
        if session.ownMeta == nil, let me = list.devices.first(where: { $0.deviceId == session.deviceId }), let m = session.openMeta(me) { try? session.rememberMeta(m) }
        if list.vaultEpoch > session.keyring.epoch { try? session.refreshVaultKey() }
        // the widget key: made again after a rotation, published to the holders inside this device's sealed metadata (retried here until it went through)
        if let files = liveFiles, let key = try? session.ensureLiveKey(files: files) {
            do { try session.publishLiveKey(key, records: list.devices) } catch { log("widget key not published, retrying: \(LogSafe.clean("\(error)"))") }
        }
    }

    // MARK: holder

    private func becameHolder(_ g: LeaseGrant) {
        holding = true; generation += 1
        session.resetViewState()
        warmStart = nil
        liveStages.reset()
        if let ref = g.handoff {
            if case .state(let st, _) = session.downloadHandoff(EngineState.self, ref: ref, expectedSender: holderByEpoch[ref.leaseEpoch], ownLeaseEpoch: g.epoch) {
                warmStart = st
                liveStages.restore(handoff: st.liveSummary)
                log("hand-over: warm start from epoch \(ref.leaseEpoch) (\(ref.size) bytes)")
            } else { log("hand-over: previous state unusable, cold start") }
        } else { log("hand-over: none, cold start") }
        pollNow = true; nextPollAt = .distantPast
    }

    private func stoppedHolding(_ r: StopReason) {
        log("lease lost: \(r.rawValue)")
        holding = false; generation += 1
        liveStages.reset()
        engine.reset()
    }

    /// Called by the lease client while releasing: the export is a short round trip on the engine queue, so wait for it for a bounded time.
    private func makeHandoff() -> String? {
        guard holding else { return nil }
        let box = HandoffBox()
        let e = engine
        Task { box.set(await e.exportState()) }
        guard var state = box.wait(seconds: 2) else { return nil }
        // the activity planner of this device, not the one inside the engine, is the one that posted the stages
        state.liveSummary = liveStages.handoff
        return try? session.uploadHandoff(state, leaseEpoch: lease.leaseEpoch)
    }

    private func holderStep(now: Date) {
        if lease.mayRequestGitHub, now.timeIntervalSince(lastManifestFetch) >= 60 { lastManifestFetch = now; fetchManifests(now: now) }      // the holder keeps reading the manifests too
        guard lease.mayRequestGitHub, !polling, now >= nextPollAt || pollNow else { return }
        pollNow = false; polling = true
        let gen = generation, warm = warmStart
        warmStart = nil
        var roundPrefs = Prefs(); shared.apply(to: &roundPrefs)
        let inputs = RoundInputs(prefs: roundPrefs, manifest: ManifestMerge.union(manifests.values.compactMap { $0.sessions }, now: now), waiters: [], demand: viewers)
        let engine = self.engine
        Task { [weak self] in
            let result: Result<PhoneRound, Error>
            do { result = .success(try await engine.round(now: now, inputs: inputs, warmStart: warm)) } catch { result = .failure(error) }
            self?.queue.async { self?.finished(result, generation: gen, at: now) }
        }
    }

    /// The host's serial queue; set by the owner before `start`.
    public var queue: DispatchQueue = .main

    private func finished(_ result: Result<PhoneRound, Error>, generation gen: Int, at now: Date) {
        polling = false
        guard gen == generation, holding else { return }       // the lease changed hands meanwhile: nothing from this round is published
        switch result {
        case .failure(let e):
            log("round failed: \(LogSafe.clean("\(e)"))")
            nextPollAt = now.addingTimeInterval(30)
        case .success(let round):
            nextPollAt = now.addingTimeInterval(round.nextInterval)
            if lease.mayRequestGitHub { _ = try? session.publishView(round.view, leaseEpoch: lease.leaseEpoch, polledAt: now) }
            lastViewAt = now
            board.apply(round.view, manifests: manifests.values.compactMap { $0.sessions }, now: now)
            let current = board.board(now: now)
            delegate?.phoneRuntime(self, didUpdate: current, at: now)
            plan(round.events, board: current, now: now)
        }
    }

    // MARK: events, holder side (7.2, 7.4)

    private func plan(_ events: [NoticeEvent], board current: BoardState, now: Date) {
        let me = session.deviceId
        var devices: [PlannerDevice] = []
        for r in deviceRecords where r.revoked != true && session.trustedDevices.contains(r.deviceId) {
            let human = !r.kind.isAgent
            devices.append(PlannerDevice(id: r.deviceId, isHuman: human, prefs: r.deviceId == me ? prefs : (manifests[r.deviceId]?.prefs ?? DevicePrefs()),
                                         userActive: r.deviceId == me && conditions().userActive, isPhone: r.kind == .ios))
        }
        let planned = planner.plan(events: events, devices: devices, notifyOn: shared.notifyOn, markedTargets: Set(shared.markedTargets), now: now)
        var posts: [EventPost] = []
        for p in planned {
            guard let post = try? session.makeEvent(p.event, collapseId: p.event.id, dedupeKeys: p.event.dedupeKeys.isEmpty ? [p.event.id] : p.event.dedupeKeys,
                                                    targets: p.targets, leaseEpoch: lease.leaseEpoch) else { continue }
            posts.append(post)
            if p.targets.contains(me) { deliverLocally(p.event, eventId: post.id) }
        }
        // Live Activity stages for the user's other iPhones; this phone draws its own activity, so it is never a target. The clear `live` field only tells the
        // relay which push token to use. The card is sealed for each phone under that phone's own widget key, one post per phone; a phone with no key in its
        // metadata (an older build) is not a target.
        let liveBefore = liveStages.track
        var liveSent = false
        var liveKeys: [String: Data] = [:]
        for r in deviceRecords where r.kind == .ios && r.revoked != true && session.trustedDevices.contains(r.deviceId) { liveKeys[r.deviceId] = session.openMeta(r)?.liveKeyBytes }
        let targets = LiveStagePlanner.targets(devices: devices.filter { !$0.isPhone || liveKeys[$0.id] != nil }, holderId: me, now: now)
        if targets.isEmpty { /* nobody to draw it, or the device list is not loaded yet: the memory stays, so a hand-over is not undone by a gap */ }
        else {
            // a phone that was never sent this activity's start (it joined, or published its key, while it ran) is sent a start, also when nothing else is planned
            let deliveries = liveStages.deliveries(step: liveStages.plan(board: current, now: now), targets: targets)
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
        guard !history.wasNotified(key) else { return }
        history.markNotified(key, at: clock())
        rendered?.write(PushContent.make(event: e, eventId: eventId), now: clock())
        delegate?.phoneRuntime(self, deliver: e, eventId: eventId)
    }

    // MARK: follower

    private var manifests: [String: DeviceManifest] { manifestCache.items }

    private func followerStep(now: Date) {
        guard lease.state == .follower || lease.state == .degraded || lease.state == .acquiring else { return }
        if now.timeIntervalSince(lastViewFetch) >= Self.followerViewEvery { lastViewFetch = now; fetchView(now: now) }
        if now.timeIntervalSince(lastManifestFetch) >= 60 { lastManifestFetch = now; fetchManifests(now: now) }
    }

    private func fetchView(now: Date) {
        guard let latest = try? session.api.latestView() else { return }
        let data = Base64URL.decode(latest.viewEnv) ?? Data()
        let offset = session.api.clockOffsetMs
        do {
            if let r = try session.acceptView(EngineView.self, data: data, receivedAt: latest.receivedAt, holder: lease.lastKnownLease?.holder, now: now) {
                let at = ViewFreshness.updatedAt(sealedAtMs: r.header.createdAt, receivedAtMs: latest.receivedAt, alive: false, offsetMs: offset, now: now) ?? .distantPast
                board.apply(r.view, manifests: manifests.values.compactMap { $0.sessions }, now: now)
                lastViewAt = at
                delegate?.phoneRuntime(self, didUpdate: board.board(now: now), at: at)
            }
        } catch EnvelopeError.staleSequence {
            if let sealed = session.sealedTime(ofView: data, holder: lease.lastKnownLease?.holder, now: now),
               let at = ViewFreshness.updatedAt(sealedAtMs: sealed, receivedAtMs: latest.receivedAt, alive: true, offsetMs: offset, now: now) { lastViewAt = at }
        } catch EnvelopeError.futureDated { log("view refused: sealed in the future") } catch {}
    }

    private func fetchManifests(now: Date) {
        if let m = try? session.fetchManifests(DeviceManifest.self, now: now) { manifestCache.merge(m, trusted: session.trustedDevices, now: now) }
    }

    // MARK: manifest

    private func publishManifest(now: Date) {
        guard now.timeIntervalSince(lastManifestPublish) >= Self.manifestEvery, lease.state != .standalone else { return }
        lastManifestPublish = now
        try? session.publishManifest(DeviceManifest(sessions: nil, prefs: prefs, publishedAt: now))
    }

    private func resealAfterRotation(now: Date) {
        guard lease.state != .standalone, session.keyring.epoch != session.publishedEpoch else { return }
        do {
            try session.resealAfterRotation(manifest: DeviceManifest(sessions: nil, prefs: prefs, publishedAt: now))
            lastManifestPublish = now; lastDevicesFetch = .distantPast; lastManifestFetch = .distantPast
        } catch { log("sealing again under the new vault epoch failed, retrying: \(LogSafe.clean("\(error)"))") }
    }

    // MARK: events, receiver side (7.3)

    private func fetchEvents(now: Date) {
        guard lease.state != .standalone, now.timeIntervalSince(lastEventsFetch) >= Self.eventsEvery else { return }
        lastEventsFetch = now
        guard let page = try? session.api.events(after: eventsCursor, limit: 100) else { return }
        var awayPass = 0, awayFail = 0
        for stored in page.events {
            eventsCursor = max(eventsCursor, stored.cursor)
            guard !history.wasNotified("delivered:\(stored.id)") else { continue }
            guard let opened = try? session.openNotice(id: stored.id, envelope: stored.eventEnv) else { continue }
            let age = RelayRuntime.eventAge(createdAtMs: opened.header.createdAt, now: now)
            if age == .future { continue }
            let seenKey = "event:\(opened.header.senderId):\(stored.id)"
            guard !history.wasNotified(seenKey) else { continue }
            history.markNotified(seenKey, at: now)
            history.markNotified("delivered:\(stored.id)", at: now)
            if age == .stale { awayPass += opened.event.passCount; awayFail += opened.event.failCount }
            else {
                rendered?.write(PushContent.make(event: opened.event, eventId: stored.id), now: now)
                delegate?.phoneRuntime(self, deliver: opened.event, eventId: stored.id)
            }
        }
        if awayPass + awayFail > 0 { delegate?.phoneRuntime(self, awaySummary: awayPass, fail: awayFail) }
        if page.more { lastEventsFetch = .distantPast }
    }
}

private final class HandoffBox {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var value: EngineState?
    func set(_ v: EngineState?) { lock.lock(); value = v; lock.unlock(); sem.signal() }
    func wait(seconds: Double) -> EngineState? {
        _ = sem.wait(timeout: .now() + seconds)
        lock.lock(); defer { lock.unlock() }; return value
    }
}
