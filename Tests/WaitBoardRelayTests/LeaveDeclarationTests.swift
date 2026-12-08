import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
@testable import WaitBoardCore
@testable import WaitBoardRelay

/// MEDIUM-B: the relay cannot get a device revoked by saying it signed itself out. Only a declaration signed by the device itself does that, and a flag
/// without one is the relay's claim: untrusted for now, never written to the chain, never stored, shown to the owner to confirm.
final class LeaveDeclarationTests: XCTestCase {
    private let rid = RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16)))!
    private let otherRelay = Data(repeating: 9, count: 16)

    private func record(_ id: DeviceIdentity, approval: (Approval, String)? = nil, flagged: Bool = false, leave: LeaveDeclaration? = nil) -> DeviceRecord {
        DeviceRecord(deviceId: id.deviceId, kind: .mac, role: .owner, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub),
                     approval: approval?.0, approvalSig: approval?.1, approvedBy: approval?.0.approverDeviceId, revoked: flagged ? true : nil, leave: leave)
    }
    private func approve(_ child: DeviceIdentity, by approver: DeviceIdentity) throws -> (Approval, String) {
        let a = Approval(pairingId: Base32.encode(Data(repeating: 1, count: 16)), relayId: rid.text, approverDeviceId: approver.deviceId,
                         device: .init(deviceId: child.deviceId, signPub: Base64URL.encode(child.signPub), kxPub: Base64URL.encode(child.kxPub), kind: .mac),
                         role: .owner, vaultEpoch: 1, wraps: [])
        return (a, try a.sign(with: approver))
    }
    private func leave(_ id: DeviceIdentity, epoch: UInt32 = 1, relay: Data? = nil) throws -> LeaveDeclaration {
        try LeaveAttestation.sign(identity: id, relayId: relay ?? rid.bytes, vaultEpoch: epoch)
    }

    /// me (owner, this device), `o` (an owner `me` trusts), `child` (approved by `o`), `sibling` (approved by me).
    private struct World {
        var s: RelaySession; var server: FakeRelay; var store: MemoryKeyStore
        var me: DeviceIdentity, o: DeviceIdentity, child: DeviceIdentity, sibling: DeviceIdentity
        var list: [DeviceRecord]
    }
    private func world() throws -> World {
        let me = DeviceIdentity(), o = DeviceIdentity(), child = DeviceIdentity(), sibling = DeviceIdentity(), server = FakeRelay(clock: FakeClock()), store = MemoryKeyStore()
        let ring = VaultKeyring(); try ring.install(VaultWrap.newVaultKey(), epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes))
        let list = [record(me), record(o), record(child, approval: try approve(child, by: o)), record(sibling, approval: try approve(sibling, by: me))]
        server.deviceList = list
        let s = try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid.text, deviceId: me.deviceId, kind: .mac, role: .owner), identity: me, keyring: ring,
                                 api: server.api(for: me.deviceId), trustedSeeds: [o.deviceId: .owner], store: store)
        try s.updateTrust(list)
        return World(s: s, server: server, store: store, me: me, o: o, child: child, sibling: sibling, list: list)
    }

    func testARelayThatFlagsAnHonestDeviceAndAsksForARotationGetsNoRotationAndNoRevocation() throws {
        let w = try world()
        XCTAssertTrue(w.s.trustedDevices.isSuperset(of: [w.o.deviceId, w.child.deviceId, w.sibling.deviceId]))
        // the relay says O signed itself out, and that a rotation is pending: no declaration to show
        w.server.deviceList = w.list.map { var d = $0; if d.deviceId == w.o.deviceId { d.revoked = true }; return d }
        XCTAssertFalse(try w.s.completePendingRotation())
        XCTAssertTrue(w.server.rotations.isEmpty, "nothing rotated")
        XCTAssertEqual(w.s.keyring.epoch, 1)
        XCTAssertFalse(w.s.chainRevoked.contains(w.o.deviceId), "O is not in the chain")
        XCTAssertFalse(w.s.chainRevoked.contains(w.child.deviceId), "and neither is its subtree")
        // untrusted while the relay says so, listed for the owner to decide
        XCTAssertEqual(w.s.unconfirmedRevocations, [w.o.deviceId])
        XCTAssertFalse(w.s.trustedDevices.contains(w.o.deviceId))
        XCTAssertTrue(w.s.trustedDevices.contains(w.sibling.deviceId), "a device that does not hang below O is not touched")
        // it is not stored: a restart on a list that no longer says it trusts O and its child again
        let again = try RelaySession(config: w.s.config, identity: w.me, keyring: w.s.keyring, api: w.server.api(for: w.me.deviceId), trustedSeeds: [w.o.deviceId: .owner], store: w.store)
        XCTAssertTrue(again.chainRevoked.isEmpty)
        try again.updateTrust(w.list)
        XCTAssertTrue(again.trustedDevices.isSuperset(of: [w.o.deviceId, w.child.deviceId]))
        XCTAssertTrue(again.unconfirmedRevocations.isEmpty)
        // and when the relay stops saying it, this one is back too
        try w.s.updateTrust(w.list)
        XCTAssertTrue(w.s.trustedDevices.isSuperset(of: [w.o.deviceId, w.child.deviceId]))
        XCTAssertTrue(w.s.unconfirmedRevocations.isEmpty)
    }

    func testAFlagWithoutADeclarationDoesNotLetAnOwnerApproveANewDeviceEither() throws {
        let w = try world()
        w.server.deviceList = w.list.map { var d = $0; if d.deviceId == w.o.deviceId { d.revoked = true }; return d }
        XCTAssertThrowsError(try w.s.prepareToApprove()) { XCTAssertEqual($0 as? PairingError, .rotationPending) }
        XCTAssertTrue(w.s.chainRevoked.isEmpty)
    }

    func testADeviceThatSignedItselfOutIsRevokedWithItsSubtreeAndTheKeyIsRotated() throws {
        let w = try world()
        w.server.deviceList = w.list.map { var d = $0; if d.deviceId == w.o.deviceId { d.revoked = true; d.leave = try? leave(w.o) }; return d }
        XCTAssertTrue(try w.s.completePendingRotation())
        XCTAssertTrue(w.s.chainRevoked.isSuperset(of: [w.o.deviceId, w.child.deviceId]))
        XCTAssertFalse(w.s.chainRevoked.contains(w.sibling.deviceId))
        let r = try XCTUnwrap(w.server.rotations.first)
        XCTAssertEqual(Set(r.wraps.map(\.deviceId)), [w.me.deviceId, w.sibling.deviceId], "neither O nor what hung below it gets the key")
        XCTAssertTrue(r.wraps.allSatisfy { $0.revoked == w.o.deviceId && $0.chain?.revokedSet.sorted() == [w.o.deviceId, w.child.deviceId].sorted() })
        XCTAssertEqual(w.s.keyring.epoch, 2)
        XCTAssertTrue(w.s.unconfirmedRevocations.isEmpty)
    }

    func testForgedAndReplayedDeclarationsAreRefused() throws {
        let w = try world()
        let stranger = DeviceIdentity()
        func tryRotate(_ d: DeviceRecord) throws -> Bool {
            w.server.deviceList = w.list.filter { $0.deviceId != d.deviceId } + [d]
            return try w.s.completePendingRotation()
        }
        func flagged(_ id: DeviceIdentity, _ l: LeaveDeclaration?, approval: (Approval, String)? = nil) -> DeviceRecord { record(id, approval: approval, flagged: true, leave: l) }
        // a signature by somebody else's key over O's id
        XCTAssertFalse(try tryRotate(flagged(w.o, try leave(stranger))))
        // a declaration O really signed, but for another relay
        XCTAssertFalse(try tryRotate(flagged(w.o, try leave(w.o, relay: otherRelay))))
        // O's declaration attached to another device's record (the child's)
        XCTAssertFalse(try tryRotate(flagged(w.child, try leave(w.o), approval: try approve(w.child, by: w.o))))
        // a signature over another epoch: a copy kept from before a rotation (a replay)
        XCTAssertFalse(try tryRotate(flagged(w.o, try leave(w.o, epoch: 0))))
        XCTAssertFalse(try tryRotate(flagged(w.o, try leave(w.o, epoch: 2))))
        // tampered content: the epoch or the time changed after signing
        var tampered = try leave(w.o); tampered.timestamp += 1
        XCTAssertFalse(try tryRotate(flagged(w.o, tampered)))
        // a time nobody could have signed (before 2020)
        let ancient = try LeaveAttestation.sign(identity: w.o, relayId: rid.bytes, vaultEpoch: 1, now: Date(timeIntervalSince1970: 1_000_000))
        XCTAssertFalse(try tryRotate(flagged(w.o, ancient)))
        // a device nobody here trusts signs itself out: nothing to do with this vault
        XCTAssertFalse(try tryRotate(flagged(stranger, try leave(stranger))))
        // garbage
        XCTAssertFalse(try tryRotate(flagged(w.o, LeaveDeclaration(vaultEpoch: 1, timestamp: 1_800_000_000_000, sig: "AAAA"))))
        XCTAssertTrue(w.server.rotations.isEmpty)
        XCTAssertTrue(w.s.chainRevoked.isEmpty)
        XCTAssertEqual(w.s.keyring.epoch, 1)
    }

    func testAGenuineDeclarationReplayedAfterARotationIsWorthNothing() throws {
        let w = try world()
        let declaration = try leave(w.o)
        w.server.deviceList = w.list.map { var d = $0; if d.deviceId == w.o.deviceId { d.revoked = true; d.leave = declaration }; return d }
        XCTAssertTrue(try w.s.completePendingRotation())
        XCTAssertEqual(w.s.keyring.epoch, 2)
        // a relay that serves the same declaration again, against another device that the relay now also flags (no signature of its own)
        let victim = w.sibling
        w.server.deviceList = w.list.map { var d = $0; if d.deviceId == victim.deviceId { d.revoked = true; d.leave = declaration }; return d }
        XCTAssertFalse(try w.s.completePendingRotation())
        XCTAssertFalse(w.s.chainRevoked.contains(victim.deviceId))
        // and O's own, replayed at epoch 2: the epoch it names is gone
        XCTAssertTrue(w.s.confirmedLeavers(in: w.list.map { var d = $0; if d.deviceId == w.o.deviceId { d.revoked = true; d.leave = declaration }; return d }).isEmpty)
    }

    func testTheOwnerCanConfirmWhatTheRelayReportsAndThenItIsTheOrdinaryRevocation() throws {
        let w = try world()
        w.server.deviceList = w.list.map { var d = $0; if d.deviceId == w.o.deviceId { d.revoked = true }; return d }
        XCTAssertFalse(try w.s.completePendingRotation())
        XCTAssertThrowsError(try w.s.confirmRevocation(of: w.sibling.deviceId), "only what the relay reports as revoked can be confirmed")
        try w.s.confirmRevocation(of: w.o.deviceId)
        XCTAssertTrue(w.s.chainRevoked.isSuperset(of: [w.o.deviceId, w.child.deviceId]))
        XCTAssertFalse(w.s.chainRevoked.contains(w.sibling.deviceId))
        let r = try XCTUnwrap(w.server.rotations.first)
        XCTAssertEqual(Set(r.wraps.map(\.deviceId)), [w.me.deviceId, w.sibling.deviceId])
        XCTAssertEqual(w.s.keyring.epoch, 2)
        XCTAssertTrue(w.s.unconfirmedRevocations.isEmpty)
        // permanent: stored, and the relay cannot un-revoke it
        let again = try RelaySession(config: w.s.config, identity: w.me, keyring: w.s.keyring, api: w.server.api(for: w.me.deviceId), trustedSeeds: [w.o.deviceId: .owner], store: w.store)
        XCTAssertTrue(again.chainRevoked.contains(w.o.deviceId))
    }

    /// LOW-alpha: the check that refuses to hand out a key (and the rotation's `revoked`) look at the chain and at the relay's flags separately.
    func testTheRotationNamesTheDeviceThatProvedItLeftNotJustAnyFlaggedOne() throws {
        let w = try world()
        let flaggedOnly = w.sibling
        w.server.deviceList = w.list.map {
            var d = $0
            if d.deviceId == flaggedOnly.deviceId { d.revoked = true }                                  // a lie about a bystander
            if d.deviceId == w.o.deviceId { d.revoked = true; d.leave = try? leave(w.o) }              // the real sign-out
            return d
        }
        XCTAssertTrue(try w.s.completePendingRotation())
        let r = try XCTUnwrap(w.server.rotations.first)
        XCTAssertTrue(r.wraps.allSatisfy { $0.revoked == w.o.deviceId })
        XCTAssertFalse(w.s.chainRevoked.contains(flaggedOnly.deviceId))
        XCTAssertEqual(w.s.unconfirmedRevocations, [flaggedOnly.deviceId])
        XCTAssertFalse(r.wraps.map(\.deviceId).contains(flaggedOnly.deviceId), "untrusted while flagged: it gets no key from this rotation")
    }

    // MARK: L-1 a failed sign-out must not leave a usable declaration behind

    private final class Capture: HTTPTransport {
        var requests: [URLRequest] = []; var status = 204
        func send(_ request: URLRequest) throws -> HTTPReply { requests.append(request); return HTTPReply(status: status, headers: [:], body: Data()) }
    }
    private struct Down: Error {}
    private final class Failing: HTTPTransport { func send(_ request: URLRequest) throws -> HTTPReply { throw Down() } }

    func testLeavingForgetsTheIdentityEvenWhenTheRelayCannotBeReached() throws {
        let w = try world()
        try w.store.saveIdentity(w.me); try w.store.write("trust", Data([1]))
        XCTAssertFalse(try w.store.names().isEmpty)
        let failure = try w.s.leaveRelay(client: RelayHTTPClient(baseURL: "https://r", identity: w.me, transport: Failing()), store: w.store)
        XCTAssertNotNil(failure, "the caller is told the sign-out failed")
        XCTAssertTrue(try w.store.names().isEmpty, "and the identity is gone anyway, so no later owner action can be tied to a live agent")
    }

    func testLeavingForgetsTheIdentityWhenTheRelayAnswersWithAnError() throws {
        let w = try world()
        try w.store.saveIdentity(w.me)
        let t = Capture(); t.status = 500
        XCTAssertNotNil(try w.s.leaveRelay(client: RelayHTTPClient(baseURL: "https://r", identity: w.me, transport: t), store: w.store))
        XCTAssertTrue(try w.store.names().isEmpty)
    }

    func testASuccessfulLeaveReturnsNoErrorAndForgets() throws {
        let w = try world()
        try w.store.saveIdentity(w.me)
        XCTAssertNil(try w.s.leaveRelay(client: RelayHTTPClient(baseURL: "https://r", identity: w.me, transport: Capture()), store: w.store))
        XCTAssertTrue(try w.store.names().isEmpty)
    }

    func testTheDeclarationNamesTheEpochThisDeviceHoldsAfterCatchingUp() throws {
        let w = try world()
        // the relay is one epoch ahead and the wrap for it is genuine: the device takes it first and signs epoch 2
        let c2 = try ChainFixture.step(me: w.me, signer: w.o, relayId: rid.bytes, epoch: 2)
        w.server.vaultEpoch = 2; w.server.vaultReplies = [2: c2.reply]
        let t = Capture()
        try w.s.revoke(deviceId: w.me.deviceId, client: RelayHTTPClient(baseURL: "https://r", identity: w.me, transport: t))
        XCTAssertEqual(w.s.keyring.epoch, 2)
        struct Body: Decodable { var leave: LeaveDeclaration? }
        let leave = try XCTUnwrap(JSONDecoder().decode(Body.self, from: try XCTUnwrap(t.requests.last?.httpBody)).leave)
        XCTAssertEqual(leave.vaultEpoch, 2)
    }

    func testARelayClaimingANewerEpochItCannotProveGetsNoDeclaration() throws {
        let w = try world()
        w.server.vaultEpoch = 9                      // nothing behind it: the wrap cannot be fetched
        let t = Capture()
        XCTAssertThrowsError(try w.s.revoke(deviceId: w.me.deviceId, client: RelayHTTPClient(baseURL: "https://r", identity: w.me, transport: t)))
        XCTAssertTrue(t.requests.isEmpty, "no declaration for an epoch this device does not hold was ever sent")
        XCTAssertEqual(w.s.keyring.epoch, 1)
    }

    // MARK: L-1 an owner does not act on an old declaration by itself

    private func staleLeave(_ id: DeviceIdentity, age: TimeInterval) throws -> LeaveDeclaration {
        try LeaveAttestation.sign(identity: id, relayId: rid.bytes, vaultEpoch: 1, now: Date().addingTimeInterval(-age))
    }

    func testADeclarationOlderThanSevenDaysIsNotActedOnAndGoesToTheOwnerToConfirm() throws {
        let w = try world()
        let old = try staleLeave(w.o, age: LeaveAttestation.maxAge + 3600)
        w.server.deviceList = w.list.map { var d = $0; if d.deviceId == w.o.deviceId { d.revoked = true; d.leave = old }; return d }
        XCTAssertFalse(try w.s.completePendingRotation())
        XCTAssertTrue(w.server.rotations.isEmpty)
        XCTAssertFalse(w.s.chainRevoked.contains(w.o.deviceId))
        XCTAssertEqual(w.s.unconfirmedRevocations, [w.o.deviceId], "shown for a manual decision")
    }

    func testADeclarationJustInsideTheWindowIsStillActedOn() throws {
        let w = try world()
        let fresh = try staleLeave(w.o, age: LeaveAttestation.maxAge - 3600)
        w.server.deviceList = w.list.map { var d = $0; if d.deviceId == w.o.deviceId { d.revoked = true; d.leave = fresh }; return d }
        XCTAssertTrue(try w.s.completePendingRotation())
        XCTAssertTrue(w.s.chainRevoked.contains(w.o.deviceId))
    }
}
