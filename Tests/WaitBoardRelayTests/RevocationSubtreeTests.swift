import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
@testable import WaitBoardCore
@testable import WaitBoardRelay

/// M-2: trust that an approver only derived is not handed to a new device as a root, and revoking an approver takes its whole subtree with it.
final class RevocationSubtreeTests: XCTestCase {
    private let rid = RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16)))!
    private let url = "https://relay.example.com"

    /// Serves `GET /v1/devices` and records everything else.
    final class Stub: HTTPTransport {
        var devices: [DeviceRecord] = []
        var posts: [(path: String, body: Data)] = []
        func send(_ request: URLRequest) throws -> HTTPReply {
            let path = request.url?.path ?? ""
            if request.httpMethod == "GET", path == "/v1/devices" {
                struct R: Encodable { var vaultEpoch: UInt32; var devices: [DeviceRecord] }
                return HTTPReply(status: 200, headers: ["Content-Type": "application/json"], body: try JSONEncoder().encode(R(vaultEpoch: 1, devices: devices)))
            }
            posts.append((path, request.httpBody ?? Data()))
            return HTTPReply(status: 200, headers: ["Content-Type": "application/json"], body: Data("{}".utf8))
        }
    }

    private func record(_ id: DeviceIdentity, approval: (Approval, String)? = nil) -> DeviceRecord {
        DeviceRecord(deviceId: id.deviceId, kind: .mac, role: .owner, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub),
                     approval: approval?.0, approvalSig: approval?.1, approvedBy: approval?.0.approverDeviceId)
    }
    private func approve(_ child: DeviceIdentity, by approver: DeviceIdentity) throws -> (Approval, String) {
        let a = Approval(pairingId: Base32.encode(Data(repeating: 1, count: 16)), relayId: rid.text, approverDeviceId: approver.deviceId,
                         device: .init(deviceId: child.deviceId, signPub: Base64URL.encode(child.signPub), kxPub: Base64URL.encode(child.kxPub), kind: .mac),
                         role: .owner, vaultEpoch: 1, wraps: [])
        return (a, try a.sign(with: approver))
    }
    private func session(_ me: DeviceIdentity, seeds: [String: DeviceRole], revoked: Set<String> = [], server: FakeRelay, ring: VaultKeyring? = nil) throws -> RelaySession {
        let r = try ring ?? { let k = VaultKeyring(); try k.install(VaultWrap.newVaultKey(), epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes)); return k }()
        return try RelaySession(config: RelayConfig(relayURL: url, relayId: rid.text, deviceId: me.deviceId, kind: .mac, role: .owner), identity: me, keyring: r,
                                api: server.api(for: me.deviceId), trustedSeeds: seeds, revoked: revoked, store: MemoryKeyStore())
    }

    /// X (stolen owner) approves the rogue R; A pairs N3 before X is revoked; X is revoked.
    func testRevokingTheStolenApproverTakesTheRogueDeviceItApprovedOutOfEveryDevice() throws {
        let x = DeviceIdentity(), a = DeviceIdentity(), r = DeviceIdentity(), n3 = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        let list = [record(x), record(a), record(r, approval: try approve(r, by: x))]
        server.deviceList = list
        let sa = try session(a, seeds: [x.deviceId: .owner], server: server)
        try sa.updateTrust(list)
        XCTAssertTrue(sa.trustedDevices.contains(r.deviceId), "A trusts R through X before the revocation")
        XCTAssertEqual(sa.devicesLosingTrust(ifRevoking: x.deviceId, devices: list), [x.deviceId, r.deviceId], "the confirmation lists the dependent device")
        XCTAssertEqual(sa.devicesLosingTrust(ifRevoking: r.deviceId, devices: list), [r.deviceId])

        // A approves N3: the approval carries A's roots only, not R
        let stub = Stub(); stub.devices = list
        let client = RelayHTTPClient(baseURL: url, identity: a, transport: stub)
        let host = try PairingHost(session: sa, client: client)
        let claim = try PairingClaimant.makeClaim(link: host.link, identity: n3, kind: .mac, meta: DeviceMeta(name: "n3", model: "m"))
        let keys = try PairingApprover.verify(claim: claim, link: host.link)
        try host.approve(.init(meta: nil, kind: .mac, fingerprint: "", claim: claim, signPub: keys.signPub, kxPub: keys.kxPub))
        struct Body: Decodable { var approval: Approval; var approvalSig: String }
        let posted = try XCTUnwrap(stub.posts.last { $0.path.hasSuffix("/approve") })
        let body = try JSONDecoder().decode(Body.self, from: posted.body)
        XCTAssertFalse(body.approval.trustedDeviceIds?.contains(r.deviceId) ?? false)
        XCTAssertFalse(body.approval.trustedOwnerIds?.contains(r.deviceId) ?? false)
        XCTAssertTrue(body.approval.trustedDeviceIds?.contains(x.deviceId) ?? false)

        // N3 joins from that approval and works out the rest itself
        let joined = try PairingClaimant.finish(link: host.link, identity: n3, approval: body.approval, signature: body.approvalSig, approverSignPub: a.signPub, approverKxPub: a.kxPub, relayId: rid)
        let ring3 = VaultKeyring(); try ring3.install(joined.vaultKey, epoch: joined.epoch, digest: joined.digest, issuer: joined.issuer)
        let s3 = try session(n3, seeds: Enrollment.joinSeeds(approval: body.approval, identity: n3), revoked: joined.revoked, server: server, ring: ring3)
        XCTAssertFalse(s3.trustSeedTable.keys.contains(r.deviceId), "R is not a root of N3")
        try s3.updateTrust(list)
        XCTAssertTrue(s3.trustedDevices.contains(r.deviceId), "derived through X while X is trusted")

        // A revokes X
        stub.posts = []
        try sa.revoke(deviceId: x.deviceId, client: client)
        XCTAssertTrue(sa.chainRevoked.isSuperset(of: [x.deviceId, r.deviceId]))
        struct Revoke: Decodable { var vault: VaultRotation? }
        let rotation = try XCTUnwrap(JSONDecoder().decode(Revoke.self, from: try XCTUnwrap(stub.posts.last { $0.path.hasSuffix("/revoke") }.map(\.body))).vault)
        XCTAssertTrue(rotation.wraps.allSatisfy { $0.chain?.revokedSet.contains(r.deviceId) == true && $0.chain?.revokedSet.contains(x.deviceId) == true })
        XCTAssertFalse(rotation.wraps.map(\.deviceId).contains(r.deviceId), "R gets no key")
        XCTAssertFalse(rotation.wraps.map(\.deviceId).contains(x.deviceId))

        // N3 learns of it from the rotation, not from anything R or the relay says: X is revoked, R no longer trusted, no key wrapped for it, its wraps refused
        let flagged = [ { var d = record(x); d.revoked = true; return d }(), record(a), record(r, approval: try approve(r, by: x)), record(n3, approval: (body.approval, body.approvalSig)) ]
        try s3.updateTrust(flagged)
        XCTAssertFalse(s3.trustedDevices.contains(r.deviceId))
        XCTAssertFalse(try s3.rotationRecipients(from: flagged, excluding: x.deviceId).map(\.deviceId).contains(r.deviceId))
        server.vaultEpoch = 2
        server.deviceList = flagged
        server.vaultReplies[2] = try ChainFixture.step(me: n3, signer: r, relayId: rid.bytes, epoch: 2, prev: joined.digest, revoked: x.deviceId, set: [x.deviceId, r.deviceId]).reply
        XCTAssertThrowsError(try s3.refreshVaultKey(), "a wrap signed by R is not accepted") { XCTAssertEqual($0 as? VaultError, .unattested) }
        XCTAssertEqual(s3.keyring.epoch, 1)
    }

    func testAnApproverThatLearnedOfNothingStillLosesTheSubtreeThroughTheChain() throws {
        // another owner (B) revoked X: A (who never saw the relay flag) catches up through the chain, whose revoked set names R
        let x = DeviceIdentity(), a = DeviceIdentity(), b = DeviceIdentity(), r = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        let list = [record(x), record(a), record(b), record(r, approval: try approve(r, by: x))]
        server.deviceList = list
        let sa = try session(a, seeds: [x.deviceId: .owner, b.deviceId: .owner], server: server)
        try sa.updateTrust(list)
        let step = try ChainFixture.step(me: a, signer: b, relayId: rid.bytes, epoch: 2, prev: sa.vaultDigest, revoked: x.deviceId, set: [x.deviceId, r.deviceId])
        server.vaultEpoch = 2; server.vaultReplies[2] = step.reply
        try sa.refreshVaultKey()
        XCTAssertFalse(sa.trustedDevices.contains(r.deviceId))
        XCTAssertTrue(sa.chainRevoked.contains(r.deviceId))
    }

    /// A relay that hides a legitimate device once must not get it revoked for good (and spread through the chain).
    func testADeviceTheRelayHidesOnceIsNotRevokedAndTrustedAgainWhenListed() throws {
        let me = DeviceIdentity(), other = DeviceIdentity(), child = DeviceIdentity(), gone = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        func flagged(_ d: DeviceIdentity) throws -> DeviceRecord { var r = record(d); r.revoked = true; r.leave = try LeaveAttestation.sign(identity: d, relayId: rid.bytes, vaultEpoch: 1); return r }
        let full = [record(me), record(other), record(child, approval: try approve(child, by: other)), try flagged(gone)]
        server.deviceList = full
        let s = try session(me, seeds: [other.deviceId: .owner, gone.deviceId: .agent], server: server)
        try s.updateTrust(full)
        XCTAssertTrue(s.trustedDevices.contains(child.deviceId))
        server.deviceList = [record(me), record(other), try flagged(gone)]            // the relay leaves `child` out
        XCTAssertTrue(try s.completePendingRotation())
        XCTAssertFalse(s.chainRevoked.contains(child.deviceId), "hidden is not revoked")
        XCTAssertTrue(s.chainRevoked.contains(gone.deviceId))
        let r = try XCTUnwrap(server.rotations.first)
        XCTAssertFalse(r.wraps.contains { $0.deviceId == child.deviceId }, "untrusted while it is hidden")
        XCTAssertTrue(r.wraps.allSatisfy { $0.chain?.revokedSet == [gone.deviceId] }, "and the chain does not carry it")
        try s.updateTrust(full)
        XCTAssertTrue(s.trustedDevices.contains(child.deviceId), "trusted again once the list is right")
        // listed twice is ignored for the moment, not revoked either
        try s.updateTrust(full + [record(child, approval: try approve(child, by: other))])
        XCTAssertFalse(s.trustedDevices.contains(child.deviceId))
        XCTAssertFalse(s.chainRevoked.contains(child.deviceId))
        try s.updateTrust(full)
        XCTAssertTrue(s.trustedDevices.contains(child.deviceId))
    }

    /// A device that signed itself out takes the devices that were trusted only through it along.
    func testASignedLeaveTakesItsSubtreeAlongAndNothingElse() throws {
        let me = DeviceIdentity(), other = DeviceIdentity(), child = DeviceIdentity(), bystander = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        let list = [record(me), record(other), record(child, approval: try approve(child, by: other)), record(bystander, approval: try approve(bystander, by: me))]
        let s = try session(me, seeds: [other.deviceId: .owner], server: server)
        try s.updateTrust(list)
        // `other` signed itself out: that is what makes its subtree go with it
        server.deviceList = try list.map { var d = $0; if d.deviceId == other.deviceId { d.revoked = true; d.leave = try LeaveAttestation.sign(identity: other, relayId: rid.bytes, vaultEpoch: 1) }; return d }
        XCTAssertTrue(try s.completePendingRotation())
        XCTAssertTrue(s.chainRevoked.isSuperset(of: [other.deviceId, child.deviceId]))
        XCTAssertFalse(s.chainRevoked.contains(bystander.deviceId))
    }

    /// LOW: an approver that has no digest for epoch 2 or later must not fall back to the genesis digest.
    func testAnApprovalWithoutADigestIsRefusedAfterEpochOneInsteadOfFallingBackToGenesis() throws {
        let owner = DeviceIdentity(), phone = DeviceIdentity()
        let link = PairingLink.new(relayURL: url, approver: owner)
        let claim = try PairingClaimant.makeClaim(link: link, identity: phone, kind: .ios, meta: DeviceMeta(name: "p", model: "m"))
        let keys = try PairingApprover.verify(claim: claim, link: link)
        func approve(epoch: UInt32, digest: Data?) throws -> (approval: Approval, signature: String) {
            try PairingApprover.approve(link: link, claim: claim, claimKeys: keys, approver: owner, relayId: rid, vaultKey: VaultWrap.newVaultKey(), vaultEpoch: epoch, vaultDigest: digest, vaultIssuer: owner.deviceId, role: .owner)
        }
        XCTAssertThrowsError(try approve(epoch: 2, digest: nil)) { XCTAssertEqual($0 as? PairingError, .missingVaultDigest) }
        XCTAssertNoThrow(try approve(epoch: 1, digest: nil), "epoch 1 has the genesis digest")
        XCTAssertNoThrow(try approve(epoch: 2, digest: Data(repeating: 5, count: 32)))
    }

    /// LOW: the approval hands out this device's key and trust, so it first catches up, and it is refused while a revocation has no rotation yet.
    func testAnOwnerDoesNotApproveWhileARevocationIsPendingItsRotation() throws {
        let a = DeviceIdentity(), gone = DeviceIdentity(), n = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        func flagged(_ d: DeviceIdentity) -> DeviceRecord { var r = record(d); r.revoked = true; return r }
        let sa = try session(a, seeds: [:], server: server)
        let stub = Stub()
        let client = RelayHTTPClient(baseURL: url, identity: a, transport: stub)
        let host = try PairingHost(session: sa, client: client)
        let claim = try PairingClaimant.makeClaim(link: host.link, identity: n, kind: .mac, meta: DeviceMeta(name: "n", model: "m"))
        let keys = try PairingApprover.verify(claim: claim, link: host.link)
        let pending = PairingHost.Pending(meta: nil, kind: .mac, fingerprint: "", claim: claim, signPub: keys.signPub, kxPub: keys.kxPub)
        // the relay lists a device as revoked and the chain this device follows does not carry it: rotation pending
        server.deviceList = [record(a), flagged(gone)]
        XCTAssertThrowsError(try host.approve(pending)) { XCTAssertEqual($0 as? PairingError, .rotationPending) }
        XCTAssertFalse(stub.posts.contains { $0.path.hasSuffix("/approve") }, "nothing was sent")
        // the relay is ahead by an epoch whose wrap cannot be had: behind, not approved either
        server.deviceList = [record(a)]; server.vaultEpoch = 2
        XCTAssertThrowsError(try host.approve(pending))
        XCTAssertFalse(stub.posts.contains { $0.path.hasSuffix("/approve") })
        // the revocation is accounted for by the chain (known locally): approves
        server.vaultEpoch = 1
        try sa.markRevoked(gone.deviceId)
        server.deviceList = [record(a), flagged(gone)]
        XCTAssertNoThrow(try host.approve(pending))
        XCTAssertTrue(stub.posts.contains { $0.path.hasSuffix("/approve") })
    }
}
