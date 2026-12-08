// What a device with a vault key can do with the relay: seal and open objects, publish views and handoffs, send events, forward waits (DESIGN 3, 5, 6, 7).
// The payload types belong to Core (EngineView, EngineState, NoticeEvent); this layer is generic over them.
import Foundation
import Crypto
import WaitBoardActivity
import WaitBoardCore

public struct RelayConfig: Codable, Equatable {
    public var relayURL: String
    public var relayId: String
    public var deviceId: String
    public var kind: DeviceKind
    public var role: DeviceRole
    public init(relayURL: String, relayId: String, deviceId: String, kind: DeviceKind, role: DeviceRole) {
        self.relayURL = relayURL; self.relayId = relayId; self.deviceId = deviceId; self.kind = kind; self.role = role
    }
}

public enum RelayObjectId {
    public static let view = "view"
    public static let sharedPrefs = "sharedPrefs"
    public static func handoff(_ blobId: String) -> String { "handoff/\(blobId)" }
    public static func manifest(_ deviceId: String) -> String { "manifest/\(deviceId)" }
    public static func wait(_ id: String) -> String { "wait/\(id)" }
    public static func device(_ id: String) -> String { "deviceMeta/\(id)" }
    public static func status(_ id: String) -> String { "deviceStatus/\(id)" }
    /// An event is stored under its event id.
    public static func event(_ id: String) -> String { id }
}

/// How old a view is, from what the holder sealed and not only from what the relay says (DESIGN 4.8, 5.4). Every number here is chosen by the relay or by a
/// device it may impersonate, so none of it can overflow, move the clock more than the tolerated skew, or reach before 2020 or past a year ahead.
public enum ViewFreshness {
    public static let futureTolerance: TimeInterval = RelayRuntime.eventClockSkew
    /// How long an envelope still vouches for the "nothing changed" posts that follow it: the holder's keep-alive period plus a poll.
    public static let aliveGrace: TimeInterval = RelaySession.keepaliveEvery + 30
    static let earliestMs: Int64 = 1_577_836_800_000          // 2020-01-01
    static let farFutureMs: Int64 = 365 * 86_400 * 1000

    /// What the relay may move a time by, in total: the offset a holder applies when it seals a time and the one a follower applies when it reads it are both
    /// the relay's claim, so together they must not exceed the skew the relay itself is allowed (4.8).
    public static let holderOffsetBudgetMs: Int64 = 60_000
    public static let followerOffsetBudgetMs: Int64 = 60_000
    static var budgetsFit: Bool { holderOffsetBudgetMs + followerOffsetBudgetMs <= Int64(futureTolerance * 1000) }

    private static func limited(_ offsetMs: Int64, to budget: Int64) -> Int64 {
        assert(budgetsFit, "the offset budgets must add up to at most the future tolerance")
        return max(-budget, min(budget, offsetMs))
    }
    /// The relay-reported offset as a follower may use it when it reads a sealed time or shows one.
    public static func clamp(offsetMs: Int64) -> Int64 { limited(offsetMs, to: followerOffsetBudgetMs) }
    /// The relay-reported offset as a holder may use it when it seals a time.
    public static func clampForSealing(offsetMs: Int64) -> Int64 { limited(offsetMs, to: holderOffsetBudgetMs) }

    /// A time a relay or sender may claim: after 2020 and at most a year ahead of this device's clock.
    public static func plausible(ms: Int64, now: Date) -> Bool {
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let (limit, o) = nowMs.addingReportingOverflow(farFutureMs)
        return !o && ms >= earliestMs && ms <= limit
    }

    /// Sealed ahead of the relay's clock by more than the tolerated skew, or not a plausible time at all (both count as refusable). `offsetMs` is relay time minus local time.
    public static func isFuture(createdAtMs: Int64, now: Date, offsetMs: Int64) -> Bool {
        guard plausible(ms: createdAtMs, now: now) else { return true }
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let (relayNow, o1) = nowMs.addingReportingOverflow(clamp(offsetMs: offsetMs))
        let (ahead, o2) = createdAtMs.subtractingReportingOverflow(relayNow)
        return o1 || o2 || ahead > Int64(futureTolerance * 1000)
    }

    /// The time to show as "last updated", on the local clock: the older of the relay's `receivedAt` and what the holder sealed, never later than the sealed time
    /// (plus the grace after a bare "nothing changed" post, `alive`) and never later than `now`. A relay that goes on posting `viewAlive` for a holder that is gone
    /// cannot keep the view fresh for longer than the grace. Nil when a value is implausible or the arithmetic would overflow: the caller keeps what it had.
    public static func updatedAt(sealedAtMs: Int64, receivedAtMs: Int64, alive: Bool, offsetMs: Int64, now: Date = Date()) -> Date? {
        guard plausible(ms: sealedAtMs, now: now), plausible(ms: receivedAtMs, now: now) else { return nil }
        let (ceiling, o1) = sealedAtMs.addingReportingOverflow(alive ? Int64(aliveGrace * 1000) : 0)
        let (shown, o2) = min(ceiling, receivedAtMs).subtractingReportingOverflow(clamp(offsetMs: offsetMs))
        guard !o1, !o2 else { return nil }
        let date = Date(timeIntervalSince1970: Double(min(shown, ceiling)) / 1000)
        return min(date, now)
    }
}

/// What an event seals: the devices it is meant for (empty: everyone) next to the event itself. The relay routes by the clear `targets` of the post, but a
/// device only acts on the sealed ones.
public struct EventPayload<T: Codable>: Codable {
    public var targets: [String]
    public var event: T
    public init(targets: [String], event: T) { self.targets = targets; self.event = event }
}

public final class RelaySession {
    public static let payloadSchema = 1
    public let config: RelayConfig
    public let relayId: RelayIdentifier
    public let identity: DeviceIdentity
    public let keyring: VaultKeyring
    public let api: RelayAPI
    public let receiver: EnvelopeReceiver
    public private(set) var trust: TrustChain
    private let store: KeyStore
    private let lock = NSLock()
    private var viewSeq: [UInt64: UInt64] = [:]
    private var lastViewHash: Data?
    private var lastFullPostAt: Date?
    private var sealedMemo: (header: Data, createdAt: Int64)?
    private var lastAppliedView: (header: Data, createdAt: Int64)?
    private var handoffSeq: UInt64 = 0
    private var counters: [ObjectType: UInt64] = [:]

    public init(config: RelayConfig, identity: DeviceIdentity, keyring: VaultKeyring, api: RelayAPI, trustedSeeds: [String: DeviceRole] = [:], revoked: Set<String> = [], store: KeyStore) throws {
        guard let rid = RelayIdentifier(config.relayId) else { throw EnrollmentError.notInitialized }
        self.config = config; self.relayId = rid; self.identity = identity; self.keyring = keyring; self.api = api
        self.store = store
        self.receiver = try EnvelopeReceiver(store: store, relayId: config.relayId)
        // the stored record wins over what the caller passes: a device never forgets a revocation or a role it verified. A record that is there but unreadable stops the session.
        let saved = try TrustRecord.load(from: store, relayId: config.relayId, deviceId: config.deviceId)
        var seeds = trustedSeeds
        for (id, role) in saved?.seeds ?? [:] { seeds[id] = role }
        seeds[identity.deviceId] = config.role
        // revoked ids are known before the chain is built, so a revoked seed never becomes trusted or gets stored again
        self.trust = TrustChain(seeds: seeds, relayId: config.relayId, revoked: revoked.union(saved?.revoked ?? []))
        try persistTrust()
    }

    public var deviceId: String { config.deviceId }

    /// The devices that stop being trusted when `target` is revoked: `target` itself and everything that is trusted only through it (an approval chain that
    /// runs through the revoked device, 2.7). Computed on a copy; nothing is changed.
    public func devicesLosingTrust(ifRevoking target: String, devices: [DeviceRecord]) -> Set<String> {
        // the relay's own `revoked` flags are left out: this answers "what follows from revoking `target`", whatever else the list claims
        let plain = devices.map { d -> DeviceRecord in var c = d; c.revoked = nil; return c }
        lock.lock(); var now = trust; lock.unlock()
        now.update(devices: plain)
        var after = now
        after.markRevoked([target]); after.update(devices: plain)
        return now.trusted.subtracting(after.trusted).union(now.trusted.contains(target) ? [target] : [])
    }

    /// Who this device trusts when the relay's own `revoked` flags are left out (the chain's revocations still count). Computed on a copy; nothing is changed.
    public func trustedIgnoringRelayFlags(devices: [DeviceRecord]) -> Set<String> {
        let plain = devices.map { d -> DeviceRecord in var c = d; c.revoked = nil; return c }
        lock.lock(); var t = trust; lock.unlock()
        t.update(devices: plain)
        return t.trusted
    }

    /// `ids` and everything that was trusted only through them. A device that merely is not on the relay's list (or is listed twice) is not part of this: it is
    /// untrusted for as long as the list says so and never revoked for it.
    func withSubtrees(of ids: some Collection<String>, devices: [DeviceRecord]) -> Set<String> {
        ids.reduce(into: Set(ids)) { $0.formUnion(devicesLosingTrust(ifRevoking: $1, devices: devices)) }
    }

    /// Before this device approves a new one: catch up with the vault key and the trust list. Throws `vaultBehind` when the relay's epoch is not the one this
    /// device holds afterwards and `rotationPending` when the list shows a revoked device that no epoch of the chain this device follows accounts for.
    public func prepareToApprove() throws {
        try refreshVaultKey()
        let list = try api.devices()
        guard list.vaultEpoch == keyring.epoch else { throw PairingError.vaultBehind }
        // a device the list marks revoked that no rotation of the chain this device follows carries: either an owner has yet to rotate for a device that left, or
        // the relay claims a revocation nobody made. Either way the key is not handed out until the chain says (or an owner confirms it, `confirmRevocation`)
        let known = chainRevoked
        guard list.devices.filter({ $0.revoked == true }).allSatisfy({ known.contains($0.deviceId) }) else { throw PairingError.rotationPending }
        try updateTrust(list.devices)
    }

    private var _missedRotation = false
    /// True while the relay is at a newer vault epoch than this device holds and has no wrap for it (L-4): this device missed a key update and must be paired again.
    public var missedRotation: Bool { lock.lock(); defer { lock.unlock() }; return _missedRotation }
    func setMissedRotation(_ v: Bool) { lock.lock(); _missedRotation = v; lock.unlock() }

    public func updateTrust(_ devices: [DeviceRecord]) throws { lock.lock(); defer { lock.unlock() }; trust.update(devices: devices); try persistTrust() }

    /// Remember a revocation for good: whatever the relay lists later, this id stays out (the list is the relay's claim, this is ours).
    /// An id that is not a canonical device id is refused.
    public func markRevoked(_ id: String) throws {
        guard DeviceIdentity.isCanonical(id) else { throw VaultError.unattested }
        lock.lock(); defer { lock.unlock() }
        trust.markRevoked([id]); trust.update(devices: []); try persistTrust()
    }
    /// Remember several revocations at once (the ones a verified vault rotation lists). Every id must be canonical, or none is taken.
    public func markRevoked(all ids: some Collection<String>) throws {
        guard ids.allSatisfy(DeviceIdentity.isCanonical) else { throw VaultError.unattested }
        lock.lock(); defer { lock.unlock() }
        trust.markRevoked(ids); trust.update(devices: []); try persistTrust()
    }
    /// The chain digest of the vault epoch this device holds: the stored one, or the genesis digest while the vault is at epoch 1.
    public var vaultDigest: Data? { keyring.digest ?? (keyring.epoch == 1 ? VaultChain.genesis(relayId: relayId.bytes) : nil) }
    /// The revocations this device can account for (a signed rotation or its own doing): stored, permanent, what authorisation decisions rest on.
    public var chainRevoked: Set<String> { lock.lock(); defer { lock.unlock() }; return trust.chainRevoked }
    /// What the relay's last list claims is revoked beyond `chainRevoked`: not trusted for now, not stored, shown to the user for confirmation (2.7).
    public var unconfirmedRevocations: Set<String> { lock.lock(); defer { lock.unlock() }; return trust.relayFlagged }
    /// The part of `unconfirmedRevocations` that is a device this device trusts when the relay's flags are left out: a flag on an id nobody here vouched for (one the relay
    /// made up, or a device that was never approved) is not something an owner is asked about.
    public func unconfirmedRevocations(among devices: [DeviceRecord]) -> Set<String> {
        unconfirmedRevocations.intersection(trustedIgnoringRelayFlags(devices: devices))
    }
    /// Seeds and the revoked set are one record, written together; a failed write is an error, never silently skipped. Only `chainRevoked` is stored.
    private func persistTrust() throws { try TrustRecord(relayId: config.relayId, deviceId: config.deviceId, seeds: trust.persistableSeeds, revoked: trust.chainRevoked.sorted()).save(to: store) }
    public var trustedDevices: Set<String> { lock.lock(); defer { lock.unlock() }; return trust.trusted }
    public func isTrustedOwner(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return trust.isOwner(id) }
    public var trustedOwners: Set<String> { lock.lock(); defer { lock.unlock() }; return Set(trust.trusted.filter { trust.isOwner($0) }) }
    /// The enrollment roots that are persisted: id and role. Derived trust is not in here.
    public var trustSeedTable: [String: DeviceRole] { lock.lock(); defer { lock.unlock() }; return trust.persistableSeeds }

    // MARK: sealing

    private func counter(_ t: ObjectType) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        // a millisecond clock that never repeats: monotonic per producer and type, survives restarts
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let next = max(now, (counters[t] ?? 0) + 1)
        counters[t] = next
        return next
    }

    /// `date` on the relay's clock (DESIGN 4.8): shifted by the offset measured against the relay, limited to the skew the relay tolerates. A sealed time then
    /// does not depend on how far this device's own clock is off, as long as the error is within that tolerance on top of the limit.
    func relayTime(_ date: Date = Date()) -> Date { date.addingTimeInterval(Double(ViewFreshness.clampForSealing(offsetMs: api.clockOffsetMs)) / 1000) }

    public func seal<T: Codable>(_ body: T, type: ObjectType, objectId: String, leaseEpoch: UInt64 = 0, seq: UInt64? = nil) throws -> Data {
        guard let key = keyring.currentKey else { throw VaultError.noKey }
        return try Envelope.seal(plaintext: try ObjectCodec.encode(body, schema: Self.payloadSchema), type: type, vaultEpoch: keyring.epoch, vaultKey: key,
                                 leaseEpoch: leaseEpoch, seq: seq ?? counter(type), sender: identity.deviceIdBytes, createdAt: relayTime(),
                                 context: EnvelopeContext(relayId: relayId.bytes, objectId: objectId))
    }

    /// Decrypt and decode. `nil` when the body's schema is newer than this build understands.
    public func open<T: Codable>(_ type: T.Type, _ data: Data, objectId: String, expecting: ObjectType) throws -> (body: T?, header: EnvelopeHeader) {
        let opened = try Envelope.open(data, vaultKey: { self.keyring.key(for: $0) }, context: EnvelopeContext(relayId: relayId.bytes, objectId: objectId))
        guard opened.header.type == expecting else { throw EnvelopeError.wrongType }
        return (try ObjectCodec.decode(T.self, from: opened.plaintext, supportedSchema: Self.payloadSchema), opened.header)
    }

    // MARK: after a rotation (DESIGN 2.7 step 5, 6.4)

    static let ownMetaName = "meta.own", publishedEpochName = "meta.epoch"

    /// This device's own name and model, kept so it can seal them again under a new vault epoch (nothing sealed under the epoch before can be read once its key is gone).
    public var ownMeta: DeviceMeta? { (try? store.read(Self.ownMetaName)).flatMap { try? JSONDecoder().decode(DeviceMeta.self, from: $0) } }
    public func rememberMeta(_ meta: DeviceMeta) throws { try store.write(Self.ownMetaName, try JSONEncoder().encode(meta)) }

    // MARK: the widget key (DESIGN 7.5)

    static let liveKeyEpochName = "live.key.epoch", liveKeyDigestName = "live.key.digest"

    /// The vault epoch the widget key was made for; nil when there is none.
    var liveKeyEpoch: UInt32? { (try? store.read(Self.liveKeyEpochName)).flatMap { $0.count == 4 ? $0.u32be(at: 0) : nil } }

    /// Whether `text` (a `liveKey` of the metadata) is the key made for the current vault epoch: the epoch and the digest of the key `ensureLiveKey` made both match.
    func isCurrentLiveKey(_ text: String) -> Bool {
        guard liveKeyEpoch == keyring.epoch, let d = try? store.read(Self.liveKeyDigestName), let k = Base64URL.decode(text) else { return false }
        return Data(SHA256.hash(data: k)) == d
    }

    /// iPhone: makes sure `files` hold a widget key made for this device and the current vault epoch, and returns it. A new key is made when there is none, when the
    /// files belong to another device (a new enrollment) and after a vault rotation (a device that was revoked still has the old vault key and could read the old
    /// metadata, so the key it carried must not stay in use). The key is never logged and never leaves this device except sealed inside its own metadata.
    @discardableResult
    public func ensureLiveKey(files: LiveKeyFiles) throws -> Data {
        let epoch = keyring.epoch
        let current = liveKeyEpoch == epoch
        if let key = files.readKey(), current, files.readDeviceId() == deviceId { return key }
        let key = LiveSeal.newKey()
        try files.write(key: key, deviceId: deviceId)
        try store.write(Self.liveKeyEpochName, u32beBytes(epoch))
        try store.write(Self.liveKeyDigestName, Data(SHA256.hash(data: key)))
        return key
    }

    /// iPhone: puts `key` into this device's sealed metadata, which the holders read (the relay sees the sealed object only). Nothing when it is already there. The
    /// name comes from what this device remembers, or else from its record in `records`; with neither, the next call tries again instead of publishing a made-up name.
    public func publishLiveKey(_ key: Data, records: [DeviceRecord]) throws {
        let text = Base64URL.encode(key)
        if ownMeta?.liveKey == text { return }
        guard var meta = ownMeta ?? records.first(where: { $0.deviceId == deviceId }).flatMap({ openMeta($0) }) else { return }
        meta.liveKey = text
        try api.putMeta(sealMeta(meta))
        try rememberMeta(meta)
    }

    /// Leave, revoke: the key and the device id the widget reads are deleted, so no card sealed for this phone can be opened any more.
    public func dropLiveKey(files: LiveKeyFiles) {
        files.remove()
        try? store.remove(Self.liveKeyEpochName); try? store.remove(Self.liveKeyDigestName)
    }

    /// The vault epoch this device last sealed its metadata and manifest under. Differs from `keyring.epoch` after a rotation until `resealAfterRotation` ran.
    public var publishedEpoch: UInt32 {
        lock.lock(); defer { lock.unlock() }
        if let c = publishedEpochCache { return c }
        let e = ((try? store.read(Self.publishedEpochName)).flatMap { $0.count == 4 ? $0.u32be(at: 0) : nil }) ?? 0
        publishedEpochCache = e
        return e
    }
    func markPublished() throws {
        let e = keyring.epoch
        try store.write(Self.publishedEpochName, u32beBytes(e))
        lock.lock(); publishedEpochCache = e; lock.unlock()
    }
    private var publishedEpochCache: UInt32?

    private var carriedPrefs: (plain: Data, version: Int)?

    /// Owners, before a new vault key replaces the one in use: read the shared preferences while they can still be opened and keep the plaintext, so they can be
    /// sealed again under the new epoch. Anything that cannot be read or does not come from a trusted owner is left alone (and is gone after the rotation).
    func carrySharedPrefs() {
        guard config.role == .owner, let stored = try? api.sharedPrefs(), let data = Base64URL.decode(stored.prefsEnv), let header = try? Envelope.parseHeader(data),
              header.type == .sharedPrefs, header.vaultEpoch == keyring.epoch, isTrustedOwner(header.senderId),
              let opened = try? Envelope.open(data, vaultKey: { self.keyring.key(for: $0) }, context: EnvelopeContext(relayId: relayId.bytes, objectId: RelayObjectId.sharedPrefs)) else { return }
        // an older copy the relay brought back must not be sealed again as if it were current
        if let known = acceptedPrefsStamp, let f = (try? ObjectCodec.decode(StampFields.self, from: opened.plaintext, supportedSchema: Self.payloadSchema)) ?? nil,
           let stamp = PrefsStamp(epoch: header.vaultEpoch, rev: f.prefsRev, at: f.writtenAt, sender: header.senderId), stamp < known { return }
        lock.lock(); carriedPrefs = (opened.plaintext, stored.version); lock.unlock()
    }

    /// After this device installed a new vault epoch: seal again what only it can seal and the relay holds under the epoch before: its own device metadata and
    /// manifest (everybody else does the same for theirs), and, for an owner, the shared preferences it carried over. Does nothing when this epoch is done.
    /// A failure throws and is retried by the caller; the epoch is recorded only after everything went through.
    public func resealAfterRotation<M: Codable>(manifest: M?) throws {
        guard keyring.epoch != publishedEpoch else { return }
        // The widget key in the metadata is the one of an earlier epoch (a revoked device could read it with the old vault key and, with a relay that colludes,
        // read the cards): it is not sealed again under the new epoch. `publishLiveKey` puts the key made for this epoch in once `ensureLiveKey` made it.
        if var meta = ownMeta {
            if let k = meta.liveKey, !isCurrentLiveKey(k) { meta.liveKey = nil }
            try api.putMeta(sealMeta(meta))
            try rememberMeta(meta)
        }
        if let manifest { try publishManifest(manifest) }
        lock.lock(); let carried = carriedPrefs; lock.unlock()
        if let carried, let key = keyring.currentKey {
            let env = try Envelope.seal(plaintext: carried.plain, type: .sharedPrefs, vaultEpoch: keyring.epoch, vaultKey: key, leaseEpoch: 0, seq: counter(.sharedPrefs), sender: identity.deviceIdBytes,
                                        createdAt: relayTime(), context: EnvelopeContext(relayId: relayId.bytes, objectId: RelayObjectId.sharedPrefs))
            do { _ = try api.putSharedPrefs(env, ifMatch: carried.version) } catch let e as RelayAPIError where e.code == "version_conflict" {}      // another owner sealed them first
            lock.lock(); carriedPrefs = nil; lock.unlock()
        }
        try markPublished()
    }

    // MARK: views (holder -> followers)

    /// A holder posts a full envelope at least this often, even when nothing changed, so a follower always has a sealed `createdAt` that is recent (5.4).
    public static let keepaliveEvery: TimeInterval = 60

    /// Publish a view. An unchanged one (same plaintext hash) goes out as a bare `unchanged` post that only moves `receivedAt` (5.4), except that the full envelope
    /// is posted again once `keepaliveEvery` has passed since the last one: the relay's `receivedAt` is its own claim, the sealed `createdAt` is the holder's.
    /// Views over 1 MiB are not published: that means a bug.
    @discardableResult
    public func publishView<T: Codable>(_ view: T, leaseEpoch: UInt64, polledAt: Date = Date()) throws -> Bool {
        let plain = try ObjectCodec.encode(view, schema: Self.payloadSchema)
        let hash = Data(SHA256.hash(data: plain))
        lock.lock()
        let seq = (viewSeq[leaseEpoch] ?? 0) + 1
        viewSeq[leaseEpoch] = seq
        let unchanged = lastViewHash == hash && lastFullPostAt.map { polledAt.timeIntervalSince($0) < Self.keepaliveEvery } ?? false
        lastViewHash = hash
        lock.unlock()
        let ms = Int64(relayTime(polledAt).timeIntervalSince1970 * 1000)
        if unchanged {
            try api.postView(ViewPost(leaseEpoch: leaseEpoch, seq: seq, polledAt: ms, unchanged: true, viewEnv: nil))
            return false
        }
        let env = try seal(view, type: .view, objectId: RelayObjectId.view, leaseEpoch: leaseEpoch, seq: seq)
        guard env.count <= 1 << 20 else { throw RelayAPIError.http(status: 413, code: "payload_too_large", message: "view over 1 MiB", retryAfterMs: nil) }
        try api.postView(ViewPost(leaseEpoch: leaseEpoch, seq: seq, polledAt: ms, unchanged: nil, viewEnv: Base64URL.encode(env)))
        lock.lock(); lastFullPostAt = polledAt; lock.unlock()
        return true
    }

    /// Forget the hash (a new lease epoch must publish in full).
    public func resetViewState() { lock.lock(); lastViewHash = nil; lastFullPostAt = nil; lock.unlock() }

    public struct ReceivedView<T> { public var view: T; public var header: EnvelopeHeader; public var receivedAt: Int64 }

    /// Fetch, verify and decode the latest view. Throws `staleSequence`, `notHolder` or `untrustedSender` for objects that must be dropped.
    public func fetchLatestView<T: Codable>(_ type: T.Type, holder: String?) throws -> ReceivedView<T>? {
        guard let latest = try api.latestView(), let data = Base64URL.decode(latest.viewEnv) else { return nil }
        return try acceptView(type, data: data, receivedAt: latest.receivedAt, holder: holder)
    }

    /// The same checks for a view that arrived inline on the WebSocket.
    public func acceptView<T: Codable>(_ type: T.Type, data: Data, receivedAt: Int64, holder: String?, now: Date = Date()) throws -> ReceivedView<T>? {
        let header = try Envelope.parseHeader(data)
        try receiver.check(header, holder: holder, trusted: trustedDevices, currentEpoch: keyring.epoch)
        let r = try open(T.self, data, objectId: RelayObjectId.view, expecting: .view)
        // a sealed date ahead of the relay's clock by more than the skew the relay itself tolerates (4.8) cannot be real: it would keep a view fresh for ever
        guard !ViewFreshness.isFuture(createdAtMs: header.createdAt, now: now, offsetMs: api.clockOffsetMs) else { throw EnvelopeError.futureDated }
        guard let body = r.body else { return nil }
        try receiver.applied(header)
        lock.lock(); lastAppliedView = (Data(data.prefix(EnvelopeHeader.size)), header.createdAt); lock.unlock()
        return ReceivedView(view: body, header: header, receivedAt: receivedAt)
    }

    /// The sealed time a "nothing changed" poll may be credited with. The envelope the relay offers is authenticated (decrypted under the vault key with its AAD),
    /// must come from the trusted holder and must not be future-dated; and it is never taken as newer than the last view this device applied: the older of the two
    /// `createdAt` wins, so a relay that offers an old envelope cannot pass as the latest and one that offers a newer one gains nothing.
    public func sealedTime(ofView data: Data, holder: String?, now: Date = Date()) -> Int64? {
        guard let header = try? Envelope.parseHeader(data), header.type == .view, header.vaultEpoch == keyring.epoch, header.senderId == holder, trustedDevices.contains(header.senderId) else { return nil }
        let headerBytes = Data(data.prefix(EnvelopeHeader.size))
        lock.lock(); let memo = sealedMemo; let applied = lastAppliedView; lock.unlock()
        var offered: Int64
        if let memo, memo.header == headerBytes { offered = memo.createdAt }      // the whole header was authenticated when it was stored
        else {
            guard (try? Envelope.open(data, vaultKey: { self.keyring.key(for: $0) }, context: EnvelopeContext(relayId: relayId.bytes, objectId: RelayObjectId.view))) != nil else { return nil }
            lock.lock(); sealedMemo = (headerBytes, header.createdAt); lock.unlock()
            offered = header.createdAt
        }
        guard !ViewFreshness.isFuture(createdAtMs: offered, now: now, offsetMs: api.clockOffsetMs) else { return nil }
        if let applied, applied.header != headerBytes { offered = min(offered, applied.createdAt) }
        return offered
    }

    // MARK: handoff

    public static let chunkSize = 1 << 20

    /// Seal `state` as a handoff and upload it in 1 MiB chunks; only a committed handoff replaces the previous one (6.3).
    /// The relay assigns the blob id, which is part of the AAD, so the object is sealed twice: once to learn its size (compression and padding make
    /// that independent of the random salt and nonce), then for real under its id.
    public func uploadHandoff<T: Codable>(_ state: T, leaseEpoch: UInt64) throws -> String {
        lock.lock(); handoffSeq += 1; let seq = handoffSeq; lock.unlock()
        let size = try seal(state, type: .handoff, objectId: RelayObjectId.handoff("pending"), leaseEpoch: leaseEpoch, seq: seq).count
        let blobId = try api.createHandoff(leaseEpoch: leaseEpoch, size: size, chunks: (size + Self.chunkSize - 1) / Self.chunkSize)
        let final = try seal(state, type: .handoff, objectId: RelayObjectId.handoff(blobId), leaseEpoch: leaseEpoch, seq: seq)
        guard final.count == size else { throw EnvelopeError.payload }
        try uploadChunks(blobId: blobId, data: final)
        return blobId
    }

    private func uploadChunks(blobId: String, data: Data) throws {
        var i = 0, offset = 0
        while offset < data.count {
            let end = min(offset + Self.chunkSize, data.count)
            try api.putHandoffChunk(blobId: blobId, index: i, data: data.subdata(in: offset..<end))
            i += 1; offset = end
        }
        try api.commitHandoff(blobId: blobId, sha256: Hex.encode(SHA256.hash(data: data)))
    }

    public enum HandoffResult<T> { case state(T, EnvelopeHeader), unsupportedSchema, unreadable }

    /// Download and decode a handoff. A newer schema (L20) or one that cannot be opened or is not of the current vault epoch (it was sealed before a rotation: DESIGN 6.4) means: cold start.
    /// A handoff is refused (also `unreadable`) unless its header's lease epoch is the one the relay announced, it comes from a trusted device (the expected
    /// previous holder when known), its lease epoch is not beyond the one this device was granted (`ownLeaseEpoch`: the relay's announcement alone is not believed) and it is newer than every handoff applied before: a relay cannot replay an old snapshot or roll the state back.
    public func downloadHandoff<T: Codable>(_ type: T.Type, ref: HandoffRef, expectedSender: String? = nil, ownLeaseEpoch: UInt64? = nil) -> HandoffResult<T> {
        guard let data = try? api.getHandoff(blobId: ref.blobId), let header = try? Envelope.parseHeader(data), header.type == .handoff,
              header.leaseEpoch == ref.leaseEpoch, ownLeaseEpoch.map({ header.leaseEpoch <= $0 }) ?? true, expectedSender.map({ $0 == header.senderId }) ?? true,
              (try? receiver.check(header, holder: header.senderId, trusted: trustedDevices, currentEpoch: keyring.epoch)) != nil else { return .unreadable }
        do {
            let r = try open(T.self, data, objectId: RelayObjectId.handoff(ref.blobId), expecting: .handoff)
            guard let body = r.body else { return .unsupportedSchema }
            try receiver.applied(header)
            return .state(body, header)
        } catch { return .unreadable }
    }

    // MARK: events

    /// 7.3: `id` = base32 of the first 16 bytes of SHA-256(collapseId || "|" || sorted dedupe keys).
    public static func eventId(collapseId: String, dedupeKeys: [String]) -> String {
        Base32.encode(SHA256.hash(data: Data((collapseId + "|" + dedupeKeys.sorted().joined(separator: "|")).utf8)).prefix(16))
    }

    public func makeEvent<T: Codable>(_ body: T, collapseId: String, dedupeKeys: [String], targets: [String], leaseEpoch: UInt64, live: String? = nil) throws -> EventPost {
        let id = Self.eventId(collapseId: collapseId, dedupeKeys: dedupeKeys)
        let env = try seal(EventPayload(targets: targets.sorted(), event: body), type: .event, objectId: RelayObjectId.event(id), leaseEpoch: leaseEpoch)
        return EventPost(id: id, collapseId: String(collapseId.prefix(64)), targets: targets, eventEnv: Base64URL.encode(env), live: live)
    }

    /// The posts of one Live Activity round (DESIGN 7.5): one per delivery, because the target is part of what the card is sealed for. Each carries the event the
    /// vault key seals (the socket and catch-up path) and the card sealed under that phone's own key. The event id includes the target (the relay stores an id
    /// once). A phone whose card cannot be sealed, or that has no key in `keys` (device id to widget key), is left out.
    public func makeLivePosts(_ deliveries: [LiveDelivery], keys: [String: Data], leaseEpoch: UInt64, now: Date = Date()) -> [EventPost] {
        deliveries.sorted { ($0.target, $0.step.stage.rawValue) < ($1.target, $1.step.stage.rawValue) }.compactMap { d in
            let step = d.step, target = d.target
            guard let key = keys[target],
                  var post = try? makeEvent(step.state, collapseId: step.liveId, dedupeKeys: [step.dedupeKey, "to:\(target)"], targets: [target], leaseEpoch: leaseEpoch, live: step.stage.rawValue),
                  let w = try? LiveSeal.seal(step.state, sealedAt: relayTime(now), key: key, context: LiveSealContext(target: target, collapseId: post.collapseId, stage: step.stage.rawValue)) else { return nil }
            post.liveWidget = w
            return post
        }
    }

    /// The relay takes at most this many events in one post (`relay/src/core/types.ts`); a live round is one post per phone, so a holder can have more.
    public static let maxEventsPerPost = 50

    /// Posts `events` in batches of at most `maxEventsPerPost`. Stops at the first batch that fails (the earlier ones are in; the relay stores an id once, so posting
    /// all again is safe). Returns the cursor of the last batch.
    public func postEvents(_ events: [EventPost], leaseEpoch: UInt64) throws -> Int64 {
        guard events.count > Self.maxEventsPerPost else { return try api.postEvents(leaseEpoch: leaseEpoch, events: events) }
        var cursor: Int64 = 0
        for start in stride(from: 0, to: events.count, by: Self.maxEventsPerPost) {
            cursor = try api.postEvents(leaseEpoch: leaseEpoch, events: Array(events[start..<min(start + Self.maxEventsPerPost, events.count)]))
        }
        return cursor
    }

    /// Decrypt an event received over the socket or the catch-up fetch. Only the sender has to be trusted (a view or handoff must come from the holder, an event
    /// may outlive its holder).
    public func openEvent<T: Codable>(_ type: T.Type, id: String, envelope: String) throws -> (event: T, header: EnvelopeHeader)? {
        guard let data = Base64URL.decode(envelope) else { throw EnvelopeError.malformed }
        let header = try Envelope.parseHeader(data)
        try receiver.check(header, holder: nil, trusted: trustedDevices, currentEpoch: keyring.epoch)
        let r = try open(EventPayload<T>.self, data, objectId: RelayObjectId.event(id), expecting: .event)
        // the audience is sealed with the event (7.4), so a relay that delivers it to someone else gets it refused there
        guard let payload = r.body else { return nil }
        guard payload.targets.isEmpty || payload.targets.contains(deviceId) else { throw EnvelopeError.notTarget }
        return (payload.event, header)
    }
    // MARK: waits (5.2)

    public func forwardWait(_ request: WaitRequest) throws -> Int64 {
        let env = try seal(request, type: .waitRequest, objectId: RelayObjectId.wait(request.id))
        return try api.postWait(id: request.id, expiresAt: Int64(request.expiresAt.timeIntervalSince1970 * 1000), waitEnv: Base64URL.encode(env))
    }

    /// New waits since `cursor` (the holder appends them to its waiters). Like every other object a wait must be sealed under the current vault epoch by a trusted
    /// device, open under its own id and not be older than the newest one seen from that sender (a relay that replays an old one is ignored). Entries that fail
    /// any of this are skipped; a wait that is read again (same sender and counter) is let through for the caller to deduplicate by id.
    public func fetchWaits(after cursor: Int64, now: Date = Date()) throws -> (waits: [WaitRequest], cursor: Int64) {
        let stored = try api.waits(after: cursor)
        var out: [WaitRequest] = []
        for w in stored {
            guard let data = Base64URL.decode(w.waitEnv), let header = try? Envelope.parseHeader(data), header.type == .waitRequest,
                  (try? receiver.check(header, holder: nil, trusted: trustedDevices, currentEpoch: keyring.epoch)) != nil,
                  let r = try? open(WaitRequest.self, data, objectId: RelayObjectId.wait(w.id), expecting: .waitRequest), let b = r.body,
                  (try? receiver.acceptNotOlder(header, currentEpoch: keyring.epoch, now: now)) != nil else { continue }
            out.append(b)
        }
        return (out, stored.map(\.cursor).max() ?? cursor)
    }

    public func cancelWait(id: String) { try? api.deleteWait(id: id) }

    // MARK: manifests and device meta

    public func publishManifest<T: Codable>(_ manifest: T) throws { try api.putManifest(try seal(manifest, type: .manifest, objectId: RelayObjectId.manifest(deviceId))) }

    /// Manifests of the other devices (older than `maxAge` are ignored, 8.5).
    public func fetchManifests<T: Codable>(_ type: T.Type, maxAge: TimeInterval = 7 * 86400, now: Date = Date()) throws -> [String: T] {
        var out: [String: T] = [:]
        for m in try api.manifests() {
            guard now.timeIntervalSince1970 * 1000 - Double(m.receivedAt) <= maxAge * 1000, let data = Base64URL.decode(m.manifestEnv),
                  let header = try? Envelope.parseHeader(data), header.senderId == m.deviceId, trustedDevices.contains(m.deviceId),
                  let r = try? open(T.self, data, objectId: RelayObjectId.manifest(m.deviceId), expecting: .manifest), let b = r.body,
                  (try? receiver.acceptNotOlder(header, currentEpoch: keyring.epoch)) != nil else { continue }
            out[m.deviceId] = b
        }
        return out
    }

    public func sealMeta(_ meta: DeviceMeta) throws -> String { Base64URL.encode(try seal(meta, type: .deviceMeta, objectId: RelayObjectId.device(deviceId))) }

    /// A device's own metadata: sealed by that device (the sender must be the record's id and trusted), and not older than one already read.
    /// `trusted`: who counts as a trusted sender; this device's trust by default, the trust without the relay's flags for a device that is only flagged.
    public func openMeta(_ record: DeviceRecord) -> DeviceMeta? { openMeta(record, trusted: nil) }
    public func openMeta(_ record: DeviceRecord, trusted: Set<String>?) -> DeviceMeta? {
        guard let e = record.metaEnv, let d = Base64URL.decode(e), let header = try? Envelope.parseHeader(d), header.type == .deviceMeta, header.senderId == record.deviceId,
              (trusted ?? trustedDevices).contains(header.senderId),
              let r = try? open(DeviceMeta.self, d, objectId: RelayObjectId.device(record.deviceId), expecting: .deviceMeta), let body = r.body,
              (try? receiver.acceptNotOlder(header, currentEpoch: keyring.epoch)) != nil else { return nil }
        return body
    }

    /// The newest shared-preferences stamp this device accepted from any owner; nil before the first one or when the record cannot be read. It is a floor and is never dropped:
    /// a revocation brings a new vault epoch, and a copy of the new epoch is greater whatever its revision (which starts at 1 again). A record without an epoch (an earlier
    /// build) counts as the current one.
    public var acceptedPrefsStamp: PrefsStamp? {
        guard let d = try? store.read(Self.prefsAcceptedName), let r = try? JSONDecoder().decode(StoredStamp.self, from: d) else { return nil }
        return PrefsStamp(epoch: r.epoch ?? keyring.epoch, rev: r.rev, at: r.at, sender: r.sender)
    }
    public func rememberPrefsStamp(_ s: PrefsStamp) throws {
        try store.write(Self.prefsAcceptedName, try JSONEncoder().encode(StoredStamp(rev: s.rev, at: s.at, sender: s.sender, epoch: s.epoch)))
    }
    /// The stamp a write of this device carries: the newest accepted revision + 1 within this epoch, 1 in a new one.
    public func nextPrefsStamp(now: Date = Date()) -> PrefsStamp {
        let known = acceptedPrefsStamp
        let rev = known.flatMap { $0.epoch == keyring.epoch ? min($0.rev + 1, PrefsStamp.maxRev) : nil } ?? 1
        return PrefsStamp(epoch: keyring.epoch, rev: rev, at: UInt64(max(0, now.timeIntervalSince1970 * 1000)), sender: deviceId)
    }
    static let prefsAcceptedName = "prefs.accepted"
    private struct StoredStamp: Codable { let rev: UInt64; let at: UInt64; let sender: String; let epoch: UInt32? }
    private struct StampFields: Codable { let prefsRev: UInt64?; let writtenAt: UInt64? }

    /// `openSharedPrefs` plus the order every device agrees on (`PrefsStamp`). Only a copy strictly newer than the newest one accepted from any owner is `.ok` (and is remembered, so
    /// it also holds after a restart); an older envelope of another owner, which the relay can hand back with a bigger `version`, is `.notNewer` and changes nothing. No jump in the
    /// revision is refused: owners are trusted, and a device that was offline must take the newest copy however many writes it missed. `.rejected`: it opened but its stamp is
    /// missing, out of range or dated in the future, it replays a counter already seen, or the stamp could not be written down. `.unreadable`: it did not open.
    public func openStampedPrefs<T: Codable>(_ type: T.Type, _ data: Data, now: Date = Date()) -> SharedPrefsOpen<T> {
        guard let header = try? Envelope.parseHeader(data), header.type == .sharedPrefs, isTrustedOwner(header.senderId),
              let r = try? open(T.self, data, objectId: RelayObjectId.sharedPrefs, expecting: .sharedPrefs), let body = r.body else { return .unreadable }
        guard let f = (try? open(StampFields.self, data, objectId: RelayObjectId.sharedPrefs, expecting: .sharedPrefs))?.body,
              let stamp = PrefsStamp(epoch: header.vaultEpoch, rev: f.prefsRev, at: f.writtenAt, sender: header.senderId),
              Double(stamp.at) <= (now.timeIntervalSince1970 + EnvelopeReceiver.maxSeqAhead) * 1000 else { return .rejected }
        if let known = acceptedPrefsStamp, stamp <= known { return .notNewer(body, stamp) }
        // a fresh copy needs a counter above the floor: the same counter again is a replay (also when no stamp is known)
        guard (try? receiver.acceptNotOlder(header, currentEpoch: keyring.epoch, now: now, rejectEqual: true)) != nil else { return .rejected }
        guard (try? rememberPrefsStamp(stamp)) != nil else { return .rejected }
        return .ok(body, stamp)
    }

    /// The preferences the owners share (type 6): sealed by a trusted owner, and not older than the newest one seen from that owner.
    public func openSharedPrefs<T: Codable>(_ type: T.Type, _ data: Data) -> T? {
        guard let header = try? Envelope.parseHeader(data), header.type == .sharedPrefs, isTrustedOwner(header.senderId),
              let r = try? open(T.self, data, objectId: RelayObjectId.sharedPrefs, expecting: .sharedPrefs), let body = r.body,
              (try? receiver.acceptNotOlder(header, currentEpoch: keyring.epoch)) != nil else { return nil }
        return body
    }
}

/// Where a shared-preferences write stands in the order every device agrees on, whoever wrote it: the vault `epoch` it was sealed under (the envelope header, signed), then `rev`
/// (the writer's newest accepted `rev` + 1; 1 again in a new epoch), then the writer's own clock `at` (ms), then the sender id. The relay's `version` is not part of it: it is not
/// signed and only serves the optimistic lock.
public struct PrefsStamp: Equatable, Comparable, Sendable {
    /// The largest JS safe integer, so no honest sequence of +1 steps reaches it.
    public static let maxRev: UInt64 = (1 << 53) - 1
    public let epoch: UInt32
    public let rev: UInt64
    public let at: UInt64
    public let sender: String
    public init(epoch: UInt32, rev: UInt64, at: UInt64, sender: String) { self.epoch = epoch; self.rev = rev; self.at = at; self.sender = sender }
    /// nil when `rev` is not in 1...2^53-1 or `at` is missing or beyond 2^53 - 1.
    public init?(epoch: UInt32, rev: UInt64?, at: UInt64?, sender: String) {
        guard let rev, let at, rev >= 1, rev <= Self.maxRev, at <= (1 << 53) - 1 else { return nil }
        self.init(epoch: epoch, rev: rev, at: at, sender: sender)
    }
    public static func < (a: PrefsStamp, b: PrefsStamp) -> Bool {
        if a.epoch != b.epoch { return a.epoch < b.epoch }
        if a.rev != b.rev { return a.rev < b.rev }
        if a.at != b.at { return a.at < b.at }
        return a.sender < b.sender
    }
}

public enum SharedPrefsOpen<T> {
    case ok(T, PrefsStamp)
    /// A valid copy that is not strictly newer than the newest one accepted (the same copy again, or an older one replayed).
    case notNewer(T, PrefsStamp)
    /// It opened, but its stamp is missing, out of range or in the future, or it replays a counter: says nothing about what the relay should hold.
    case rejected
    /// It did not open (wrong key, type or object, a sender that is not a trusted owner).
    case unreadable
}
