// An in-process relay for the lease client tests: the state machine of DESIGN 4.3 with a fake clock, per-device reachability and a fake GitHub that logs who asked.
import Foundation
@testable import WaitBoardRelay

final class FakeClock: LeaseClock {
    private let base = ContinuousClock.now
    private(set) var elapsed: Duration = .zero
    var now: ContinuousClock.Instant { base + elapsed }
    var serverMs: Int64 { 1_800_000_000_000 + Int64(elapsed / .milliseconds(1)) }
    func advance(_ d: Duration) { elapsed += d }
}

/// What the fake GitHub saw: one entry per request, with the device and the (fake) time.
struct GitHubLog {
    var entries: [(device: String, at: Int64)] = []
    mutating func record(_ device: String, at: Int64) { entries.append((device, at)) }
    func devices(in range: ClosedRange<Int64>) -> Set<String> { Set(entries.filter { range.contains($0.at) }.map(\.device)) }
    func last(of device: String) -> Int64? { entries.last { $0.device == device }?.at }
    /// Two different devices asking less than `gap` ms apart, outside the allowed set.
    func overlaps(gap: Int64, allowing: Set<String> = []) -> Bool {
        let e = entries.filter { !allowing.contains($0.device) }
        for (i, a) in e.enumerated() { for b in e.dropFirst(i + 1) where a.device != b.device && abs(a.at - b.at) < gap { return true } }
        return false
    }
}

final class FakeRelay {
    struct Dev {
        var kind: DeviceKind
        var eligible = false, score = 0, viewing = false, hasSocket = true
        var tier: DeviceTier { kind.tier }
        var statusAt: Int64 = -1_000_000
        var skipUntil: Int64 = 0
        var debounceUntil: Int64 = 0
        var revoked = false
        var signPub: Data?
        var wasEligible = false
        var releasedIneligible = false
    }
    struct Lease { var state = "FREE"; var holder: String?; var epoch: UInt64 = 0; var grantedAt: Int64 = 0; var expiresAt: Int64 = 0
        var successor: String?; var handoffDeadline: Int64 = 0; var offeredTo: String?; var offerExpires: Int64 = 0; var freedAt: Int64 = 0; var lastReason = "" }

    let clock: FakeClock
    var devices: [String: Dev] = [:]
    var lease = Lease()
    var github = GitHubLog()
    var unreachable: Set<String> = []
    var allDown = false
    var restarts = 0
    var pendingOffers: Set<String> = []
    var messages: [String: (LeaseServerMessage) -> Void] = [:]    // sockets
    var viewLatest: (epoch: UInt64, seq: UInt64, receivedAt: Int64, env: String?)?
    var handoffs: [String: Data] = [:], pendingHandoffs: [String: UInt64] = [:]
    var latestHandoff: HandoffRef?
    var storedWaits: [StoredWait] = []
    var manifestEnvs: [String: String] = [:]
    var prefs: (version: Int, env: String)?
    /// Runs once, just before the next shared preferences write is checked: another device writes in between.
    var beforePutPrefs: (() -> Void)?
    var prefsReads = 0
    var events: [StoredEvent] = []
    /// The size of every `postEvents` call (the real relay takes at most 50 per post).
    var postSizes: [Int] = []
    var viewsDelivered: [(epoch: UInt64, seq: UInt64)] = []
    var cloudEnabled = false, cloudStartedAt: Int64?
    var onCloudStart: (() -> Void)?
    var vaultEpoch: UInt32 = 1
    var vaultReply: VaultWrapReply?
    var vaultReplies: [UInt32: VaultWrapReply] = [:]
    var deviceList: [DeviceRecord] = []
    var rotations: [VaultRotation] = []
    var rotationConflict = false
    /// Relay clock minus the device clock, as a device would have measured it.
    var clockOffsetMs: Int64 = 0

    static let ttl: Int64 = 45_000
    init(clock: FakeClock) { self.clock = clock }
    var now: Int64 { clock.serverMs }

    // MARK: helpers
    private func fresh(_ d: Dev) -> Bool { now - d.statusAt <= 40_000 }
    private func rank(_ id: String) -> (Int, Int, String) { let d = devices[id]!; return (d.tier == .human ? 1 : 0, d.score, id) }
    func best(excluding: Set<String> = []) -> String? {
        let c = devices.filter { $0.value.eligible && !$0.value.revoked && fresh($0.value) && $0.value.skipUntil <= now && now >= $0.value.debounceUntil && !excluding.contains($0.key) }.keys
        return c.max { a, b in let x = rank(a), y = rank(b); return x.0 != y.0 ? x.0 < y.0 : x.1 != y.1 ? x.1 < y.1 : x.2 > y.2 }
    }
    private func fail(_ status: Int, _ code: String) -> RelayAPIError { .http(status: status, code: code, message: code, retryAfterMs: nil) }

    // MARK: time
    /// Expiry, offer timeouts, handoff deadlines and the cloud agent; call after every clock advance.
    func processTime() {
        if (lease.state == "HELD" || lease.state == "HANDOFF"), now >= lease.expiresAt { free("expired") }
        if lease.state == "HANDOFF", now >= lease.handoffDeadline { lease.state = "HELD"; lease.successor = nil }
        if lease.state == "FREE", let o = lease.offeredTo, now >= lease.offerExpires { devices[o]?.skipUntil = now + 60_000; lease.offeredTo = nil }
        election()
    }

    func free(_ reason: String, bump: Bool = false) {
        lease.state = "FREE"; lease.holder = nil; lease.successor = nil; lease.lastReason = reason; lease.freedAt = now
        if bump { lease.epoch += 1 }
        lease.offeredTo = nil
        election()
    }

    func election() {
        guard lease.state == "FREE" else { return }
        if lease.offeredTo == nil, let b = best() {
            lease.offeredTo = b
            let d = devices[b]!
            lease.offerExpires = now + (d.tier == .agent && !d.hasSocket ? 20_000 : 10_000)
            if d.hasSocket { messages[b]?(.offer) } else { pendingOffers.insert(b) }
            return
        }
        // cloud agent: lease FREE for 5 s, nobody eligible, cloud enabled
        if cloudEnabled, cloudStartedAt == nil, best() == nil, now - lease.freedAt >= 5_000 { cloudStartedAt = now; onCloudStart?() }
    }

    private func maybeChallenge() {
        guard lease.state == "HELD", let h = lease.holder, let hd = devices[h], let c = best(excluding: [h]), let cd = devices[c] else { return }
        let held = now - lease.grantedAt
        let humanOverAgent = hd.tier == .agent && cd.tier == .human
        let margin = hd.kind == .agentCF && cd.kind == .agentVM ? 0 : 25
        let better = cd.tier == hd.tier && cd.score >= hd.score + margin && held >= 120_000
        guard humanOverAgent || better else { return }
        lease.state = "HANDOFF"; lease.successor = c; lease.handoffDeadline = now + 20_000
        messages[h]?(.yield(successor: c))
    }

    // MARK: API calls
    func api(for id: String) -> FakeRelayAPI { FakeRelayAPI(server: self, id: id) }

    func call<T>(_ id: String, _ body: () throws -> T) throws -> T {
        if allDown || unreachable.contains(id) { throw RelayAPIError.unreachable("network") }
        guard let d = devices[id] else { throw fail(401, "unknown_device") }
        if d.revoked { throw fail(401, "revoked") }
        processTime()
        return try body()
    }

    func updateStatus(_ id: String, _ s: StatusBody) {
        var d = devices[id]!
        let wasEl = d.eligible
        d.eligible = s.eligible; d.score = s.score; d.viewing = s.viewing; d.statusAt = now
        if s.eligible && !wasEl && d.releasedIneligible { d.debounceUntil = now + 10_000; d.releasedIneligible = false }
        devices[id] = d
        if lease.state == "HELD", lease.holder == id, !s.eligible { d.releasedIneligible = true; devices[id] = d; free("ineligible"); return }
        if lease.state == "HANDOFF", lease.successor == id, !s.eligible { lease.state = "HELD"; lease.successor = nil }
        maybeChallenge()
        election()
    }

    func demand() -> Demand { Demand(viewers: devices.values.filter { $0.viewing && fresh($0) }.count, waits: 0) }
    func leaseInfo() -> LeaseInfo { LeaseInfo(state: lease.state, holder: lease.holder, epoch: lease.epoch, heldForMs: lease.holder == nil ? nil : now - lease.grantedAt) }

    func revoke(_ id: String) {
        devices[id]?.revoked = true
        if lease.holder == id { free("revoked", bump: true) }
        messages[id]?(.revoked)
    }

    /// The Node/DO restart: sockets close, everything persisted stays.
    func restart() { restarts += 1; messages = [:] }
}

final class FakeRelayAPI: RelayAPI {
    let server: FakeRelay, id: String
    init(server: FakeRelay, id: String) { self.server = server; self.id = id }
    private func fail(_ status: Int, _ code: String) -> RelayAPIError { .http(status: status, code: code, message: code, retryAfterMs: nil) }

    var clockOffsetMs: Int64 { server.clockOffsetMs }

    func info() throws -> RelayInfo { RelayInfo(protocols: [1], relayVersion: "fake", initialized: true, relayId: nil, features: nil) }

    func postStatus(_ s: StatusBody) throws -> StatusReply {
        try server.call(id) {
            server.updateStatus(id, s)
            let offer = server.pendingOffers.remove(id) != nil || server.lease.offeredTo == id
            return StatusReply(lease: server.leaseInfo(), offer: offer, demand: server.demand(), waitsCursor: nil, eventsCursor: nil, viewSeq: nil, vaultEpoch: server.vaultEpoch)
        }
    }

    func acquire() throws -> AcquireReply {
        try server.call(id) {
            let l = server.lease
            if l.state != "FREE" { throw fail(409, "lease_held") }
            let d = server.devices[id]!
            guard d.eligible, server.now - d.statusAt <= 40_000, server.now >= d.debounceUntil, l.offeredTo == id || server.best() == id else { throw fail(409, "not_best") }
            server.lease.state = "HELD"; server.lease.holder = id; server.lease.epoch += 1; server.lease.grantedAt = server.now
            server.lease.expiresAt = server.now + FakeRelay.ttl; server.lease.offeredTo = nil; server.lease.successor = nil
            return AcquireReply(epoch: server.lease.epoch, ttlMs: Int(FakeRelay.ttl), handoff: server.latestHandoff)
        }
    }

    func renew(epoch: UInt64, status: StatusBody) throws -> RenewReply {
        try server.call(id) {
            guard server.lease.holder == id, server.lease.epoch == epoch, server.now < server.lease.expiresAt, server.lease.state != "FREE" else { throw fail(409, "lease_lost") }
            server.updateStatus(id, status)
            guard server.lease.holder == id else { return RenewReply(ttlMs: 0, yield: false, demand: server.demand(), waitsCursor: nil) }
            server.lease.expiresAt = server.now + FakeRelay.ttl
            return RenewReply(ttlMs: Int(FakeRelay.ttl), yield: server.lease.state == "HANDOFF", demand: server.demand(), waitsCursor: nil)
        }
    }

    func release(epoch: UInt64, reason: String, handoffBlobId: String?) throws {
        try server.call(id) {
            guard server.lease.holder == id, server.lease.epoch == epoch else { throw fail(409, "lease_lost") }
            let successor = server.lease.state == "HANDOFF" ? server.lease.successor : nil
            if reason != "yield" { server.devices[id]?.releasedIneligible = true }
            server.free(reason)
            if let s = successor { server.lease.offeredTo = s; server.lease.offerExpires = server.now + 10_000; server.messages[s]?(.offer) }
        }
    }

    private func checkHolder(_ epoch: UInt64) throws {
        guard server.lease.holder == id, server.lease.state != "FREE", server.now < server.lease.expiresAt else { throw fail(409, "stale_epoch") }
        guard server.lease.epoch == epoch else { throw fail(409, "stale_epoch") }
    }

    func postView(_ v: ViewPost) throws {
        try server.call(id) {
            try checkHolder(v.leaseEpoch)
            if let l = server.viewLatest, l.epoch == v.leaseEpoch, v.seq <= l.seq { throw fail(409, "stale_seq") }
            server.viewLatest = (v.leaseEpoch, v.seq, server.now, v.viewEnv ?? server.viewLatest?.env)
            server.viewsDelivered.append((v.leaseEpoch, v.seq))
        }
    }
    func latestView() throws -> LatestView? {
        try server.call(id) { server.viewLatest.flatMap { l in l.env.map { LatestView(leaseEpoch: l.epoch, seq: l.seq, receivedAt: l.receivedAt, viewEnv: $0) } } }
    }
    func createHandoff(leaseEpoch: UInt64, size: Int, chunks: Int) throws -> String {
        try server.call(id) { try checkHolder(leaseEpoch); let b = Base32.encode(Data((0..<16).map { _ in UInt8.random(in: 0...255) })); server.pendingHandoffs[b] = leaseEpoch; server.handoffs[b] = Data(); return b }
    }
    func putHandoffChunk(blobId: String, index: Int, data: Data) throws { try server.call(id) { server.handoffs[blobId, default: Data()].append(data) } }
    func commitHandoff(blobId: String, sha256: String) throws {
        try server.call(id) { server.latestHandoff = HandoffRef(blobId: blobId, size: server.handoffs[blobId]?.count ?? 0, leaseEpoch: server.pendingHandoffs[blobId] ?? 0) }
    }
    func getHandoff(blobId: String) throws -> Data { try server.call(id) { guard let d = server.handoffs[blobId] else { throw fail(404, "not_found") }; return d } }
    func postEvents(leaseEpoch: UInt64, events: [EventPost]) throws -> Int64 {
        try server.call(id) {
            try checkHolder(leaseEpoch)
            server.postSizes.append(events.count)
            if events.count > 50 { throw fail(400, "bad_request") }
            for e in events { server.events.append(StoredEvent(cursor: Int64(server.events.count + 1), id: e.id, collapseId: e.collapseId, receivedAt: server.now, eventEnv: e.eventEnv)) }
            return Int64(server.events.count)
        }
    }
    func events(after cursor: Int64, limit: Int) throws -> (events: [StoredEvent], more: Bool) { try server.call(id) { (server.events.filter { $0.cursor > cursor }, false) } }
    func putManifest(_ envelope: Data) throws { server.manifestEnvs[id] = Base64URL.encode(envelope) }
    func manifests() throws -> [StoredManifest] { server.manifestEnvs.map { StoredManifest(deviceId: $0.key, receivedAt: Int64(Date().timeIntervalSince1970 * 1000), manifestEnv: $0.value) } }
    func putMeta(_ metaEnv: String) throws {
        guard let i = server.deviceList.firstIndex(where: { $0.deviceId == id }) else { throw fail(404, "not_found") }
        server.deviceList[i].metaEnv = metaEnv
    }
    func sharedPrefs() throws -> (version: Int, prefsEnv: String)? { server.prefsReads += 1; return server.prefs.map { ($0.version, $0.env) } }
    func putSharedPrefs(_ envelope: Data, ifMatch version: Int) throws -> Int {
        if let hook = server.beforePutPrefs { server.beforePutPrefs = nil; hook() }
        guard (server.prefs?.version ?? 0) == version else { throw fail(409, "version_conflict") }
        server.prefs = (version + 1, Base64URL.encode(envelope))
        return version + 1
    }
    func postWait(id: String, expiresAt: Int64, waitEnv: String) throws -> Int64 { 1 }
    func deleteWait(id: String) throws {}
    func waits(after cursor: Int64) throws -> [StoredWait] { server.storedWaits.filter { $0.cursor > cursor } }
    func devices() throws -> (vaultEpoch: UInt32, devices: [DeviceRecord]) { (server.vaultEpoch, server.deviceList) }
    func rotateVault(_ rotation: VaultRotation) throws {
        if server.rotationConflict { throw fail(409, "vault_conflict") }
        server.rotations.append(rotation); server.vaultEpoch = rotation.epoch
    }
    func vaultWrap(epoch: UInt32?) throws -> VaultWrapReply { guard let r = server.vaultReplies[epoch ?? server.vaultEpoch] ?? server.vaultReply else { throw fail(404, "not_found") }; return r }
}

/// A device in a test world: conditions it can change, a lease client, and a polling loop against the fake GitHub.
final class TestDevice {
    let id: String
    let kind: DeviceKind
    var conditions = DeviceConditions()
    let client: LeaseClient
    var holding = false
    var grants: [LeaseGrant] = []
    var stops: [StopReason] = []
    var handoffUploads = 0
    var degraded = false
    var localDemand = false
    unowned let world: TestWorld

    init(world: TestWorld, kind: DeviceKind, hasSocket: Bool = true, conditions: DeviceConditions? = nil) {
        self.world = world; self.kind = kind
        id = Base32.encode(Data((0..<16).map { _ in UInt8.random(in: 0...255) }))
        self.conditions = conditions ?? (kind.isAgent ? .agent : DeviceConditions(userActive: true, viewing: false, canRunInBackground: kind == .mac))
        world.server.devices[id] = FakeRelay.Dev(kind: kind, hasSocket: hasSocket)
        var hooksRef: TestDevice?
        client = LeaseClient(deviceId: id, kind: kind, api: world.server.api(for: id), clock: world.clock, hooks: LeaseHooks(
            conditions: { hooksRef?.conditions ?? DeviceConditions() },
            didBecomeHolder: { hooksRef?.holding = true; hooksRef?.grants.append($0) },
            didStopHolding: { hooksRef?.holding = false; hooksRef?.stops.append($0) },
            prepareHandoff: { _ in hooksRef?.handoffUploads += 1; return nil },
            degradedChanged: { hooksRef?.degraded = $0 }))
        hooksRef = self
        if hasSocket { world.server.messages[id] = { [weak self] m in self?.client.handle(m) } }
        client.start()
    }

    /// One poll round against the fake GitHub if the fence allows (what Engine does before each request batch).
    func pollGitHub() {
        let allowed = client.mayRequestGitHub || (degraded && localDemand)
        if allowed { world.server.github.record(id, at: world.server.now) }
    }
}

final class TestWorld {
    let clock = FakeClock()
    lazy var server = FakeRelay(clock: clock)
    var devices: [TestDevice] = []

    @discardableResult
    func add(_ kind: DeviceKind, hasSocket: Bool? = nil, conditions: DeviceConditions? = nil) -> TestDevice {
        let d = TestDevice(world: self, kind: kind, hasSocket: hasSocket ?? !kind.isAgent, conditions: conditions)
        devices.append(d)
        return d
    }

    /// Advance in 1 s steps: relay time, then every device's tick, then every holder polls GitHub.
    func run(_ seconds: Int, poll: Bool = true) {
        for _ in 0..<seconds {
            clock.advance(.seconds(1))
            server.processTime()
            for d in devices { d.client.tick() }
            if poll { for d in devices { d.pollGitHub() } }
        }
    }
}
