import XCTest
import Foundation
import Crypto
@testable import WaitBoardCore
@testable import WaitBoardRelay

/// M-1: a revoked device that still holds the key of an older vault epoch must not be able to pin a receiver's counters at a maximal value.
final class CounterPoisoningTests: XCTestCase {
    private let rid = Base32.encode(Data(repeating: 7, count: 16))
    private var ridBytes: Data { RelayIdentifier(rid)!.bytes }
    private let key1 = VaultWrap.newVaultKey(), key2 = VaultWrap.newVaultKey()
    struct Board: Codable, Equatable { var n: Int }

    private func follower(_ id: DeviceIdentity, seeds: [String: DeviceRole], store: KeyStore = MemoryKeyStore()) throws -> RelaySession {
        let ring = VaultKeyring(); try ring.install(key1, epoch: 1)
        return try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: id.deviceId, kind: .mac, role: .owner), identity: id, keyring: ring,
                                api: FakeRelayAPI(server: FakeRelay(clock: FakeClock()), id: id.deviceId), trustedSeeds: seeds, store: store)
    }
    private func seal<T: Codable>(_ body: T, _ type: ObjectType, by id: DeviceIdentity, object: String, epoch: UInt32, key: Data, lease: UInt64 = 1, seq: UInt64) throws -> Data {
        try Envelope.seal(plaintext: ObjectCodec.encode(body, schema: 1), type: type, vaultEpoch: epoch, vaultKey: key, leaseEpoch: lease, seq: seq, sender: id.deviceIdBytes,
                          context: EnvelopeContext(relayId: ridBytes, objectId: object))
    }

    func testAForgedMaximalViewUnderAnOldEpochIsRefusedAndHonestViewsStillFlow() throws {
        let holder = DeviceIdentity(), me = DeviceIdentity(), store = MemoryKeyStore()
        let s = try follower(me, seeds: [holder.deviceId: .owner], store: store)
        try s.keyring.install(key2, epoch: 2)                                   // the owner rotated after revoking X; X still has key1
        let forged = try seal(Board(n: 0), .view, by: holder, object: RelayObjectId.view, epoch: 1, key: key1, lease: .max, seq: .max)
        XCTAssertThrowsError(try s.acceptView(Board.self, data: forged, receivedAt: 0, holder: holder.deviceId)) { XCTAssertEqual($0 as? EnvelopeError, .unknownVaultEpoch(1)) }
        let honest = try seal(Board(n: 1), .view, by: holder, object: RelayObjectId.view, epoch: 2, key: key2, lease: 4, seq: 1)
        XCTAssertEqual(try s.acceptView(Board.self, data: honest, receivedAt: 0, holder: holder.deviceId)?.view, Board(n: 1))
        // also after a restart: nothing of the forgery was stored
        let again = try follower(me, seeds: [:], store: store)
        try again.keyring.install(key2, epoch: 2)
        XCTAssertNotNil(try again.acceptView(Board.self, data: try seal(Board(n: 2), .view, by: holder, object: RelayObjectId.view, epoch: 2, key: key2, lease: 4, seq: 2), receivedAt: 0, holder: holder.deviceId))
    }

    func testAForgedMaximalManifestMetaAndPrefsUnderAnOldEpochOrAFarFutureSeqAreRefused() throws {
        let owner = DeviceIdentity(), me = DeviceIdentity()
        let s = try follower(me, seeds: [owner.deviceId: .owner])
        try s.keyring.install(key2, epoch: 2)
        func rec(_ env: Data) -> DeviceRecord {
            DeviceRecord(deviceId: owner.deviceId, kind: .mac, role: .owner, signPub: Base64URL.encode(owner.signPub), kxPub: Base64URL.encode(owner.kxPub), metaEnv: Base64URL.encode(env))
        }
        let meta = RelayObjectId.device(owner.deviceId)
        // old epoch with a maximal seq
        XCTAssertNil(s.openMeta(rec(try seal(DeviceMeta(name: "x", model: "m"), .deviceMeta, by: owner, object: meta, epoch: 1, key: key1, seq: .max))))
        XCTAssertNil(s.openSharedPrefs(Board.self, try seal(Board(n: 1), .sharedPrefs, by: owner, object: RelayObjectId.sharedPrefs, epoch: 1, key: key1, seq: .max)))
        // the current epoch with a seq far ahead of any clock (a trusted device that is lying or whose store was cleared) is refused as well and records nothing
        XCTAssertNil(s.openMeta(rec(try seal(DeviceMeta(name: "x", model: "m"), .deviceMeta, by: owner, object: meta, epoch: 2, key: key2, seq: .max))))
        let tooFar = UInt64((Date().timeIntervalSince1970 + 2 * 86400) * 1000)
        XCTAssertNil(s.openSharedPrefs(Board.self, try seal(Board(n: 1), .sharedPrefs, by: owner, object: RelayObjectId.sharedPrefs, epoch: 2, key: key2, seq: tooFar)))
        // honest ones are accepted afterwards
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        XCTAssertEqual(s.openMeta(rec(try seal(DeviceMeta(name: "ok", model: "m"), .deviceMeta, by: owner, object: meta, epoch: 2, key: key2, seq: now)))?.name, "ok")
        XCTAssertEqual(s.openSharedPrefs(Board.self, try seal(Board(n: 2), .sharedPrefs, by: owner, object: RelayObjectId.sharedPrefs, epoch: 2, key: key2, seq: now)), Board(n: 2))
    }

    /// MEDIUM-A: a device revoked at the rotation to epoch 2 still holds key 1 and can forge `sender`, whatever the retention of keys. It must not get a
    /// handoff of the old epoch through, neither right after the rotation nor later, and it must not move any counter.
    func testAHandoffForgedUnderThePreviousEpochRightAfterARotationIsRefused() throws {
        let holder = DeviceIdentity(), me = DeviceIdentity()
        let s = try follower(me, seeds: [holder.deviceId: .owner])
        try s.keyring.install(key2, epoch: 2)
        let forged = try seal(Board(n: 666), .handoff, by: holder, object: RelayObjectId.handoff("b"), epoch: 1, key: key1, lease: 5, seq: 1)
        XCTAssertThrowsError(try s.receiver.check(try Envelope.parseHeader(forged), holder: holder.deviceId, trusted: [holder.deviceId], currentEpoch: 2)) {
            XCTAssertEqual($0 as? EnvelopeError, .unknownVaultEpoch(1))
        }
        // end to end through the download: the relay hands it out as the announced handoff, and the new holder starts cold
        let server = FakeRelay(clock: FakeClock())
        server.handoffs["b"] = forged
        let api = FakeRelayAPI(server: server, id: me.deviceId)
        let ring = VaultKeyring(); try ring.install(key2, epoch: 2)
        let h = try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: me.deviceId, kind: .mac, role: .owner), identity: me, keyring: ring,
                                 api: api, trustedSeeds: [holder.deviceId: .owner], store: MemoryKeyStore())
        if case .unreadable = h.downloadHandoff(Board.self, ref: HandoffRef(blobId: "b", size: forged.count, leaseEpoch: 5), expectedSender: holder.deviceId, ownLeaseEpoch: 6) {} else { XCTFail("a handoff of the previous epoch must be refused") }
        // nothing was recorded: the honest handoff of epoch 2 is still newer than everything seen
        let honest = try Envelope.parseHeader(try seal(Board(n: 1), .handoff, by: holder, object: RelayObjectId.handoff("c"), epoch: 2, key: key2, lease: 4, seq: 1))
        XCTAssertNoThrow(try h.receiver.check(honest, holder: holder.deviceId, trusted: [holder.deviceId], currentEpoch: 2))
    }

    func testAnOldEpochHandoffCannotBeReplayedAfterARotation() throws {
        let holder = DeviceIdentity(), me = DeviceIdentity()
        let s = try follower(me, seeds: [holder.deviceId: .owner])
        func header(_ epoch: UInt32, _ key: Data, lease: UInt64, seq: UInt64) throws -> EnvelopeHeader {
            try Envelope.parseHeader(try seal(Board(n: 0), .handoff, by: holder, object: RelayObjectId.handoff("b"), epoch: epoch, key: key, lease: lease, seq: seq))
        }
        try s.receiver.applied(try header(1, key1, lease: 3, seq: 3))           // applied before the rotation
        try s.keyring.install(key2, epoch: 2)
        for forged in [try header(1, key1, lease: 3, seq: 3), try header(1, key1, lease: 9, seq: 9), try header(1, key1, lease: EnvelopeReceiver.maxCounter, seq: EnvelopeReceiver.maxCounter)] {
            XCTAssertThrowsError(try s.receiver.check(forged, holder: holder.deviceId, trusted: [holder.deviceId], currentEpoch: 2)) { XCTAssertEqual($0 as? EnvelopeError, .unknownVaultEpoch(1)) }
        }
        XCTAssertNoThrow(try s.receiver.check(try header(2, key2, lease: 4, seq: 1), holder: holder.deviceId, trusted: [holder.deviceId], currentEpoch: 2))
    }

    /// MEDIUM-A: `fetchWaits` used to skip the epoch and the receiver altogether.
    func testWaitsOfAnOldEpochAreRefusedAndTheCurrentOnesAreDeduplicatedAndNotRolledBack() throws {
        let sender = DeviceIdentity(), me = DeviceIdentity(), stranger = DeviceIdentity()
        let server = FakeRelay(clock: FakeClock())
        let ring = VaultKeyring(); try ring.install(key2, epoch: 2)
        let s = try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: me.deviceId, kind: .mac, role: .owner), identity: me, keyring: ring,
                                 api: FakeRelayAPI(server: server, id: me.deviceId), trustedSeeds: [sender.deviceId: .owner], store: MemoryKeyStore())
        let now = Date(), t = UInt64(now.timeIntervalSince1970 * 1000)
        func wait(_ id: String) -> WaitRequest { WaitRequest(id: id, kind: .sha, repo: "o/r", sha: "abc", createdAt: now, expiresAt: now.addingTimeInterval(600)) }
        func stored(_ w: WaitRequest, cursor: Int64, by: DeviceIdentity, epoch: UInt32, key: Data, seq: UInt64) throws -> StoredWait {
            StoredWait(cursor: cursor, id: w.id, expiresAt: Int64(w.expiresAt.timeIntervalSince1970 * 1000), creator: by.deviceId,
                       waitEnv: Base64URL.encode(try seal(w, .waitRequest, by: by, object: RelayObjectId.wait(w.id), epoch: epoch, key: key, lease: 0, seq: seq)))
        }
        server.storedWaits = [
            try stored(wait("old"), cursor: 1, by: sender, epoch: 1, key: key1, seq: t),          // forged under the previous epoch by a revoked device
            try stored(wait("stranger"), cursor: 2, by: stranger, epoch: 2, key: key2, seq: t),   // a device nobody vouched for
            try stored(wait("fresh"), cursor: 3, by: sender, epoch: 2, key: key2, seq: t + 10),
            try stored(wait("rolledback"), cursor: 4, by: sender, epoch: 2, key: key2, seq: t),   // older than the newest wait seen from that sender
            try stored(wait("future"), cursor: 5, by: sender, epoch: 2, key: key2, seq: t + 3 * 86_400_000),
        ]
        let r = try s.fetchWaits(after: 0, now: now)
        XCTAssertEqual(r.waits.map(\.id), ["fresh"])
        XCTAssertEqual(r.cursor, 5)
        // the same wait read again is let through (the runtime deduplicates by id); the refused ones stay refused
        XCTAssertEqual(try s.fetchWaits(after: 0, now: now).waits.map(\.id), ["fresh"])
    }

    func testAReceiverRecordOfAnOldFormatStopsTheSession() throws {
        let holder = DeviceIdentity()
        func load(_ json: String) throws -> EnvelopeReceiver {
            let store = MemoryKeyStore()
            try store.write(EnvelopeReceiver.storeName, Data(json.utf8))
            return try EnvelopeReceiver(store: store, relayId: rid)
        }
        // no vault epoch (the first format), and the keyed-by-epoch format without a version
        XCTAssertThrowsError(try load("{\"relayId\":\"\(rid)\",\"last\":{\"1\":[3,5]},\"floor\":{\"4:\(holder.deviceId)\":9}}")) { XCTAssertEqual($0 as? EnrollmentError, .legacyReceiverRecord) }
        XCTAssertThrowsError(try load("{\"relayId\":\"\(rid)\",\"last\":{\"2:1\":[3,5]},\"floor\":{}}")) { XCTAssertEqual($0 as? EnrollmentError, .legacyReceiverRecord) }
        // another version
        XCTAssertThrowsError(try load("{\"version\":1,\"relayId\":\"\(rid)\",\"last\":{},\"floor\":{}}")) { XCTAssertEqual($0 as? EnrollmentError, .legacyReceiverRecord) }
        // a record of another relay is still ignored, whatever its format
        XCTAssertNoThrow(try EnvelopeReceiver(store: { let s = MemoryKeyStore(); try s.write(EnvelopeReceiver.storeName, Data("{\"relayId\":\"other\",\"last\":{\"1\":[3,5]},\"floor\":{}}".utf8)); return s }(), relayId: rid))
        XCTAssertThrowsError(try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: holder.deviceId, kind: .mac, role: .owner), identity: holder,
                                              keyring: { let r = VaultKeyring(); try r.install(key1, epoch: 1); return r }(), api: FakeRelayAPI(server: FakeRelay(clock: FakeClock()), id: holder.deviceId),
                                              store: { let s = MemoryKeyStore(); try s.write(EnvelopeReceiver.storeName, Data("{\"relayId\":\"\(rid)\",\"last\":{\"1\":[3,5]},\"floor\":{}}".utf8)); return s }()),
                             "the session does not start")
    }

    /// Receiving a huge value is refused and records nothing.
    func testAHugeLeaseEpochOrSeqIsRefusedWithoutTouchingTheRecord() throws {
        let holder = DeviceIdentity(), me = DeviceIdentity(), store = MemoryKeyStore()
        let s = try follower(me, seeds: [holder.deviceId: .owner], store: store)
        func view(lease: UInt64, seq: UInt64) throws -> Data { try seal(Board(n: 1), .view, by: holder, object: RelayObjectId.view, epoch: 1, key: key1, lease: lease, seq: seq) }
        XCTAssertNotNil(try s.acceptView(Board.self, data: try view(lease: 3, seq: 5), receivedAt: 0, holder: holder.deviceId))
        let before = try store.read(EnvelopeReceiver.storeName)
        for (lease, seq) in [(UInt64(3), UInt64.max), (UInt64.max, 6), (UInt64(1) << 41, 6), (3, (UInt64(1) << 40) + 1)] {
            XCTAssertThrowsError(try s.acceptView(Board.self, data: try view(lease: lease, seq: seq), receivedAt: 0, holder: holder.deviceId)) { XCTAssertEqual($0 as? EnvelopeError, .outOfRange) }
        }
        XCTAssertEqual(try store.read(EnvelopeReceiver.storeName), before, "nothing was written")
        XCTAssertNotNil(try s.acceptView(Board.self, data: try view(lease: 3, seq: 6), receivedAt: 0, holder: holder.deviceId))
    }

    /// Load: a counter above `maxCounter` and a floor beyond now + 30 days stop the session; a clock set back by a day does not; an older version does.
    func testLoadingJudgesCounterValuesByAFixedCeilingAndFloorsByAGenerousClockLimit() throws {
        let holder = DeviceIdentity(), me = DeviceIdentity()
        func record(last: String = "{}", floor: String = "{}", version: Int = 3) -> MemoryKeyStore {
            let s = MemoryKeyStore()
            try? s.write(EnvelopeReceiver.storeName, Data("{\"version\":\(version),\"relayId\":\"\(rid)\",\"last\":\(last),\"floor\":\(floor)}".utf8))
            return s
        }
        func ms(days: Double) -> UInt64 { UInt64((Date().timeIntervalSince1970 + days * 86400) * 1000) }
        let key = "\"1:4:\(holder.deviceId)\""
        XCTAssertThrowsError(try EnvelopeReceiver(store: record(last: "{\"1\":[1,3,\(EnvelopeReceiver.maxCounter + 1)]}"), relayId: rid)) { XCTAssertEqual($0 as? EnrollmentError, .legacyReceiverRecord) }
        XCTAssertThrowsError(try EnvelopeReceiver(store: record(last: "{\"1\":[1,\(EnvelopeReceiver.maxCounter + 1),3]}"), relayId: rid))
        XCTAssertNoThrow(try EnvelopeReceiver(store: record(last: "{\"1\":[1,\(EnvelopeReceiver.maxCounter),\(EnvelopeReceiver.maxCounter)]}"), relayId: rid))
        XCTAssertThrowsError(try EnvelopeReceiver(store: record(floor: "{\(key):\(ms(days: 31))}"), relayId: rid)) { XCTAssertEqual($0 as? EnrollmentError, .legacyReceiverRecord) }
        // the clock was set back by a day after a manifest was recorded: still starts, and the check against the old value stays strict
        let back = record(floor: "{\(key):\(ms(days: 1))}")
        let r = try EnvelopeReceiver(store: back, relayId: rid)
        let m = try Envelope.parseHeader(try seal(Board(n: 1), .manifest, by: holder, object: RelayObjectId.manifest(holder.deviceId), epoch: 1, key: key1, seq: UInt64(Date().timeIntervalSince1970 * 1000)))
        XCTAssertThrowsError(try r.acceptNotOlder(m, currentEpoch: 1)) { XCTAssertEqual($0 as? EnvelopeError, .staleSequence) }
        XCTAssertNoThrow(try follower(me, seeds: [:], store: back))
        // a record written by an older version (before the receiving side limited what it records) is not trusted
        XCTAssertThrowsError(try EnvelopeReceiver(store: record(version: 2), relayId: rid)) { XCTAssertEqual($0 as? EnrollmentError, .legacyReceiverRecord) }
        XCTAssertThrowsError(try follower(me, seeds: [:], store: record(version: 2)))
    }

    func testAReceiverRecordWrittenByThisBuildLoadsAndStillRefusesARollback() throws {
        let holder = DeviceIdentity(), me = DeviceIdentity(), store = MemoryKeyStore()
        let s = try follower(me, seeds: [holder.deviceId: .owner], store: store)
        let v = try seal(Board(n: 1), .view, by: holder, object: RelayObjectId.view, epoch: 1, key: key1, lease: 3, seq: 5)
        XCTAssertNotNil(try s.acceptView(Board.self, data: v, receivedAt: 0, holder: holder.deviceId))
        let meta = try Envelope.parseHeader(try seal(Board(n: 1), .manifest, by: holder, object: RelayObjectId.manifest(holder.deviceId), epoch: 1, key: key1, seq: UInt64(Date().timeIntervalSince1970 * 1000)))
        try s.receiver.acceptNotOlder(meta, currentEpoch: 1)
        let again = try EnvelopeReceiver(store: store, relayId: rid)
        XCTAssertThrowsError(try again.check(try Envelope.parseHeader(v), holder: holder.deviceId, trusted: [holder.deviceId], currentEpoch: 1)) { XCTAssertEqual($0 as? EnvelopeError, .staleSequence) }
        XCTAssertNoThrow(try again.acceptNotOlder(meta, currentEpoch: 1))
    }

    func testAHandoffAnnouncedForALeaseEpochBeyondTheOneThisDeviceWasGrantedIsRefused() throws {
        let me = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        server.devices[me.deviceId] = FakeRelay.Dev(kind: .mac)
        server.updateStatus(me.deviceId, StatusBody(LeaseScore.compute(DeviceConditions(), kind: .mac)))
        let api = server.api(for: me.deviceId)
        let ring = VaultKeyring(); try ring.install(key1, epoch: 1)
        let s = try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: me.deviceId, kind: .mac, role: .owner), identity: me, keyring: ring, api: api, store: MemoryKeyStore())
        let granted = try api.acquire().epoch
        let blob = try s.uploadHandoff(Board(n: 1), leaseEpoch: granted)
        let ref = HandoffRef(blobId: blob, size: 0, leaseEpoch: granted)
        if case .unreadable = s.downloadHandoff(Board.self, ref: ref, ownLeaseEpoch: granted - 1) {} else { XCTFail("the handoff's lease epoch is beyond the one this device holds") }
        if case .state(let b, _) = s.downloadHandoff(Board.self, ref: ref, ownLeaseEpoch: granted + 1) { XCTAssertEqual(b, Board(n: 1)) } else { XCTFail() }
    }

    /// LOW: what a relay writes into its own error reply (or an event id, or a holder id) never reaches a log line as it came.
    func testRelayControlledTextIsCleanedBeforeItIsLogged() {
        let hostile = RelayAPIError.http(status: 500, code: "oops\n2026-01-01T00:00:00Z fake: lease: held", message: "\u{1B}[2Jgone", retryAfterMs: nil)
        XCTAssertFalse(hostile.logText.contains("\n"))
        XCTAssertFalse(hostile.logText.contains("\u{1B}"))
        XCTAssertFalse(hostile.logText.contains("gone"), "the free-text message is not logged at all")
        XCTAssertEqual(RelayRuntime.loggable(hostile), hostile.logText)
        XCTAssertLessThanOrEqual(RelayRuntime.loggable(CocoaError(.fileWriteUnknown)).count, 100)
        XCTAssertEqual(RelayAPIError.unreachable("a\nb").logText, "unreachable")
    }
}
