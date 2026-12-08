import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardRelay

/// The shared preferences between devices (relay DESIGN 8.5): upload on change, read back, conflicts, and what is refused.
final class SharedPrefsSyncTests: XCTestCase {
    private let rid = RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16)))!

    private struct Rig {
        var a: RelaySession, b: RelaySession
        var syncA: SharedPrefsSync, syncB: SharedPrefsSync
        var ids: (a: DeviceIdentity, b: DeviceIdentity)
        var server: FakeRelay
        var key: Data
        var gotA: Box, gotB: Box
    }
    final class Box { var values: [SharedPrefs] = []; var fields: [Set<SharedPrefs.Field>] = [] }

    private func rig(roleB: DeviceRole = .owner, trustB: Bool = true) throws -> Rig {
        let ia = DeviceIdentity(), ib = DeviceIdentity(), server = FakeRelay(clock: FakeClock()), key = VaultWrap.newVaultKey()
        server.deviceList = [ia, ib].map { DeviceRecord(deviceId: $0.deviceId, kind: .mac, role: .owner, signPub: Base64URL.encode($0.signPub), kxPub: Base64URL.encode($0.kxPub)) }
        func make(_ id: DeviceIdentity, role: DeviceRole, peer: DeviceIdentity?, peerRole: DeviceRole) throws -> RelaySession {
            let ring = VaultKeyring(); try ring.install(key, epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes))
            return try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid.text, deviceId: id.deviceId, kind: role == .owner ? .mac : .agentVM, role: role), identity: id, keyring: ring,
                                    api: server.api(for: id.deviceId), trustedSeeds: peer.map { [$0.deviceId: peerRole] } ?? [:], store: MemoryKeyStore())
        }
        let a = try make(ia, role: .owner, peer: trustB ? ib : nil, peerRole: roleB), b = try make(ib, role: roleB, peer: ia, peerRole: .owner)
        let sa = SharedPrefsSync(session: a), sb = SharedPrefsSync(session: b)
        let ga = Box(), gb = Box()
        sa.onRemote = { v, f in ga.values.append(v); ga.fields.append(f) }; sb.onRemote = { v, f in gb.values.append(v); gb.fields.append(f) }
        return Rig(a: a, b: b, syncA: sa, syncB: sb, ids: (ia, ib), server: server, key: key, gotA: ga, gotB: gb)
    }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    private func stored(_ r: Rig, as session: RelaySession) throws -> SharedPrefs {
        let raw = try XCTUnwrap(r.server.prefs)
        let opened = try XCTUnwrap(try session.open(RawJSON.self, try XCTUnwrap(Base64URL.decode(raw.env)), objectId: RelayObjectId.sharedPrefs, expecting: .sharedPrefs).body)      // no counter is recorded
        return SharedPrefs.sanitized(opened, onto: SharedPrefs())
    }

    func testAChangeGoesToTheRelayAtOnceAndTheOtherDeviceReadsItBack() throws {
        let r = try rig()
        r.syncA.tick(now: at(0)); r.syncB.tick(now: at(0))      // both join an empty relay with defaults: nothing is sent
        XCTAssertNil(r.server.prefs)
        var mine = SharedPrefs(); mine.markedTargets = ["acme/widget#12"]
        r.syncA.localChanged(mine)
        r.syncA.tick(now: at(1))
        XCTAssertEqual(r.server.prefs?.version, 1)
        XCTAssertEqual(try stored(r, as: r.b).markedTargets, ["acme/widget#12"])
        r.syncB.hint()
        r.syncB.tick(now: at(2))
        XCTAssertEqual(r.gotB.values.last?.markedTargets, ["acme/widget#12"])
        XCTAssertEqual(r.gotB.fields.last, [.markedTargets], "only what another device changed is handed to the host")
        XCTAssertEqual(r.syncB.current.markedTargets, ["acme/widget#12"])
        XCTAssertTrue(r.gotA.values.isEmpty, "a change that came from this device is not handed back to it")
    }

    func testTheRelayIsReadOnTheTimerAndNotBefore() throws {
        let r = try rig()
        r.syncB.tick(now: at(0))
        let reads = r.server.prefsReads
        r.syncB.tick(now: at(5)); r.syncB.tick(now: at(10))
        XCTAssertEqual(r.server.prefsReads, reads)
        r.syncB.tick(now: at(Self.readAfter))
        XCTAssertEqual(r.server.prefsReads, reads + 1)
    }
    private static let readAfter = SharedPrefsSync.readEvery + 1

    func testTwoDevicesChangingDifferentFieldsDoNotOverwriteEachOther() throws {
        let r = try rig()
        r.syncA.tick(now: at(0)); r.syncB.tick(now: at(0))
        var a = SharedPrefs(); a.markedTargets = ["acme/widget#1"]
        var b = SharedPrefs(); b.extraRepos = ["acme/gadget"]; b.historyDays = 7
        r.syncA.localChanged(a); r.syncB.localChanged(b)
        // B writes between A reading the relay and A writing: A sees 409, reads again and lays only its own field over B's copy
        r.server.beforePutPrefs = { r.syncB.tick(now: self.at(1)) }
        r.syncA.tick(now: at(1))
        let final = try stored(r, as: r.a)
        XCTAssertEqual(final.markedTargets, ["acme/widget#1"])
        XCTAssertEqual(final.extraRepos, ["acme/gadget"])
        XCTAssertEqual(final.historyDays, 7)
        XCTAssertEqual(r.server.prefs?.version, 2)
        XCTAssertEqual(r.syncA.current.extraRepos, ["acme/gadget"], "A took B's fields")
        XCTAssertEqual(r.gotA.values.last?.historyDays, 7)
    }

    func testTheLastWriterWinsOnTheSameField() throws {
        let r = try rig()
        r.syncA.tick(now: at(0)); r.syncB.tick(now: at(0))
        var a = SharedPrefs(); a.historyDays = 7
        var b = SharedPrefs(); b.historyDays = 90
        r.syncA.localChanged(a); r.syncA.tick(now: at(1))
        r.syncB.localChanged(b); r.syncB.tick(now: at(2))
        XCTAssertEqual(try stored(r, as: r.a).historyDays, 90)
    }

    func testAnUnsentEditStaysOnTopOfWhatArrives() throws {
        let r = try rig()
        r.syncA.tick(now: at(0)); r.syncB.tick(now: at(0))
        var b = SharedPrefs(); b.historyDays = 7
        r.syncB.localChanged(b); r.syncB.tick(now: at(1))
        var a = r.syncA.current; a.markedTargets = ["acme/widget#1"]
        r.syncA.localChanged(a)
        r.server.prefsReads = 0
        // A reads before it writes (a failed write keeps the edit)
        r.server.beforePutPrefs = { r.server.prefs = nil }      // the relay answers nothing useful: the write fails, the edit stays pending
        r.syncA.tick(now: at(2))
        r.syncA.tick(now: at(1000))
        XCTAssertEqual(r.syncA.current.markedTargets, ["acme/widget#1"])
        XCTAssertEqual(try stored(r, as: r.b).markedTargets, ["acme/widget#1"])
    }

    func testJoiningARelayThatHoldsPreferencesTakesTheRelaysValues() throws {
        let r = try rig()
        var theirs = SharedPrefs(); theirs.markedTargets = ["acme/widget#12"]; theirs.notifyOn = .allDevices
        r.syncA.seed(theirs); r.syncA.tick(now: at(0)); r.syncA.tick(now: at(0.5))
        XCTAssertEqual(r.server.prefs?.version, 1, "the relay had none: this device's values are the first")
        var mine = SharedPrefs(); mine.markedTargets = ["acme/other#3"]; mine.historyDays = 90
        r.syncB.seed(mine)
        r.syncB.tick(now: at(1))
        XCTAssertEqual(r.syncB.current.markedTargets, ["acme/widget#12"])
        XCTAssertEqual(r.syncB.current.notifyOn, .allDevices)
        XCTAssertEqual(r.syncB.current.historyDays, 30, "the relay's copy wins as a whole")
        XCTAssertEqual(r.server.prefs?.version, 1, "nothing is sent over it")
        XCTAssertEqual(r.gotB.values.count, 1)
    }

    func testDefaultsAreNotSentAsAnInitialValue() throws {
        let r = try rig()
        r.syncA.seed(SharedPrefs()); r.syncA.tick(now: at(0)); r.syncA.tick(now: at(1))
        XCTAssertNil(r.server.prefs)
    }

    func testAnAgentReadsAndNeverWrites() throws {
        let r = try rig(roleB: .agent)
        var mine = SharedPrefs(); mine.markedTargets = ["acme/widget#12"]
        r.syncA.localChanged(mine); r.syncA.seed(mine); r.syncA.tick(now: at(0)); r.syncA.tick(now: at(1))
        XCTAssertEqual(r.server.prefs?.version, 1)
        var tamper = SharedPrefs(); tamper.historyDays = 1
        r.syncB.localChanged(tamper)
        r.syncB.tick(now: at(2)); r.syncB.tick(now: at(60))
        XCTAssertEqual(r.server.prefs?.version, 1)
        XCTAssertEqual(r.syncB.current.markedTargets, ["acme/widget#12"])
    }

    func testWhatAnUntrustedDeviceSealedIsIgnored() throws {
        let r = try rig(trustB: false)       // A does not know B
        var evil = SharedPrefs(); evil.markedTargets = ["evil/repo#1"]
        r.server.prefs = (5, Base64URL.encode(try r.b.seal(evil, type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)))
        r.syncA.tick(now: at(0))
        XCTAssertEqual(r.syncA.current, SharedPrefs())
        XCTAssertTrue(r.gotA.values.isEmpty)
        // and the same body sealed by somebody who is only an agent for A is refused too
        let r2 = try rig(roleB: .agent)
        r2.server.prefs = (5, Base64URL.encode(try r2.b.seal(evil, type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)))
        r2.syncA.tick(now: at(0))
        XCTAssertEqual(r2.syncA.current, SharedPrefs())
    }

    func testBytesThatAreNotAnEnvelopeOrAreSealedForAnotherObjectKeepTheCurrentValues() throws {
        let r = try rig()
        var mine = SharedPrefs(); mine.historyDays = 90
        r.syncB.seed(mine)
        r.server.prefs = (2, Base64URL.encode(Data([1, 2, 3])))
        r.syncB.tick(now: at(0))
        XCTAssertEqual(r.syncB.current.historyDays, 90)
        var other = SharedPrefs(); other.historyDays = 7
        r.server.prefs = (3, Base64URL.encode(try r.a.seal(other, type: .sharedPrefs, objectId: "view")))      // another object id
        r.syncB.tick(now: at(Self.readAfter + 1))
        XCTAssertEqual(r.syncB.current.historyDays, 90)
        r.server.prefs = (4, Base64URL.encode(try r.a.seal(other, type: .manifest, objectId: RelayObjectId.sharedPrefs)))      // another type
        r.syncB.tick(now: at(2 * Self.readAfter + 2))
        XCTAssertEqual(r.syncB.current.historyDays, 90)
        XCTAssertTrue(r.gotB.values.isEmpty)
    }

    func testAFieldOutOfRangeKeepsTheOldValueAndTheOthersAreApplied() throws {
        let r = try rig()
        r.syncB.tick(now: at(0))
        let raw = RawJSON.object(["prefsRev": .int(1), "writtenAt": .int(Int64(Date().timeIntervalSince1970 * 1000)), "activePollSeconds": .int(1), "historyDays": .int(7), "extraRepos": .array([.string("../x")]), "markedTargets": .array([.string("acme/widget#12")])])
        r.server.prefs = (1, Base64URL.encode(try r.a.seal(raw, type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)))
        r.syncB.hint(); r.syncB.tick(now: at(1))
        XCTAssertEqual(r.syncB.current.activePollSeconds, 15)
        XCTAssertEqual(r.syncB.current.extraRepos, [])
        XCTAssertEqual(r.syncB.current.historyDays, 7)
        XCTAssertEqual(r.syncB.current.markedTargets, ["acme/widget#12"])
    }

    func testTheRelayCannotTakeTheValuesBackToAnOlderVersion() throws {
        let r = try rig()
        var a = SharedPrefs(); a.historyDays = 7
        r.syncA.localChanged(a); r.syncA.tick(now: at(0)); r.syncA.tick(now: at(1))
        let older = try XCTUnwrap(r.server.prefs)
        var a2 = a; a2.historyDays = 90
        r.syncA.localChanged(a2); r.syncA.tick(now: at(2))
        r.syncB.tick(now: at(3))
        XCTAssertEqual(r.syncB.current.historyDays, 90)
        r.server.prefs = (older.version, older.env)      // version 1 again
        r.syncB.hint(); r.syncB.tick(now: at(4))
        XCTAssertEqual(r.syncB.current.historyDays, 90)
    }

    /// An envelope of another owner, older than what this device accepted, comes back with a bigger relay version: nothing changes, and the next write does not build on it.
    func testAnOlderEnvelopeOfAnotherOwnerReplayedWithABiggerVersionIsIgnored() throws {
        let r = try rig()
        r.syncA.tick(now: at(0)); r.syncB.tick(now: at(0))
        var a = SharedPrefs(); a.historyDays = 7
        r.syncA.localChanged(a); r.syncA.tick(now: at(1))
        let fromA = try XCTUnwrap(r.server.prefs)
        r.syncB.hint(); r.syncB.tick(now: at(2))
        var b = r.syncB.current; b.historyDays = 90; b.markedTargets = ["acme/widget#12"]
        r.syncB.localChanged(b); r.syncB.tick(now: at(3))
        XCTAssertEqual(r.server.prefs?.version, 2)
        r.syncA.hint(); r.syncA.tick(now: at(4))
        XCTAssertEqual(r.syncA.current.historyDays, 90)
        // the relay hands B's reader A's old envelope again, with a version that looks newer
        r.server.prefs = (fromA.version + 40, fromA.env)
        r.syncA.hint(); r.syncA.tick(now: at(5))
        r.syncB.hint(); r.syncB.tick(now: at(6))
        XCTAssertEqual(r.syncA.current.historyDays, 90)
        XCTAssertEqual(r.syncB.current.historyDays, 90)
        XCTAssertEqual(r.syncB.current.markedTargets, ["acme/widget#12"])
        // a later change from B goes on top of what B accepted, not on top of the replayed copy, and carries the next revision
        var b2 = r.syncB.current; b2.trainStallMinutes = 45
        r.syncB.localChanged(b2); r.syncB.tick(now: at(7))
        let written = try stored(r, as: r.a)
        XCTAssertEqual(written.historyDays, 90)
        XCTAssertEqual(written.trainStallMinutes, 45)
        XCTAssertEqual(r.b.acceptedPrefsStamp?.rev, 3)
    }

    func testACopyWithoutAnOrderStampIsRefused() throws {
        let r = try rig()
        r.syncB.tick(now: at(0))
        let raw = RawJSON.object(["historyDays": .int(7)])
        r.server.prefs = (1, Base64URL.encode(try r.a.seal(raw, type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)))
        r.syncB.hint(); r.syncB.tick(now: at(1))
        XCTAssertEqual(r.syncB.current.historyDays, 30)
        for bad: [String: RawJSON] in [["prefsRev": .int(0), "writtenAt": .int(1)], ["prefsRev": .int(1 << 53), "writtenAt": .int(1)], ["prefsRev": .double(1.5), "writtenAt": .int(1)], ["prefsRev": .int(1), "writtenAt": .int(-1)]] {
            var o = bad; o["historyDays"] = .int(7)
            r.server.prefs = (2, Base64URL.encode(try r.a.seal(RawJSON.object(o), type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)))
            r.syncB.hint(); r.syncB.tick(now: at(2))
            XCTAssertEqual(r.syncB.current.historyDays, 30)
        }
    }

    func testAnyJumpInTheRevisionIsTakenButAFutureTimeIsNot() throws {
        let r = try rig()
        func put(_ session: RelaySession, rev: Int64, at: Int64, _ n: Int) throws {
            let raw = RawJSON.object(["prefsRev": .int(rev), "writtenAt": .int(at), "historyDays": .int(Int64(n))])
            r.server.prefs = (n, Base64URL.encode(try session.seal(raw, type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)))
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try put(r.a, rev: 1, at: now, 10)
        r.syncB.tick(); XCTAssertEqual(r.syncB.current.historyDays, 10)
        try put(r.a, rev: 12, at: now, 20); r.syncB.hint(); r.syncB.tick()
        XCTAssertEqual(r.syncB.current.historyDays, 20, "a device that missed ten writes still takes the newest copy")
        try put(r.a, rev: 1 << 40, at: now, 21); r.syncB.hint(); r.syncB.tick()
        XCTAssertEqual(r.syncB.current.historyDays, 21)
        try put(r.a, rev: (1 << 40) + 1, at: now + 2 * 86_400_000, 22); r.syncB.hint(); r.syncB.tick()
        XCTAssertEqual(r.syncB.current.historyDays, 21, "a time two days ahead is rejected")
        XCTAssertEqual(r.b.nextPrefsStamp().rev, (1 << 40) + 1)
    }

    func testTheNewestStampStaysAFloorAfterARevocationAndANewEpochStartsAtRevisionOne() throws {
        let r = try rig()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let raw = RawJSON.object(["prefsRev": .int(900), "writtenAt": .int(now), "historyDays": .int(5)])
        r.server.prefs = (1, Base64URL.encode(try r.a.seal(raw, type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)))
        r.syncB.tick()
        XCTAssertEqual(r.b.acceptedPrefsStamp?.rev, 900)
        try r.b.markRevoked(all: [r.ids.a.deviceId])
        XCTAssertEqual(r.b.acceptedPrefsStamp?.rev, 900, "never dropped")
        XCTAssertEqual(r.b.nextPrefsStamp().rev, 901)
        try r.b.rememberPrefsStamp(PrefsStamp(epoch: 0, rev: 900, at: UInt64(now), sender: r.ids.a.deviceId))      // recorded under an earlier epoch
        XCTAssertEqual(r.b.nextPrefsStamp().rev, 1)
    }

    func testARejectedCopyIsNeverReplacedOnATimerAndTheSameCounterIsNotTakenTwice() throws {
        let r = try rig()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var mine = SharedPrefs(); mine.historyDays = 90
        r.syncB.seed(mine)
        // a copy from a trusted owner with a time far in the future: rejected, and nothing replaces it later by itself
        let future = RawJSON.object(["prefsRev": .int(3), "writtenAt": .int(now + 3 * 86_400_000), "historyDays": .int(7)])
        r.server.prefs = (4, Base64URL.encode(try r.a.seal(future, type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)))
        r.syncB.tick(now: at(0))
        for k in 1...12 { r.syncB.tick(now: at(Double(k) * (SharedPrefsSync.unreadableGrace / 4))) }
        XCTAssertEqual(r.server.prefs?.version, 4)
        XCTAssertEqual(r.syncB.current.historyDays, 90)
        XCTAssertTrue(r.gotB.values.isEmpty)
        // the same counter seen before with no stamp recorded is a replay
        let r2 = try rig()
        let env = try r2.a.seal(RawJSON.object(["prefsRev": .int(1), "writtenAt": .int(now), "historyDays": .int(7)]), type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)
        let header = try Envelope.parseHeader(env)
        try r2.b.receiver.acceptNotOlder(header, currentEpoch: 1)
        guard case .rejected = r2.b.openStampedPrefs(RawJSON.self, env) else { return XCTFail("a replayed counter must be rejected") }
    }

    func testStampsAreOrderedByEpochRevisionTimeThenSender() {
        func s(_ e: UInt32, _ r: UInt64, _ t: UInt64, _ id: String) -> PrefsStamp { PrefsStamp(epoch: e, rev: r, at: t, sender: id) }
        XCTAssertTrue(s(1, 900, 9, "z") < s(2, 1, 0, "a"))
        XCTAssertTrue(s(1, 1, 9, "z") < s(1, 2, 0, "a"))
        XCTAssertTrue(s(1, 1, 5, "z") < s(1, 1, 6, "a"))
        XCTAssertTrue(s(1, 1, 5, "a") < s(1, 1, 5, "b"))
        XCTAssertFalse(s(1, 1, 5, "a") < s(1, 1, 5, "a"))
        let zero: UInt64? = 0, one: UInt64? = 1, none: UInt64? = nil
        XCTAssertNil(PrefsStamp(epoch: 1, rev: zero, at: one, sender: "a")); XCTAssertNil(PrefsStamp(epoch: 1, rev: none, at: one, sender: "a")); XCTAssertNil(PrefsStamp(epoch: 1, rev: one, at: none, sender: "a"))
    }

    func testAnUnreadableCopyIsLeftAloneForAWhileAndThenReplacedByAWrite() throws {
        let r = try rig()
        r.server.prefs = (4, Base64URL.encode(Data(repeating: 9, count: 200)))
        var mine = SharedPrefs(); mine.markedTargets = ["acme/widget#1"]
        r.syncA.seed(mine)
        r.syncA.tick(now: at(0))
        XCTAssertEqual(r.server.prefs?.version, 4)
        r.syncA.localChanged(mine.with { $0.historyDays = 7 })
        r.syncA.tick(now: at(10))
        XCTAssertEqual(r.server.prefs?.version, 4, "inside the grace period nothing replaces it")
        r.syncA.tick(now: at(SharedPrefsSync.unreadableGrace + 20))      // the read that ends the grace period ...
        r.syncA.tick(now: at(SharedPrefsSync.unreadableGrace + 21))      // ... and the write after it
        XCTAssertEqual(r.server.prefs?.version, 5)
        XCTAssertEqual(try stored(r, as: r.b).historyDays, 7)
    }

    func testAFailingRelayDoesNotLoseThePendingChange() throws {
        let r = try rig()
        r.syncA.tick(now: at(0))
        var a = SharedPrefs(); a.historyDays = 7
        r.syncA.localChanged(a)
        r.server.beforePutPrefs = { r.server.prefs = (1, Base64URL.encode(Data([0]))) }       // a write that the relay refuses: version moved under it
        r.syncA.tick(now: at(1))
        r.syncA.tick(now: at(SharedPrefsSync.unreadableGrace + 30))
        r.syncA.tick(now: at(SharedPrefsSync.unreadableGrace + 90))
        XCTAssertEqual(try stored(r, as: r.b).historyDays, 7)
    }
}

private extension SharedPrefs {
    func with(_ change: (inout SharedPrefs) -> Void) -> SharedPrefs { var c = self; change(&c); return c }
}
