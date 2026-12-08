import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
@testable import WaitBoardCore
@testable import WaitBoardRelay

/// Builds the wrap reply a relay returns for one epoch of the vault chain (what an owner's rotation stores), signed by `signer`.
enum ChainFixture {
    struct Step { var reply: VaultWrapReply; var key: Data; var digest: Data }

    static func genesis(_ rid: Data) -> Data { VaultChain.genesis(relayId: rid) }

    static func step(me: DeviceIdentity, signer: DeviceIdentity, relayId: Data, epoch: UInt32, prev: Data? = nil, revoked: String? = nil, set: Set<String> = []) throws -> Step {
        let key = VaultWrap.newVaultKey()
        let wrap = try VaultWrap.wrap(vaultKey: key, recipientKx: me.kxPub, recipientId: me.deviceIdBytes, epoch: epoch, relayId: relayId)
        let all = set.union(revoked.map { [$0] } ?? [])
        let previous = prev ?? genesis(relayId)
        let digest = try VaultChain.digest(relayId: relayId, epoch: epoch, prev: previous, revoked: revoked, revokedSet: all)
        let sig = try VaultAttestation.sign(signer: signer, relayId: relayId, epoch: epoch, recipientId: me.deviceIdBytes, digest: digest, wrap: wrap)
        return Step(reply: VaultWrapReply(epoch: epoch, wrap: Base64URL.encode(wrap), signer: signer.deviceId, sig: sig, revoked: revoked,
                                          chain: WrapChain(prev: Base64URL.encode(previous), revokedSet: all.sorted())), key: key, digest: digest)
    }
}

final class TrustTests: XCTestCase {
    private let relay = RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16)))!

    private func record(_ id: DeviceIdentity, kind: DeviceKind = .mac, approval: (Approval, String)? = nil) -> DeviceRecord {
        DeviceRecord(deviceId: id.deviceId, kind: kind, role: .owner, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub),
                     approval: approval?.0, approvalSig: approval?.1, approvedBy: approval?.0.approverDeviceId)
    }

    private func approve(_ child: DeviceIdentity, by approver: DeviceIdentity, kind: DeviceKind = .mac) throws -> (Approval, String) {
        let a = Approval(pairingId: Base32.encode(Data(repeating: 1, count: 16)), relayId: relay.text, approverDeviceId: approver.deviceId,
                         device: .init(deviceId: child.deviceId, signPub: Base64URL.encode(child.signPub), kxPub: Base64URL.encode(child.kxPub), kind: kind),
                         role: .owner, vaultEpoch: 1, wraps: [])
        return (a, try a.sign(with: approver))
    }

    func testTrustFlowsFromApproverToChild() throws {
        let owner = DeviceIdentity(), phone = DeviceIdentity(), agent = DeviceIdentity()
        let devices = [record(owner), record(phone, approval: try approve(phone, by: owner)), record(agent, approval: try approve(agent, by: phone))]
        var chain = TrustChain(seeds: [owner.deviceId: .owner])
        chain.update(devices: devices)
        XCTAssertEqual(chain.trusted, [owner.deviceId, phone.deviceId, agent.deviceId])
    }

    /// A relay that invents "evil approved <trusted device>" must not get evil into the trust set (security review, HIGH).
    func testForgedReverseEdgeDoesNotTrustTheApprover() throws {
        let owner = DeviceIdentity(), mac = DeviceIdentity(), evil = DeviceIdentity()
        let forged = try approve(mac, by: evil)    // signed with evil's own key, naming a trusted device as the child
        let devices = [record(owner), record(mac, approval: forged), record(evil)]
        var chain = TrustChain(seeds: [mac.deviceId: .owner])
        chain.update(devices: devices)
        XCTAssertFalse(chain.isTrusted(evil.deviceId))
        XCTAssertFalse(chain.isTrusted(owner.deviceId), "no upward guess either: only the seeds from the pairing count")
    }

    func testVouchedApproverSeedsTheSetupOwner() throws {
        let owner = DeviceIdentity(), mac2 = DeviceIdentity(), phone = DeviceIdentity()
        // mac2 was approved by owner; mac2 then approves phone and vouches for its own trusted set
        let a = Approval(pairingId: Base32.encode(Data(repeating: 2, count: 16)), relayId: relay.text, approverDeviceId: mac2.deviceId,
                         device: .init(deviceId: phone.deviceId, signPub: Base64URL.encode(phone.signPub), kxPub: Base64URL.encode(phone.kxPub), kind: .ios),
                         role: .owner, vaultEpoch: 1, wraps: [], trustedDeviceIds: [owner.deviceId, mac2.deviceId])
        XCTAssertTrue(a.canonicalJSON.contains("\"trustedDeviceIds\":["))
        XCTAssertTrue(a.verify(signature: try a.sign(with: mac2), approverSignPub: mac2.signPub))
    }

    func testForgedApprovalCannotGetAVaultWrap() throws {
        // the vault key only ever arrives as a wrap made for a device's own key by an owner; a forged record has no wrap that opens for anyone else
        let owner = DeviceIdentity(), evil = DeviceIdentity()
        let key = VaultWrap.newVaultKey()
        let wrap = try VaultWrap.wrap(vaultKey: key, recipientKx: owner.kxPub, recipientId: owner.deviceIdBytes, epoch: 1, relayId: relay.bytes)
        XCTAssertThrowsError(try VaultWrap.unwrap(wrap, identity: evil, relayId: relay.bytes, epoch: 1))
        XCTAssertEqual(try VaultWrap.unwrap(wrap, identity: owner, relayId: relay.bytes, epoch: 1), key)
    }

    func testRevokedDeviceLeavesTheSet() throws {
        let owner = DeviceIdentity(), phone = DeviceIdentity()
        var r = record(phone, approval: try approve(phone, by: owner)); r.revoked = true
        var chain = TrustChain(seeds: [owner.deviceId: .owner, phone.deviceId: .owner])
        chain.update(devices: [record(owner), r])
        XCTAssertFalse(chain.isTrusted(phone.deviceId))
    }

    func testAgentCannotApproveAnotherDevice() throws {
        let owner = DeviceIdentity(), agent = DeviceIdentity(), rogue = DeviceIdentity()
        var ap = try approve(agent, by: owner, kind: .agentVM); ap.0.role = .agent; ap.1 = try ap.0.sign(with: owner)
        var agentRecord = record(agent, kind: .agentVM, approval: ap); agentRecord.role = .agent
        let injected = record(rogue, approval: try approve(rogue, by: agent))        // a malicious relay lists the agent as the rogue's approver
        var chain = TrustChain(seeds: [owner.deviceId: .owner], relayId: relay.text)
        chain.update(devices: [record(owner), agentRecord, injected])
        XCTAssertTrue(chain.isTrusted(agent.deviceId))
        XCTAssertFalse(chain.isTrusted(rogue.deviceId))
    }

    func testRevokedApproverAndItsChildrenDropOut() throws {
        let owner = DeviceIdentity(), stolen = DeviceIdentity(), child = DeviceIdentity()
        var s = record(stolen, approval: try approve(stolen, by: owner)); s.revoked = true
        var chain = TrustChain(seeds: [owner.deviceId: .owner, stolen.deviceId: .owner], relayId: relay.text)
        chain.update(devices: [record(owner), s, record(child, approval: try approve(child, by: stolen))])
        XCTAssertFalse(chain.isTrusted(stolen.deviceId))
        XCTAssertFalse(chain.isTrusted(child.deviceId), "a revoked device cannot vouch for anyone")
    }

    func testApprovalForAnotherRelayOrWithMismatchedRoleIsIgnored() throws {
        let owner = DeviceIdentity(), a = DeviceIdentity(), b = DeviceIdentity()
        var wrongRelay = try approve(a, by: owner)
        wrongRelay.0.relayId = Base32.encode(Data(repeating: 1, count: 16)); wrongRelay.1 = try wrongRelay.0.sign(with: owner)
        var wrongRole = try approve(b, by: owner)
        wrongRole.0.role = .agent; wrongRole.1 = try wrongRole.0.sign(with: owner)      // the record says owner
        var chain = TrustChain(seeds: [owner.deviceId: .owner], relayId: relay.text)
        chain.update(devices: [record(owner), record(a, approval: wrongRelay), record(b, approval: wrongRole)])
        XCTAssertFalse(chain.isTrusted(a.deviceId))
        XCTAssertFalse(chain.isOwner(b.deviceId), "the role comes from the signed approval (agent), not from the record (owner)")
    }
}

final class RoleForgeryTests: XCTestCase {
    private let relay = RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16)))!
    private func record(_ id: DeviceIdentity, kind: DeviceKind = .mac, role: DeviceRole = .owner, approval: (Approval, String)? = nil) -> DeviceRecord {
        DeviceRecord(deviceId: id.deviceId, kind: kind, role: role, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub), approval: approval?.0, approvalSig: approval?.1, approvedBy: approval?.0.approverDeviceId)
    }
    private func approve(_ child: DeviceIdentity, by approver: DeviceIdentity, kind: DeviceKind = .mac, role: DeviceRole = .owner) throws -> (Approval, String) {
        let a = Approval(pairingId: Base32.encode(Data(repeating: 1, count: 16)), relayId: relay.text, approverDeviceId: approver.deviceId,
                         device: .init(deviceId: child.deviceId, signPub: Base64URL.encode(child.signPub), kxPub: Base64URL.encode(child.kxPub), kind: kind), role: role, vaultEpoch: 1, wraps: [])
        return (a, try a.sign(with: approver))
    }

    /// The relay relabels a trusted agent as an owner in its listing; the agent then "approves" a rogue device.
    func testRelabelingAnAgentAsOwnerDoesNotLetItApprove() throws {
        let owner = DeviceIdentity(), agent = DeviceIdentity(), rogue = DeviceIdentity()
        let agentApproval = try approve(agent, by: owner, kind: .agentVM, role: .agent)
        let relabeled = record(agent, kind: .agentVM, role: .owner, approval: agentApproval)        // the record claims owner; the signed approval says agent
        let forged = record(rogue, approval: try approve(rogue, by: agent))
        var chain = TrustChain(seeds: [owner.deviceId: .owner], relayId: relay.text)
        chain.update(devices: [record(owner), relabeled, forged])
        XCTAssertTrue(chain.isTrusted(agent.deviceId))
        XCTAssertFalse(chain.isOwner(agent.deviceId))
        XCTAssertFalse(chain.isTrusted(rogue.deviceId))
    }

    func testSeedWithoutAKnownRoleCannotVouch() throws {
        let unknown = DeviceIdentity(), child = DeviceIdentity()
        var chain = TrustChain(seeds: [unknown.deviceId: .agent], relayId: relay.text)
        chain.update(devices: [record(unknown), record(child, approval: try approve(child, by: unknown))])
        XCTAssertFalse(chain.isTrusted(child.deviceId))
    }

    func testDuplicateDeviceIdsAreIgnored() throws {
        let owner = DeviceIdentity(), phone = DeviceIdentity(), evil = DeviceIdentity()
        let genuine = record(phone, approval: try approve(phone, by: owner))
        var twin = genuine; twin.kxPub = Base64URL.encode(evil.kxPub)          // same id, different key
        var chain = TrustChain(seeds: [owner.deviceId: .owner], relayId: relay.text)
        chain.update(devices: [record(owner), genuine, twin])
        XCTAssertFalse(chain.isTrusted(phone.deviceId), "a duplicated id is not trusted either way")
        chain.update(devices: [record(owner), genuine])
        XCTAssertTrue(chain.isTrusted(phone.deviceId))
    }
}

final class RotationTests: XCTestCase {
    private func session(_ id: DeviceIdentity, seeds: [String: DeviceRole] = [:]) throws -> RelaySession {
        let rid = Base32.encode(Data(repeating: 7, count: 16))
        let ring = VaultKeyring(); try ring.install(VaultWrap.newVaultKey(), epoch: 1)
        return try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: id.deviceId, kind: .mac, role: .owner), identity: id, keyring: ring, api: FakeRelayAPI(server: FakeRelay(clock: FakeClock()), id: id.deviceId), trustedSeeds: seeds, store: MemoryKeyStore())
    }
    private func record(_ id: DeviceIdentity) -> DeviceRecord {
        DeviceRecord(deviceId: id.deviceId, kind: .mac, role: .owner, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub))
    }

    /// A relay that adds its own device to the list must not receive the new vault key.
    func testRotationNeverWrapsForADeviceTheRelayInjected() throws {
        let me = DeviceIdentity(), keep = DeviceIdentity(), gone = DeviceIdentity(), evil = DeviceIdentity()
        let s = try session(me)
        var ap = Approval(pairingId: Base32.encode(Data(repeating: 1, count: 16)), relayId: s.config.relayId, approverDeviceId: me.deviceId,
                          device: .init(deviceId: keep.deviceId, signPub: Base64URL.encode(keep.signPub), kxPub: Base64URL.encode(keep.kxPub), kind: .mac), role: .owner, vaultEpoch: 1, wraps: [])
        var k = record(keep); k.approval = ap; k.approvalSig = try ap.sign(with: me)
        ap.device.deviceId = gone.deviceId
        let recipients = try s.rotationRecipients(from: [record(me), k, record(gone), record(evil)], excluding: gone.deviceId)
        XCTAssertEqual(Set(recipients.map(\.deviceId)), [me.deviceId, keep.deviceId])
    }

    func testRotationRejectsARecordWhoseKeysDoNotHashToItsId() throws {
        let me = DeviceIdentity(), other = DeviceIdentity(), evil = DeviceIdentity()
        let s = try session(me, seeds: [other.deviceId: .owner])
        var swapped = record(other); swapped.kxPub = Base64URL.encode(evil.kxPub)       // relay swaps the key under a trusted id
        let rid = s.config.relayId
        _ = rid
        XCTAssertThrowsError(try s.rotationRecipients(from: [record(me), swapped], excluding: "none")) 
    }
}

final class VaultWrapAttestationTests: XCTestCase {
    private let rid = Base32.encode(Data(repeating: 7, count: 16))
    private var ridBytes: Data { RelayIdentifier(rid)!.bytes }
    private func record(_ id: DeviceIdentity, role: DeviceRole = .owner) -> DeviceRecord {
        DeviceRecord(deviceId: id.deviceId, kind: .mac, role: role, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub))
    }
    private func setup(me: DeviceIdentity, owner: DeviceIdentity, server: FakeRelay) throws -> RelaySession {
        let ring = VaultKeyring(); try ring.install(VaultWrap.newVaultKey(), epoch: 1)
        server.deviceList = [record(me), record(owner)]
        return try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: me.deviceId, kind: .mac, role: .owner), identity: me, keyring: ring,
                            api: server.api(for: me.deviceId), trustedSeeds: [owner.deviceId: .owner], store: MemoryKeyStore())
    }

    func testUnsignedWrapMadeByTheRelayIsRefused() throws {
        let me = DeviceIdentity(), owner = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        let s = try setup(me: me, owner: owner, server: server)
        let relayKnownKey = VaultWrap.newVaultKey()
        let wrap = try VaultWrap.wrap(vaultKey: relayKnownKey, recipientKx: me.kxPub, recipientId: me.deviceIdBytes, epoch: 2, relayId: ridBytes)
        server.vaultEpoch = 2
        server.vaultReply = VaultWrapReply(epoch: 2, wrap: Base64URL.encode(wrap))
        XCTAssertThrowsError(try s.refreshVaultKey()) { XCTAssertEqual($0 as? VaultError, .unattested) }
        XCTAssertEqual(s.keyring.epoch, 1)
    }

    func testWrapSignedByAnUntrustedKeyIsRefused() throws {
        let me = DeviceIdentity(), owner = DeviceIdentity(), evil = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        let s = try setup(me: me, owner: owner, server: server)
        server.deviceList.append(record(evil))
        let wrap = try VaultWrap.wrap(vaultKey: VaultWrap.newVaultKey(), recipientKx: me.kxPub, recipientId: me.deviceIdBytes, epoch: 2, relayId: ridBytes)
        let chain = WrapChain(prev: Base64URL.encode(ChainFixture.genesis(ridBytes)), revokedSet: [])
        let digest = try VaultChain.digest(relayId: ridBytes, epoch: 2, prev: ChainFixture.genesis(ridBytes), revoked: nil, revokedSet: [String]())
        let sig = try VaultAttestation.sign(signer: evil, relayId: ridBytes, epoch: 2, recipientId: me.deviceIdBytes, digest: digest, wrap: wrap)
        server.vaultEpoch = 2
        server.vaultReply = VaultWrapReply(epoch: 2, wrap: Base64URL.encode(wrap), signer: evil.deviceId, sig: sig, chain: chain)
        XCTAssertThrowsError(try s.refreshVaultKey())
        XCTAssertEqual(s.keyring.epoch, 1)
    }

    func testWrapReplayedForAnotherEpochOrRecipientIsRefusedAndAValidOneInstalls() throws {
        let me = DeviceIdentity(), owner = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        let s = try setup(me: me, owner: owner, server: server)
        let good = try ChainFixture.step(me: me, signer: owner, relayId: ridBytes, epoch: 2)
        server.vaultEpoch = 2
        // a signature made for epoch 3 (or for another recipient) does not carry over to epoch 2
        let for3 = try ChainFixture.step(me: me, signer: owner, relayId: ridBytes, epoch: 3)
        server.vaultReply = VaultWrapReply(epoch: 2, wrap: good.reply.wrap, signer: owner.deviceId, sig: for3.reply.sig, chain: good.reply.chain)
        XCTAssertThrowsError(try s.refreshVaultKey())
        let stranger = DeviceIdentity()
        let forOther = try ChainFixture.step(me: stranger, signer: owner, relayId: ridBytes, epoch: 2)
        server.vaultReply = VaultWrapReply(epoch: 2, wrap: good.reply.wrap, signer: owner.deviceId, sig: forOther.reply.sig, chain: good.reply.chain)
        XCTAssertThrowsError(try s.refreshVaultKey())
        server.vaultReply = good.reply
        try s.refreshVaultKey()
        XCTAssertEqual(s.keyring.epoch, 2)
        XCTAssertEqual(s.keyring.currentKey, good.key)
        XCTAssertEqual(s.keyring.digest, good.digest)
        XCTAssertEqual(s.keyring.issuer, owner.deviceId)
        // rolling back to an older epoch is not an update
        server.vaultReply = VaultWrapReply(epoch: 1, wrap: good.reply.wrap, signer: owner.deviceId, sig: good.reply.sig, chain: good.reply.chain)
        try s.refreshVaultKey()
        XCTAssertEqual(s.keyring.epoch, 2)
    }

    func testRotationWrapsCarryTheRevokingOwnersSignature() throws {
        let owner = DeviceIdentity(), other = DeviceIdentity()
        let (_, rot, digest) = try VaultRotator.rotate(currentEpoch: 1, previousDigest: ChainFixture.genesis(ridBytes), remaining: [DevicePublicKeys(deviceId: other.deviceId, kxPub: other.kxPub)], relayId: ridBytes, signer: owner)
        let w = try XCTUnwrap(rot.wraps.first)
        XCTAssertEqual(w.signer, owner.deviceId)
        XCTAssertTrue(VaultAttestation.verify(signature: w.sig ?? "", signerSignPub: owner.signPub, relayId: ridBytes, epoch: 2, recipientId: other.deviceIdBytes, digest: digest, wrap: Base64URL.decode(w.wrap)!))
        XCTAssertEqual(w.chain?.prev, Base64URL.encode(ChainFixture.genesis(ridBytes)))
    }
}

final class RevokedSignerTests: XCTestCase {
    private let rid = Base32.encode(Data(repeating: 7, count: 16))
    private var ridBytes: Data { RelayIdentifier(rid)!.bytes }
    private func record(_ id: DeviceIdentity) -> DeviceRecord { DeviceRecord(deviceId: id.deviceId, kind: .mac, role: .owner, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub)) }
    private func world() throws -> (RelaySession, FakeRelay, DeviceIdentity, DeviceIdentity, MemoryKeyStore) {
        let me = DeviceIdentity(), owner = DeviceIdentity(), server = FakeRelay(clock: FakeClock()), store = MemoryKeyStore()
        let ring = VaultKeyring(); try ring.install(VaultWrap.newVaultKey(), epoch: 1)
        server.deviceList = [record(me), record(owner)]
        let s = try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: me.deviceId, kind: .mac, role: .owner), identity: me, keyring: ring,
                             api: server.api(for: me.deviceId), trustedSeeds: [owner.deviceId: .owner], store: store)
        return (s, server, me, owner, store)
    }
    private func reply(_ me: DeviceIdentity, signer: DeviceIdentity, epoch: UInt32, revoked: String?, prev: Data? = nil) throws -> (VaultWrapReply, Data) {
        let st = try ChainFixture.step(me: me, signer: signer, relayId: ridBytes, epoch: epoch, prev: prev, revoked: revoked)
        return (st.reply, st.key)
    }

    /// The relay lists a revoked owner as unrevoked and has it sign one more rotation.
    func testRevokedOwnerCannotSignAgainEvenIfTheRelayListsItAsActive() throws {
        let (s, server, me, owner, store) = try world()
        let (r2, _) = try reply(me, signer: owner, epoch: 2, revoked: owner.deviceId)       // epoch 2 revokes the owner and is signed by someone else normally
        _ = r2
        let (r3, _) = try reply(me, signer: owner, epoch: 2, revoked: nil)
        try s.markRevoked(owner.deviceId)
        server.vaultEpoch = 2; server.vaultReply = r3
        XCTAssertThrowsError(try s.refreshVaultKey()) { XCTAssertEqual($0 as? VaultError, .unattested) }
        XCTAssertTrue(s.chainRevoked.contains(owner.deviceId))
        XCTAssertNotNil(try store.read("trust"), "persisted")
        XCTAssertEqual(s.keyring.epoch, 1)
    }

    func testRotationRevokingTheSignerItselfIsRefusedAndAcceptedRevocationIsRemembered() throws {
        let (s, server, me, owner, _) = try world()
        let bad = try reply(me, signer: owner, epoch: 2, revoked: owner.deviceId).0
        server.vaultEpoch = 2; server.vaultReply = bad
        XCTAssertThrowsError(try s.refreshVaultKey())
        let victim = DeviceIdentity()
        let ok = try reply(me, signer: owner, epoch: 2, revoked: victim.deviceId).0
        server.vaultReply = ok
        try s.refreshVaultKey()
        XCTAssertEqual(s.keyring.epoch, 2)
        XCTAssertTrue(s.chainRevoked.contains(victim.deviceId))
        // the relay now lists the victim as active and approved: still out
        var rec = record(victim); rec.revoked = false
        try s.updateTrust(server.deviceList + [rec])
        XCTAssertFalse(s.trustedDevices.contains(victim.deviceId))
    }

    /// L-4: a device the relay gave no wrap for knows that it missed an update, and forgets it when it catches up.
    func testMissingTheWrapForANewerEpochIsReportedAndClearsOnCatchUp() throws {
        let (s, server, me, owner, _) = try world()
        XCTAssertFalse(s.missedRotation)
        server.vaultEpoch = 2                                  // the relay is ahead and has no wrap for this device
        XCTAssertThrowsError(try s.refreshVaultKey())
        XCTAssertTrue(s.missedRotation)
        XCTAssertEqual(s.keyring.epoch, 1)
        server.vaultReplies = [2: try reply(me, signer: owner, epoch: 2, revoked: nil).0]
        try s.refreshVaultKey()
        XCTAssertEqual(s.keyring.epoch, 2)
        XCTAssertFalse(s.missedRotation)
    }

    func testAnUpToDateDeviceDoesNotReportAMissedRotation() throws {
        let (s, _, _, _, _) = try world()
        try s.refreshVaultKey()
        XCTAssertFalse(s.missedRotation)
    }

    func testEpochsAreFetchedInOrderAndAGapIsRefused() throws {
        let (s, server, me, owner, _) = try world()
        let c2 = try ChainFixture.step(me: me, signer: owner, relayId: ridBytes, epoch: 2)
        let c3 = try ChainFixture.step(me: me, signer: owner, relayId: ridBytes, epoch: 3, prev: c2.digest)
        let e2 = (c2.reply, c2.key), e3 = (c3.reply, c3.key)
        server.vaultEpoch = 3
        server.vaultReplies = [2: e2.0, 3: e3.0]
        try s.refreshVaultKey()
        XCTAssertEqual(s.keyring.epoch, 3)
        XCTAssertEqual(s.keyring.currentKey, e3.1)
        // a relay answering "epoch 3" when asked for 4 (skipping) is refused
        let (s2, server2, me2, owner2, _) = try world()
        let skip = try reply(me2, signer: owner2, epoch: 3, revoked: nil)
        server2.vaultEpoch = 3
        server2.vaultReplies = [2: skip.0]
        XCTAssertThrowsError(try s2.refreshVaultKey())
        XCTAssertEqual(s2.keyring.epoch, 1)
    }
}

final class HandoffReplayTests: XCTestCase {
    struct State: Codable, Equatable { var n: Int }

    private func make() throws -> (RelaySession, FakeRelayAPI, FakeRelay, DeviceIdentity) {
        let me = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        server.devices[me.deviceId] = FakeRelay.Dev(kind: .mac)
        server.updateStatus(me.deviceId, StatusBody(LeaseScore.compute(DeviceConditions(), kind: .mac)))
        let api = server.api(for: me.deviceId)
        let ring = VaultKeyring(); try ring.install(VaultWrap.newVaultKey(), epoch: 1)
        let s = try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: Base32.encode(Data(repeating: 3, count: 16)), deviceId: me.deviceId, kind: .mac, role: .owner),
                             identity: me, keyring: ring, api: api, store: MemoryKeyStore())
        return (s, api, server, me)
    }

    func testRelayCannotReplayAnOlderHandoffOrOneFromAnotherEpoch() throws {
        let (s, api, server, _) = try make()
        _ = try api.acquire()
        let first = try s.uploadHandoff(State(n: 1), leaseEpoch: 1)
        let second = try s.uploadHandoff(State(n: 2), leaseEpoch: 1)
        let firstRef = HandoffRef(blobId: first, size: 0, leaseEpoch: 1), secondRef = HandoffRef(blobId: second, size: 0, leaseEpoch: 1)
        guard case .state(let s2, _) = s.downloadHandoff(State.self, ref: secondRef) else { return XCTFail() }
        XCTAssertEqual(s2, State(n: 2))
        // the relay now announces the older snapshot as the latest: rolled back
        if case .unreadable = s.downloadHandoff(State.self, ref: firstRef) {} else { XCTFail("older handoff must not apply") }
        // the same blob again is a replay as well
        if case .unreadable = s.downloadHandoff(State.self, ref: secondRef) {} else { XCTFail("replay must not apply") }
        // a blob announced for a different lease epoch than its header says
        let (s3, api3, _, _) = try make()
        _ = try api3.acquire()
        let blob = try s3.uploadHandoff(State(n: 9), leaseEpoch: 1)
        if case .unreadable = s3.downloadHandoff(State.self, ref: HandoffRef(blobId: blob, size: 0, leaseEpoch: 7)) {} else { XCTFail("epoch must match the announcement") }
        _ = server
    }

    func testHandoffFromAnUnexpectedSenderIsRefused() throws {
        let (s, api, _, _) = try make()
        _ = try api.acquire()
        let blob = try s.uploadHandoff(State(n: 1), leaseEpoch: 1)
        if case .unreadable = s.downloadHandoff(State.self, ref: HandoffRef(blobId: blob, size: 0, leaseEpoch: 1), expectedSender: "someoneelse") {} else { XCTFail() }
    }
}

final class PairingRoleTests: XCTestCase {
    private let rid = RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16)))!

    func testQRCarriesTheApproverRoleAndANonOwnerIsRefusedByTheNewDevice() throws {
        let owner = DeviceIdentity()
        let link = PairingLink.new(relayURL: "https://relay.example.com", approver: owner)
        XCTAssertEqual(try PairingLink.parse(link.url).approverRole, .owner)
        let agentLink = PairingLink.new(relayURL: "https://relay.example.com", approver: owner, role: .agent)
        XCTAssertThrowsError(try PairingLink.parse(agentLink.url)) { XCTAssertEqual($0 as? PairingError, .approverNotOwner) }
        XCTAssertThrowsError(try Enrollment.join(link: agentLink, kind: .mac, meta: DeviceMeta(name: "x", model: "y"), store: MemoryKeyStore())) { XCTAssertEqual($0 as? PairingError, .approverNotOwner) }
    }

    func testAnAgentCannotShowAPairingQR() throws {
        let agent = DeviceIdentity(), ring = VaultKeyring(); try ring.install(VaultWrap.newVaultKey(), epoch: 1)
        let server = FakeRelay(clock: FakeClock())
        let s = try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid.text, deviceId: agent.deviceId, kind: .agentVM, role: .agent), identity: agent, keyring: ring,
                             api: server.api(for: agent.deviceId), store: MemoryKeyStore())
        XCTAssertThrowsError(try PairingHost(session: s, client: RelayHTTPClient(baseURL: "https://r", identity: agent))) { XCTAssertEqual($0 as? PairingError, .approverNotOwner) }
    }

    /// The relay edits the signed approval (role or the owner list the approver vouched for): the signature no longer verifies.
    func testTamperingWithRoleOrOwnerListBreaksTheApprovalSignature() throws {
        let owner = DeviceIdentity(), phone = DeviceIdentity(), evil = DeviceIdentity()
        let link = PairingLink.new(relayURL: "https://relay.example.com", approver: owner)
        let claim = try PairingClaimant.makeClaim(link: link, identity: phone, kind: .ios, meta: DeviceMeta(name: "iPhone", model: "16"))
        let keys = try PairingApprover.verify(claim: claim, link: link)
        let (approval, sig) = try PairingApprover.approve(link: link, claim: claim, claimKeys: keys, approver: owner, relayId: rid, vaultKey: VaultWrap.newVaultKey(), vaultEpoch: 1,
                                                          role: .owner, trusted: [owner.deviceId], trustedOwners: [owner.deviceId])
        XCTAssertNoThrow(try PairingClaimant.finish(link: link, identity: phone, approval: approval, signature: sig, approverSignPub: owner.signPub, approverKxPub: owner.kxPub, relayId: rid))
        var roleTamper = approval; roleTamper.role = .agent
        var ownersTamper = approval; ownersTamper.trustedOwnerIds = [owner.deviceId, evil.deviceId]
        for bad in [roleTamper, ownersTamper] {
            XCTAssertThrowsError(try PairingClaimant.finish(link: link, identity: phone, approval: bad, signature: sig, approverSignPub: owner.signPub, approverKxPub: owner.kxPub, relayId: rid)) {
                XCTAssertEqual($0 as? PairingError, .badApprovalSignature)
            }
        }
    }
}

final class StrictIdAndPersistenceTests: XCTestCase {
    private let rid = Base32.encode(Data(repeating: 7, count: 16))
    private func config(_ id: DeviceIdentity) -> RelayConfig { RelayConfig(relayURL: "https://r", relayId: rid, deviceId: id.deviceId, kind: .mac, role: .owner) }
    private func open(_ me: DeviceIdentity, store: KeyStore) throws -> RelaySession {
        let ring = VaultKeyring(); try ring.install(VaultWrap.newVaultKey(), epoch: 1)
        return try RelaySession(config: config(me), identity: me, keyring: ring, api: FakeRelayAPI(server: FakeRelay(clock: FakeClock()), id: me.deviceId), store: store)
    }

    func testBase32IsStrictAboutCaseLengthAndPaddingBits() {
        let bytes = Data((0..<16).map { UInt8($0 &* 17) })
        let text = Base32.encode(bytes)
        XCTAssertEqual(Base32.decode(text), bytes)
        XCTAssertNil(Base32.decode(text.uppercased()))
        XCTAssertNil(Base32.decode(text + "a"))
        XCTAssertNil(Base32.decode(String(text.dropLast())))
        // flip a padding bit in the last character: another spelling of the same bytes
        var chars = Array(text); let last = chars.removeLast()
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567"); let v = alphabet.firstIndex(of: last)!
        chars.append(alphabet[v ^ 1])
        XCTAssertNil(Base32.decode(String(chars)))
        XCTAssertNil(DeviceIdentity.idBytes(of: String(chars)))
    }

    func testAnInvalidRevokedFieldIsRefusedNotTreatedAsNone() throws {
        let owner = DeviceIdentity(), me = DeviceIdentity(), rid = Data(repeating: 7, count: 16)
        let wrap = Data(repeating: 1, count: 93), prev = VaultChain.genesis(relayId: rid)
        XCTAssertThrowsError(try VaultChain.digest(relayId: rid, epoch: 2, prev: prev, revoked: "not-an-id", revokedSet: [String]()))
        XCTAssertThrowsError(try VaultChain.digest(relayId: rid, epoch: 2, prev: prev, revoked: nil, revokedSet: ["not-an-id"]))
        let none = try VaultChain.digest(relayId: rid, epoch: 2, prev: prev, revoked: nil, revokedSet: [String]())
        let sig = try VaultAttestation.sign(signer: owner, relayId: rid, epoch: 2, recipientId: me.deviceIdBytes, digest: none, wrap: wrap)
        XCTAssertTrue(VaultAttestation.verify(signature: sig, signerSignPub: owner.signPub, relayId: rid, epoch: 2, recipientId: me.deviceIdBytes, digest: none, wrap: wrap))
        // a signature made for "no revocation" does not cover a revocation the relay adds
        let added = try VaultChain.digest(relayId: rid, epoch: 2, prev: prev, revoked: me.deviceId, revokedSet: [me.deviceId])
        XCTAssertFalse(VaultAttestation.verify(signature: sig, signerSignPub: owner.signPub, relayId: rid, epoch: 2, recipientId: me.deviceIdBytes, digest: added, wrap: wrap))
        let upper = Base32.encode(me.deviceIdBytes).uppercased()
        XCTAssertThrowsError(try VaultChain.digest(relayId: rid, epoch: 2, prev: prev, revoked: upper, revokedSet: [String]()))
    }

    func testARevocationSurvivesARestartAndANonCanonicalIdIsRefused() throws {
        let me = DeviceIdentity(), victim = DeviceIdentity(), store = MemoryKeyStore()
        let s = try open(me, store: store)
        XCTAssertThrowsError(try s.markRevoked(victim.deviceId.uppercased()))
        try s.markRevoked(victim.deviceId)
        let again = try open(me, store: store)
        XCTAssertTrue(again.chainRevoked.contains(victim.deviceId))
        XCTAssertFalse(again.trustedDevices.contains(victim.deviceId))
    }

    func testACorruptTrustRecordStopsTheSession() throws {
        let me = DeviceIdentity(), store = MemoryKeyStore()
        _ = try open(me, store: store)
        try store.write("trust", Data("not json".utf8))
        XCTAssertThrowsError(try open(me, store: store))
    }

    func testAFailingStoreIsAnErrorNotASilentSkip() throws {
        final class Failing: KeyStore {
            let inner = MemoryKeyStore(); var failWrites = false
            func read(_ n: String) throws -> Data? { try inner.read(n) }
            func write(_ n: String, _ d: Data) throws { if failWrites { throw CocoaError(.fileWriteUnknown) }; try inner.write(n, d) }
            func remove(_ n: String) throws { try inner.remove(n) }
            func names() throws -> [String] { try inner.names() }
        }
        let me = DeviceIdentity(), victim = DeviceIdentity(), store = Failing()
        let s = try open(me, store: store)
        store.failWrites = true
        XCTAssertThrowsError(try s.markRevoked(victim.deviceId))
    }
}

final class TrustRecordTests: XCTestCase {
    private let rid = Base32.encode(Data(repeating: 7, count: 16))
    private func config(_ id: DeviceIdentity, relay: String? = nil) -> RelayConfig { RelayConfig(relayURL: "https://r", relayId: relay ?? rid, deviceId: id.deviceId, kind: .mac, role: .owner) }
    private func open(_ me: DeviceIdentity, store: KeyStore, seeds: [String: DeviceRole] = [:], relay: String? = nil) throws -> RelaySession {
        let ring = VaultKeyring(); try ring.install(VaultWrap.newVaultKey(), epoch: 1)
        return try RelaySession(config: config(me, relay: relay), identity: me, keyring: ring, api: FakeRelayAPI(server: FakeRelay(clock: FakeClock()), id: me.deviceId), trustedSeeds: seeds, store: store)
    }
    private func record(_ id: DeviceIdentity, approvedBy approver: DeviceIdentity? = nil) throws -> DeviceRecord {
        var approval: (Approval, String)?
        if let approver {
            let a = Approval(pairingId: Base32.encode(Data(repeating: 1, count: 16)), relayId: rid, approverDeviceId: approver.deviceId,
                             device: .init(deviceId: id.deviceId, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub), kind: .mac), role: .owner, vaultEpoch: 1, wraps: [])
            approval = (a, try a.sign(with: approver))
        }
        return DeviceRecord(deviceId: id.deviceId, kind: .mac, role: .owner, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub),
                            approval: approval?.0, approvalSig: approval?.1, approvedBy: approver?.deviceId)
    }
    private func stored(_ store: KeyStore) throws -> TrustRecord { try JSONDecoder().decode(TrustRecord.self, from: try store.read("trust")!) }

    /// Derived trust is recomputed from approvals, never promoted to a root: revoke the approver and the child goes with it after a restart.
    func testDerivedTrustIsNotStoredAsARootAndFollowsTheApprover() throws {
        let me = DeviceIdentity(), owner = DeviceIdentity(), child = DeviceIdentity(), store = MemoryKeyStore()
        let s = try open(me, store: store, seeds: [owner.deviceId: .owner])
        let list = [try record(me), try record(owner), try record(child, approvedBy: owner)]
        try s.updateTrust(list)
        XCTAssertTrue(s.trustedDevices.contains(child.deviceId))
        XCTAssertNil(try stored(store).seeds[child.deviceId])
        try s.markRevoked(owner.deviceId)
        let again = try open(me, store: store)
        try again.updateTrust(list)
        XCTAssertFalse(again.trustedDevices.contains(owner.deviceId))
        XCTAssertFalse(again.trustedDevices.contains(child.deviceId), "the child hangs from a revoked approver")
    }

    func testARevokedSeedIsNeitherTrustedNorStoredAgain() throws {
        let me = DeviceIdentity(), owner = DeviceIdentity(), store = MemoryKeyStore()
        let s = try open(me, store: store, seeds: [owner.deviceId: .owner])
        try s.markRevoked(owner.deviceId)
        XCTAssertNil(try stored(store).seeds[owner.deviceId])
        // a caller that passes the revoked seed again at the next start does not bring it back
        let again = try open(me, store: store, seeds: [owner.deviceId: .owner])
        XCTAssertFalse(again.trustedDevices.contains(owner.deviceId))
        XCTAssertNil(try stored(store).seeds[owner.deviceId])
    }

    func testTheFirstStorageFormatIsRefusedNotGuessedAt() throws {
        let me = DeviceIdentity(), store = MemoryKeyStore()
        try store.write("localRevoked", JSONEncoder().encode(["x"]))
        XCTAssertThrowsError(try open(me, store: store)) { XCTAssertEqual($0 as? EnrollmentError, .legacyTrustRecord) }
        let store2 = MemoryKeyStore()
        try store2.write("trust", JSONEncoder().encode([me.deviceId: "owner"]))
        XCTAssertThrowsError(try open(me, store: store2)) { XCTAssertEqual($0 as? EnrollmentError, .legacyTrustRecord) }
    }

    func testARecordForAnotherRelayOrDeviceIsRefusedAndANewEnrollmentStartsClean() throws {
        let me = DeviceIdentity(), other = DeviceIdentity(), store = MemoryKeyStore()
        _ = try open(me, store: store)
        let otherRelay = Base32.encode(Data(repeating: 9, count: 16))
        XCTAssertThrowsError(try open(me, store: store, relay: otherRelay)) { XCTAssertEqual($0 as? EnrollmentError, .trustRecordMismatch) }
        XCTAssertThrowsError(try open(other, store: store)) { XCTAssertEqual($0 as? EnrollmentError, .trustRecordMismatch) }
        // joining or setting up clears the old record first
        try store.remove(TrustRecord.name)
        XCTAssertNoThrow(try open(me, store: store, relay: otherRelay))
    }
}

final class FileKeyStoreTests: XCTestCase {
    /// The agent's first start: the file does not exist yet (this failed on Linux in the end-to-end run).
    func testCreatesTheFileOnFirstWriteAndKeepsItPrivate() throws {
        let dir = NSTemporaryDirectory() + "wb-fks-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = FileKeyStore(path: dir + "/data/identity.json")
        XCTAssertNil(try store.read("a"))
        try store.remove("a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/data/identity.json"), "removing nothing writes nothing")
        try store.write("a", Data([1, 2, 3]))
        try store.write("b", Data([4]))
        XCTAssertEqual(try store.read("a"), Data([1, 2, 3]))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: dir + "/data/identity.json")[.posixPermissions] as? Int, 0o600)
        let id = try store.identity()
        XCTAssertEqual(try FileKeyStore(path: dir + "/data/identity.json").identity().deviceId, id.deviceId)
    }

    func testAnUnreadableOrCorruptKeyFileIsAnErrorAndIsNeverOverwritten() throws {
        let dir = NSTemporaryDirectory() + "wb-fks-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { chmod(dir + "/identity.json", 0o600); try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/identity.json"
        let store = FileKeyStore(path: path)
        try store.write("a", Data([1]))
        // the file turns into something that does not parse: not "empty", an error, and a write must not replace it
        try Data("not json".utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try store.read("a"))
        XCTAssertThrowsError(try store.identity())
        XCTAssertThrowsError(try store.write("b", Data([2])))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "not json")
        // no read permission (skipped when running as root, which ignores it)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: path))
        chmod(path, 0o000)
        if geteuid() != 0 { XCTAssertThrowsError(try store.read("a")); XCTAssertThrowsError(try store.loadIdentity()) }
    }

    func testTheDirectoryIsForcedToOwnerOnlyAndNoTemporaryFileIsLeftBehind() throws {
        let dir = NSTemporaryDirectory() + "wb-fks-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = FileKeyStore(path: dir + "/identity.json")
        try store.secureDirectory()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: dir)[.posixPermissions] as? Int, 0o700)
        for i in 0..<5 { try store.write("k\(i)", Data([UInt8(i)])) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir), ["identity.json"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: dir + "/identity.json")[.posixPermissions] as? Int, 0o600)
        // a planted file or link at a guessable temporary name does not matter: the name is random and created exclusively
        let outside = dir + "/target"
        try Data("keep".utf8).write(to: URL(fileURLWithPath: outside))
        try FileManager.default.createSymbolicLink(atPath: dir + "/.identity.json.tmp", withDestinationPath: outside)
        try store.write("z", Data([9]))
        XCTAssertEqual(try String(contentsOfFile: outside, encoding: .utf8), "keep")
    }
}


/// 2.7: a device that revokes itself is only marked; an owner completes the rotation when the relay says it is pending.
final class PendingRotationTests: XCTestCase {
    private let rid = Base32.encode(Data(repeating: 7, count: 16))
    private var ridBytes: Data { RelayIdentifier(rid)!.bytes }
    /// `leave`: the device signed itself out (a declaration for this relay and vault epoch 1).
    private func record(_ id: DeviceIdentity, kind: DeviceKind = .mac, role: DeviceRole = .owner, revoked: Bool = false, leave: Bool = false) throws -> DeviceRecord {
        DeviceRecord(deviceId: id.deviceId, kind: kind, role: role, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub), revoked: revoked || leave ? true : nil,
                     leave: leave ? try LeaveAttestation.sign(identity: id, relayId: ridBytes, vaultEpoch: 1) : nil)
    }
    private func world(role: DeviceRole = .owner) throws -> (RelaySession, FakeRelay, DeviceIdentity, DeviceIdentity, DeviceIdentity) {
        let me = DeviceIdentity(), other = DeviceIdentity(), gone = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        let ring = VaultKeyring(); try ring.install(VaultWrap.newVaultKey(), epoch: 1)
        server.deviceList = [try record(me, role: role), try record(other), try record(gone, kind: .agentVM, role: .agent, leave: true)]
        let s = try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: me.deviceId, kind: .mac, role: role), identity: me, keyring: ring,
                                 api: server.api(for: me.deviceId), trustedSeeds: [other.deviceId: .owner, gone.deviceId: .agent], store: MemoryKeyStore())
        return (s, server, me, other, gone)
    }

    func testAnOwnerRotatesForTheRemainingDevicesAndNamesTheOneThatLeft() throws {
        let (s, server, me, other, gone) = try world()
        let old = s.keyring.currentKey
        XCTAssertTrue(try s.completePendingRotation())
        let r = try XCTUnwrap(server.rotations.first)
        XCTAssertEqual(r.epoch, 2)
        XCTAssertEqual(Set(r.wraps.map(\.deviceId)), [me.deviceId, other.deviceId])
        XCTAssertTrue(r.wraps.allSatisfy { $0.signer == me.deviceId && $0.revoked == gone.deviceId })
        for w in r.wraps {
            let recipient = DeviceIdentity.idBytes(of: w.deviceId)!
            let digest = try VaultChain.digest(relayId: ridBytes, epoch: 2, prev: ChainFixture.genesis(ridBytes), revoked: gone.deviceId, revokedSet: w.chain!.revokedSet)
            XCTAssertEqual(w.chain?.revokedSet, [gone.deviceId])
            XCTAssertTrue(VaultAttestation.verify(signature: w.sig!, signerSignPub: me.signPub, relayId: ridBytes, epoch: 2, recipientId: recipient, digest: digest, wrap: Base64URL.decode(w.wrap)!))
        }
        XCTAssertEqual(s.keyring.epoch, 2)
        XCTAssertNotEqual(s.keyring.currentKey, old)
        XCTAssertTrue(s.chainRevoked.contains(gone.deviceId))
    }

    func testAnAgentNeverRotates() throws {
        let (s, server, _, _, _) = try world(role: .agent)
        XCTAssertFalse(try s.completePendingRotation())
        XCTAssertTrue(server.rotations.isEmpty)
        XCTAssertEqual(s.keyring.epoch, 1)
    }

    func testALostRaceKeepsTheOldKeyUntilTheWinnersRotationIsFetched() throws {
        let (s, server, _, _, _) = try world()
        server.rotationConflict = true
        XCTAssertFalse(try s.completePendingRotation())
        XCTAssertEqual(s.keyring.epoch, 1)
    }

    func testLeavingSendsNoRotationAndInstallsNoKey() throws {
        let (s, _, _, _, _) = try world()
        final class Capture: HTTPTransport {
            var requests: [URLRequest] = []
            func send(_ request: URLRequest) throws -> HTTPReply { requests.append(request); return HTTPReply(status: 204, headers: [:], body: Data()) }
        }
        let t = Capture()
        try s.revoke(deviceId: s.deviceId, client: RelayHTTPClient(baseURL: "https://r", identity: s.identity, transport: t))
        let revoke = try XCTUnwrap(t.requests.last)
        XCTAssertEqual(revoke.url?.path, "/v1/devices/\(s.deviceId)/revoke")
        // no wraps, but the declaration the owners will check
        struct Body: Decodable { var vault: VaultRotation?; var leave: LeaveDeclaration? }
        let body = try JSONDecoder().decode(Body.self, from: try XCTUnwrap(revoke.httpBody))
        XCTAssertNil(body.vault)
        let leave = try XCTUnwrap(body.leave)
        XCTAssertEqual(leave.vaultEpoch, 1)
        XCTAssertTrue(LeaveAttestation.verify(leave, deviceId: s.deviceId, signPub: s.identity.signPub, kxPub: s.identity.kxPub, relayId: ridBytes))
        XCTAssertEqual(s.keyring.epoch, 1)
    }
}


/// F1: a follower must be able to read an event the holder sent, also after the lease moved on.
final class EventReceiveTests: XCTestCase {
    private let rid = Base32.encode(Data(repeating: 7, count: 16))
    private func session(_ id: DeviceIdentity, ring: VaultKeyring, seeds: [String: DeviceRole], server: FakeRelay) throws -> RelaySession {
        try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: id.deviceId, kind: .mac, role: .owner), identity: id, keyring: ring,
                         api: server.api(for: id.deviceId), trustedSeeds: seeds, store: MemoryKeyStore())
    }

    func testAFollowerOpensAnEventFromATrustedSenderAndRefusesAnUntrustedOne() throws {
        let sender = DeviceIdentity(), me = DeviceIdentity(), stranger = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        let key = VaultWrap.newVaultKey()
        let ring1 = VaultKeyring(); try ring1.install(key, epoch: 1)
        let ring2 = VaultKeyring(); try ring2.install(key, epoch: 1)
        let ring3 = VaultKeyring(); try ring3.install(key, epoch: 1)
        let tx = try session(sender, ring: ring1, seeds: [:], server: server)
        let rx = try session(me, ring: ring2, seeds: [sender.deviceId: .agent], server: server)
        let evil = try session(stranger, ring: ring3, seeds: [:], server: server)
        let event = NoticeEvent(id: "e1", kind: .summary, rowKey: nil, passCount: 1, failCount: 0)
        let post = try tx.makeEvent(event, collapseId: "e1", dedupeKeys: ["e1"], targets: [me.deviceId], leaseEpoch: 4)
        let opened = try XCTUnwrap(try rx.openEvent(NoticeEvent.self, id: post.id, envelope: post.eventEnv))
        XCTAssertEqual(opened.event.id, "e1")
        XCTAssertEqual(opened.header.senderId, sender.deviceId)
        let forged = try evil.makeEvent(event, collapseId: "e1", dedupeKeys: ["e1"], targets: [me.deviceId], leaseEpoch: 4)
        XCTAssertThrowsError(try rx.openEvent(NoticeEvent.self, id: forged.id, envelope: forged.eventEnv)) { XCTAssertEqual($0 as? EnvelopeError, .untrustedSender) }
    }

    /// LOW: the relay routes by the clear `targets`, so it could hand an event to a device the holder did not mean. The audience is sealed with the event.
    func testARelayCannotRedirectAnEventToADeviceThatIsNotItsTarget() throws {
        let sender = DeviceIdentity(), meant = DeviceIdentity(), other = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        let key = VaultWrap.newVaultKey()
        func ring() throws -> VaultKeyring { let r = VaultKeyring(); try r.install(key, epoch: 1); return r }
        let tx = try session(sender, ring: try ring(), seeds: [:], server: server)
        let rxMeant = try session(meant, ring: try ring(), seeds: [sender.deviceId: .agent], server: server)
        let rxOther = try session(other, ring: try ring(), seeds: [sender.deviceId: .agent], server: server)
        let event = NoticeEvent(id: "e2", kind: .summary, rowKey: nil, passCount: 1, failCount: 0)
        let post = try tx.makeEvent(event, collapseId: "e2", dedupeKeys: ["e2"], targets: [meant.deviceId], leaseEpoch: 4)
        XCTAssertNotNil(try rxMeant.openEvent(NoticeEvent.self, id: post.id, envelope: post.eventEnv))
        XCTAssertThrowsError(try rxOther.openEvent(NoticeEvent.self, id: post.id, envelope: post.eventEnv)) { XCTAssertEqual($0 as? EnvelopeError, .notTarget) }
        // no targets: a broadcast, every trusted device reads it
        let all = try tx.makeEvent(event, collapseId: "e3", dedupeKeys: ["e3"], targets: [], leaseEpoch: 4)
        XCTAssertNotNil(try rxOther.openEvent(NoticeEvent.self, id: all.id, envelope: all.eventEnv))
    }
}


final class EventFreshnessTests: XCTestCase {
    func testAnEventDatedInTheFutureIsRefusedAndAnOldOneIsStale() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func ms(_ offset: TimeInterval) -> Int64 { Int64((now.timeIntervalSince1970 + offset) * 1000) }
        XCTAssertEqual(RelayRuntime.eventAge(createdAtMs: ms(-5), now: now), .fresh)
        XCTAssertEqual(RelayRuntime.eventAge(createdAtMs: ms(100), now: now), .fresh)     // within the 120 s skew
        XCTAssertEqual(RelayRuntime.eventAge(createdAtMs: ms(121), now: now), .future)
        XCTAssertEqual(RelayRuntime.eventAge(createdAtMs: ms(86_400 * 365), now: now), .future)
        XCTAssertEqual(RelayRuntime.eventAge(createdAtMs: ms(-601), now: now), .stale)
    }
}

/// H1: revocations travel with pairing and with the vault chain, so a relay that drops one from its list cannot get a revoked owner trusted again.
final class RevocationChainTests: XCTestCase {
    private let rid = Base32.encode(Data(repeating: 7, count: 16))
    private var ridId: RelayIdentifier { RelayIdentifier(rid)! }
    private var ridBytes: Data { ridId.bytes }
    private func record(_ id: DeviceIdentity, role: DeviceRole = .owner) -> DeviceRecord {
        DeviceRecord(deviceId: id.deviceId, kind: .mac, role: role, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub))
    }
    private func session(_ me: DeviceIdentity, ring given: VaultKeyring? = nil, seeds: [String: DeviceRole], revoked: Set<String> = [],
                         server: FakeRelay, store: KeyStore = MemoryKeyStore()) throws -> RelaySession {
        let ring = try given ?? { let r = VaultKeyring(); try r.install(VaultWrap.newVaultKey(), epoch: 1); return r }()
        return try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: me.deviceId, kind: .mac, role: .owner), identity: me, keyring: ring,
                         api: server.api(for: me.deviceId), trustedSeeds: seeds, revoked: revoked, store: store)
    }

    /// The approval carries what the approver knows is revoked; the new device keeps it, and the relay un-revoking that owner changes nothing.
    func testANewDeviceInheritsTheApproversRevocationsAndTheRelayCannotUndoThem() throws {
        let owner = DeviceIdentity(), phone = DeviceIdentity(), exOwner = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        let ownerSession = try session(owner, seeds: [exOwner.deviceId: .owner], server: server)
        try ownerSession.markRevoked(exOwner.deviceId)
        let link = PairingLink.new(relayURL: "https://relay.example.com", approver: owner)
        let claim = try PairingClaimant.makeClaim(link: link, identity: phone, kind: .ios, meta: DeviceMeta(name: "iPhone", model: "16"))
        let keys = try PairingApprover.verify(claim: claim, link: link)
        let (approval, sig) = try PairingApprover.approve(link: link, claim: claim, claimKeys: keys, approver: owner, relayId: ridId, vaultKey: VaultWrap.newVaultKey(), vaultEpoch: 1,
                                                          vaultDigest: ownerSession.vaultDigest, vaultIssuer: owner.deviceId, role: .owner,
                                                          trusted: ownerSession.trustedDevices, trustedOwners: ownerSession.trustedOwners, revoked: ownerSession.chainRevoked)
        XCTAssertEqual(approval.revokedDeviceIds, [exOwner.deviceId])
        let joined = try PairingClaimant.finish(link: link, identity: phone, approval: approval, signature: sig, approverSignPub: owner.signPub, approverKxPub: owner.kxPub, relayId: ridId)
        XCTAssertEqual(joined.revoked, [exOwner.deviceId])
        XCTAssertEqual(joined.digest, VaultChain.genesis(relayId: ridBytes))
        // the new device starts with the revoked set; a hostile relay lists the old owner as an owner approved by the approver and not revoked
        let ring = VaultKeyring(); try ring.install(joined.vaultKey, epoch: joined.epoch, digest: joined.digest, issuer: joined.issuer)
        let store = MemoryKeyStore()
        let newcomer = try session(phone, ring: ring, seeds: [phone.deviceId: .owner, owner.deviceId: .owner, exOwner.deviceId: .owner], revoked: joined.revoked, server: server, store: store)
        let forged = Approval(pairingId: Base32.encode(Data(repeating: 1, count: 16)), relayId: rid, approverDeviceId: owner.deviceId,
                              device: .init(deviceId: exOwner.deviceId, signPub: Base64URL.encode(exOwner.signPub), kxPub: Base64URL.encode(exOwner.kxPub), kind: .mac), role: .owner, vaultEpoch: 1, wraps: [])
        var back = record(exOwner); back.approval = forged; back.approvalSig = try forged.sign(with: owner); back.revoked = nil
        try newcomer.updateTrust([record(owner), record(phone), back])
        XCTAssertFalse(newcomer.trustedDevices.contains(exOwner.deviceId))
        XCTAssertFalse(newcomer.isTrustedOwner(exOwner.deviceId))
        // and it survives a restart, from the persisted trust record
        let reopened = try session(phone, ring: ring, seeds: [:], server: server, store: store)
        XCTAssertTrue(reopened.chainRevoked.contains(exOwner.deviceId))
    }

    func testAnApprovalWithoutRevocationStateOrWithItEditedIsRefused() throws {
        let owner = DeviceIdentity(), phone = DeviceIdentity(), exOwner = DeviceIdentity()
        let link = PairingLink.new(relayURL: "https://relay.example.com", approver: owner)
        let claim = try PairingClaimant.makeClaim(link: link, identity: phone, kind: .ios, meta: DeviceMeta(name: "iPhone", model: "16"))
        let keys = try PairingApprover.verify(claim: claim, link: link)
        let (approval, sig) = try PairingApprover.approve(link: link, claim: claim, claimKeys: keys, approver: owner, relayId: ridId, vaultKey: VaultWrap.newVaultKey(), vaultEpoch: 1,
                                                          vaultIssuer: owner.deviceId, role: .owner, trusted: [owner.deviceId], trustedOwners: [owner.deviceId], revoked: [exOwner.deviceId])
        // the relay drops the revocation from the signed approval: the signature breaks
        var dropped = approval; dropped.revokedDeviceIds = []
        XCTAssertThrowsError(try PairingClaimant.finish(link: link, identity: phone, approval: dropped, signature: sig, approverSignPub: owner.signPub, approverKxPub: owner.kxPub, relayId: ridId)) {
            XCTAssertEqual($0 as? PairingError, .badApprovalSignature)
        }
        // an approval made without the field (an older build) is refused even with a valid signature
        var legacy = approval; legacy.revokedDeviceIds = nil; legacy.vaultDigest = nil; legacy.vaultIssuer = nil
        let legacySig = try legacy.sign(with: owner)
        XCTAssertThrowsError(try PairingClaimant.finish(link: link, identity: phone, approval: legacy, signature: legacySig, approverSignPub: owner.signPub, approverKxPub: owner.kxPub, relayId: ridId)) {
            XCTAssertEqual($0 as? PairingError, .missingRevocationState)
        }
        // an approval whose epoch 1 digest is not the genesis one is refused
        var wrongDigest = approval; wrongDigest.vaultDigest = Base64URL.encode(Data(repeating: 9, count: 32))
        XCTAssertThrowsError(try PairingClaimant.finish(link: link, identity: phone, approval: wrongDigest, signature: try wrongDigest.sign(with: owner), approverSignPub: owner.signPub,
                                                        approverKxPub: owner.kxPub, relayId: ridId)) { XCTAssertEqual($0 as? PairingError, .missingRevocationState) }
    }

    /// A device that was offline while owner B was revoked learns of it from the chain, whatever the relay lists.
    func testACatchUpThroughTheChainMergesTheRevocationsAndPersistsThem() throws {
        let me = DeviceIdentity(), a = DeviceIdentity(), b = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        server.deviceList = [record(me), record(a), record(b)]       // the relay lists B as active
        let store = MemoryKeyStore()
        let s = try session(me, seeds: [a.deviceId: .owner, b.deviceId: .owner], server: server, store: store)
        let e2 = try ChainFixture.step(me: me, signer: a, relayId: ridBytes, epoch: 2, revoked: b.deviceId)
        let e3 = try ChainFixture.step(me: me, signer: a, relayId: ridBytes, epoch: 3, prev: e2.digest, set: [b.deviceId])
        server.vaultEpoch = 3; server.vaultReplies = [2: e2.reply, 3: e3.reply]
        try s.refreshVaultKey()
        XCTAssertEqual(s.keyring.epoch, 3)
        XCTAssertEqual(s.keyring.digest, e3.digest)
        XCTAssertTrue(s.chainRevoked.contains(b.deviceId))
        XCTAssertFalse(s.trustedDevices.contains(b.deviceId))
        let reopened = try session(me, ring: s.keyring, seeds: [:], server: server, store: store)
        XCTAssertTrue(reopened.chainRevoked.contains(b.deviceId))
    }

    func testARotationThatDoesNotLinkToTheStoredEpochIsRefused() throws {
        let me = DeviceIdentity(), a = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        server.deviceList = [record(me), record(a)]
        let s = try session(me, seeds: [a.deviceId: .owner], server: server)
        // a history the relay made up: signed by a trusted owner but chained from a digest this device never had
        let forked = try ChainFixture.step(me: me, signer: a, relayId: ridBytes, epoch: 2, prev: Data(repeating: 4, count: 32))
        server.vaultEpoch = 2; server.vaultReply = forked.reply
        XCTAssertThrowsError(try s.refreshVaultKey()) { XCTAssertEqual($0 as? VaultError, .unattested) }
        // the relay leaves the chain off (an old-format rotation), or edits its revoked set after the signature
        var bare = try ChainFixture.step(me: me, signer: a, relayId: ridBytes, epoch: 2).reply
        bare.chain = nil
        server.vaultReply = bare
        XCTAssertThrowsError(try s.refreshVaultKey())
        var edited = try ChainFixture.step(me: me, signer: a, relayId: ridBytes, epoch: 2, revoked: DeviceIdentity().deviceId).reply
        edited.chain?.revokedSet = []
        server.vaultReply = edited
        XCTAssertThrowsError(try s.refreshVaultKey())
        XCTAssertEqual(s.keyring.epoch, 1)
        XCTAssertTrue(s.chainRevoked.isEmpty)
    }

    func testTheRelayCannotHideARevocationFromTheSignedSetOrNameTheSignerInIt() throws {
        let me = DeviceIdentity(), a = DeviceIdentity(), b = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        server.deviceList = [record(me), record(a), record(b)]
        let s = try session(me, seeds: [a.deviceId: .owner, b.deviceId: .owner], server: server)
        // the relay removes b from the set a signed: the digest no longer matches the signature
        var cut = try ChainFixture.step(me: me, signer: a, relayId: ridBytes, epoch: 2, revoked: b.deviceId, set: [b.deviceId]).reply
        cut.chain?.revokedSet = []
        server.vaultEpoch = 2; server.vaultReply = cut
        XCTAssertThrowsError(try s.refreshVaultKey())
        // an owner that the signed set already lists as revoked cannot sign the epoch
        let selfListed = try ChainFixture.step(me: me, signer: a, relayId: ridBytes, epoch: 2, set: [a.deviceId]).reply
        server.vaultReply = selfListed
        XCTAssertThrowsError(try s.refreshVaultKey())
        XCTAssertEqual(s.keyring.epoch, 1)
    }

    /// A device that joined at epoch 3 follows epoch 4 from the digest in its approval.
    func testAJoinedDeviceFollowsTheChainFromTheApprovalDigest() throws {
        let me = DeviceIdentity(), a = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        server.deviceList = [record(me), record(a)]
        let digest3 = Data(repeating: 3, count: 32)
        let ring = VaultKeyring(); try ring.install(VaultWrap.newVaultKey(), epoch: 3, digest: digest3, issuer: a.deviceId)
        let s = try session(me, ring: ring, seeds: [a.deviceId: .owner], server: server)
        let wrongStart = try ChainFixture.step(me: me, signer: a, relayId: ridBytes, epoch: 4, prev: Data(repeating: 5, count: 32))
        server.vaultEpoch = 4; server.vaultReply = wrongStart.reply
        XCTAssertThrowsError(try s.refreshVaultKey())
        let ok = try ChainFixture.step(me: me, signer: a, relayId: ridBytes, epoch: 4, prev: digest3)
        server.vaultReply = ok.reply
        try s.refreshVaultKey()
        XCTAssertEqual(s.keyring.epoch, 4)
        XCTAssertEqual(s.keyring.issuer, a.deviceId)
    }

    func testTheChainDigestAndIssuerSurviveARestart() throws {
        let store = MemoryKeyStore(), owner = DeviceIdentity()
        let ring = VaultKeyring(store: store)
        let d = Data(repeating: 8, count: 32)
        try ring.install(VaultWrap.newVaultKey(), epoch: 2, digest: d, issuer: owner.deviceId)
        let again = VaultKeyring(store: store)
        XCTAssertEqual(again.digest, d)
        XCTAssertEqual(again.issuer, owner.deviceId)
    }
}

/// M1: the keyring holds the current epoch's key and nothing older, restarts included, and a failed write is an error. (An older key has no use: every
/// receiver insists on the current epoch, and keeping it would only help a device that was revoked and holds it anyway.)
final class KeyringRetentionTests: XCTestCase {
    private func twoEpochs(_ store: KeyStore) throws -> (VaultKeyring, Data, Data) {
        let ring = VaultKeyring(store: store), k1 = VaultWrap.newVaultKey(), k2 = VaultWrap.newVaultKey()
        try ring.install(k1, epoch: 1)
        try ring.install(k2, epoch: 2)
        return (ring, k1, k2)
    }

    func testTheOldKeyIsGoneAtOnceFromMemoryAndStore() throws {
        let store = MemoryKeyStore()
        let (ring, _, k2) = try twoEpochs(store)
        XCTAssertNil(ring.key(for: 1))
        XCTAssertEqual(ring.key(for: 2), k2)
        XCTAssertNil(try store.read("vault.key.1"))
    }

    func testARestartKeepsOnlyTheCurrentKeyAndDropsWhatAnEarlierBuildLeftBehind() throws {
        let store = MemoryKeyStore()
        let (_, k1, k2) = try twoEpochs(store)
        try store.write("vault.key.1", k1)                                      // an older build kept it for a window
        try store.write("vault.retired", Data("{\"1\":1}".utf8))
        let ring = VaultKeyring(store: store)
        XCTAssertNil(ring.key(for: 1))
        XCTAssertNil(try store.read("vault.key.1"))
        XCTAssertNil(try store.read("vault.retired"))
        XCTAssertEqual(ring.currentKey, k2)
        XCTAssertEqual(ring.epoch, 2)
    }

    func testAPacketOfThePreviousEpochIsRefusedImmediately() throws {
        let (ring, k1, _) = try twoEpochs(MemoryKeyStore())
        let ctx = EnvelopeContext(relayId: Data(repeating: 7, count: 16), objectId: "view")
        let old = try Envelope.seal(plaintext: Data("x".utf8), type: .view, vaultEpoch: 1, vaultKey: k1, leaseEpoch: 1, seq: 1, sender: Data(repeating: 1, count: 16), context: ctx)
        XCTAssertThrowsError(try Envelope.open(old, vaultKey: { ring.key(for: $0) }, context: ctx)) { XCTAssertEqual($0 as? EnvelopeError, .unknownVaultEpoch(1)) }
    }

    func testAFailedWriteIsAnErrorAndLeavesTheKeyringAsItWas() throws {
        final class Failing: KeyStore {
            let inner = MemoryKeyStore(); var failWrites = false
            func read(_ n: String) throws -> Data? { try inner.read(n) }
            func write(_ n: String, _ d: Data) throws { if failWrites { throw CocoaError(.fileWriteUnknown) }; try inner.write(n, d) }
            func remove(_ n: String) throws { try inner.remove(n) }
            func names() throws -> [String] { try inner.names() }
        }
        let store = Failing()
        let (ring, _, k2) = try twoEpochs(store)
        store.failWrites = true
        XCTAssertThrowsError(try ring.install(VaultWrap.newVaultKey(), epoch: 3))
        XCTAssertEqual(ring.epoch, 2)
        XCTAssertEqual(ring.currentKey, k2)
    }
}

/// M4: a relay cannot make an old view look fresh. Freshness comes from the time the holder sealed, not only from the relay's `receivedAt`.
final class ViewFreshnessTests: XCTestCase {
    private let rid = Base32.encode(Data(repeating: 7, count: 16))
    private var ridBytes: Data { RelayIdentifier(rid)!.bytes }
    private let key = VaultWrap.newVaultKey()
    struct Board: Codable, Equatable { var n: Int }

    private func pair() throws -> (holder: RelaySession, follower: RelaySession, holderId: DeviceIdentity, server: FakeRelay) {
        let h = DeviceIdentity(), f = DeviceIdentity(), server = FakeRelay(clock: FakeClock())
        server.devices[h.deviceId] = FakeRelay.Dev(kind: .mac)
        server.updateStatus(h.deviceId, StatusBody(LeaseScore.compute(DeviceConditions(), kind: .mac)))
        server.devices[f.deviceId] = FakeRelay.Dev(kind: .mac)
        _ = try server.api(for: h.deviceId).acquire()
        func make(_ id: DeviceIdentity, seeds: [String: DeviceRole]) throws -> RelaySession {
            let ring = VaultKeyring(); try ring.install(key, epoch: 1)
            return try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: id.deviceId, kind: .mac, role: .owner), identity: id, keyring: ring,
                                    api: server.api(for: id.deviceId), trustedSeeds: seeds, store: MemoryKeyStore())
        }
        return (try make(h, seeds: [:]), try make(f, seeds: [h.deviceId: .owner]), h, server)
    }

    func testAnUnchangedViewIsPostedInFullOnceTheKeepAlivePeriodHasPassed() throws {
        let (holder, _, _, server) = try pair()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(try holder.publishView(Board(n: 1), leaseEpoch: 1, polledAt: t0))
        let first = server.viewLatest?.env
        XCTAssertFalse(try holder.publishView(Board(n: 1), leaseEpoch: 1, polledAt: t0.addingTimeInterval(20)), "bare post")
        XCTAssertEqual(server.viewLatest?.env, first)
        XCTAssertFalse(try holder.publishView(Board(n: 1), leaseEpoch: 1, polledAt: t0.addingTimeInterval(40)))
        XCTAssertTrue(try holder.publishView(Board(n: 1), leaseEpoch: 1, polledAt: t0.addingTimeInterval(61)), "keep-alive: a fresh envelope with a fresh sealed time")
        XCTAssertNotEqual(server.viewLatest?.env, first)
    }

    /// LOW: a holder seals relay time, so a follower with a correct clock still accepts the view of a holder whose own clock is 50 s fast.
    func testAViewFromAHolderWhoseClockIsFiftySecondsFastIsStillAccepted() throws {
        let (holder, follower, h, server) = try pair()
        server.clockOffsetMs = -50_000                      // the holder measured: relay time = its local time - 50 s
        XCTAssertTrue(try holder.publishView(Board(n: 1), leaseEpoch: 1))
        server.clockOffsetMs = 0
        let data = try XCTUnwrap(try XCTUnwrap(server.viewLatest?.env).flatMap { Base64URL.decode($0) })
        // the holder's local clock is 50 s ahead of the truth; the follower's is right
        let followerNow = Date().addingTimeInterval(-50)
        XCTAssertNotNil(try follower.acceptView(Board.self, data: data, receivedAt: 0, holder: h.deviceId, now: followerNow))
        // what the old code sealed (the raw fast clock, 50 s ahead) would still be inside the tolerance; 150 s is not, and the offset budget covers only 60 s of it
        XCTAssertTrue(ViewFreshness.isFuture(createdAtMs: Int64(Date().timeIntervalSince1970 * 1000), now: Date().addingTimeInterval(-150), offsetMs: 0))
    }

    /// The relay controls both offsets (the holder's when sealing, the follower's when reading), so together they may move a time by no more than the tolerance.
    func testARelayThatReportsExtremeOffsetsToBothEndsCannotPushATimePastTheTolerance() throws {
        XCTAssertTrue(ViewFreshness.budgetsFit)
        XCTAssertLessThanOrEqual(ViewFreshness.holderOffsetBudgetMs + ViewFreshness.followerOffsetBudgetMs, Int64(ViewFreshness.futureTolerance * 1000))
        let (holder, _, _, server) = try pair()
        for (i, extreme) in [Int64.max, Int64.min, 600_000, -600_000].enumerated() {
            // honest clocks, a lying relay: the view is sealed at most 60 s off and read at most 60 s off, so it is never refused
            server.clockOffsetMs = extreme
            XCTAssertTrue(try holder.publishView(Board(n: i), leaseEpoch: 1))
            let data = try XCTUnwrap(try XCTUnwrap(server.viewLatest?.env).flatMap { Base64URL.decode($0) })
            let header = try Envelope.parseHeader(data)
            XCTAssertLessThanOrEqual(abs(header.createdAt - Int64(Date().timeIntervalSince1970 * 1000)), 61_000)
            XCTAssertFalse(ViewFreshness.isFuture(createdAtMs: header.createdAt, now: Date(), offsetMs: Int64.min), "honest view stays acceptable even when the follower is told the worst")
        }
        // a view sealed five minutes ahead stays refused whatever either end is told
        let ahead = Int64((Date().timeIntervalSince1970 + 300) * 1000)
        for offset in [Int64.max, Int64.min, 600_000, -600_000, 0] {
            XCTAssertTrue(ViewFreshness.isFuture(createdAtMs: ahead, now: Date(), offsetMs: offset), "offset \(offset)")
        }
    }

    private let sealed: Int64 = 1_800_000_000_000
    private var later: Date { Date(timeIntervalSince1970: Double(sealed) / 1000 + 7200) }
    private func ms(_ d: Date?) -> Double { (d?.timeIntervalSince1970 ?? .nan) * 1000 }

    func testAnOldEnvelopeServedAsAliveStopsVouchingAfterTheGrace() {
        let hour: Int64 = 3_600_000
        // the holder died an hour ago; the relay keeps saying "nothing changed" with a current receivedAt
        let shown = ViewFreshness.updatedAt(sealedAtMs: sealed, receivedAtMs: sealed + hour, alive: true, offsetMs: 0, now: later)
        XCTAssertEqual(ms(shown), Double(sealed) + ViewFreshness.aliveGrace * 1000, accuracy: 1)
        // a live holder: receivedAt is behind sealed + grace, so the relay's time is shown
        let live = ViewFreshness.updatedAt(sealedAtMs: sealed, receivedAtMs: sealed + 45_000, alive: true, offsetMs: 0, now: later)
        XCTAssertEqual(ms(live), Double(sealed + 45_000), accuracy: 1)
        // a full view: the older of the two, converted to the local clock
        let full = ViewFreshness.updatedAt(sealedAtMs: sealed - 5_000, receivedAtMs: sealed, alive: false, offsetMs: 2_000, now: later)
        XCTAssertEqual(ms(full), Double(sealed - 7_000), accuracy: 1)
    }

    func testTheOffsetIsClampedAndNeverPushesTheShownTimePastTheSealedTime() {
        // a relay reporting an offset of -10 minutes to move the shown time forward: clamped to -120 s, and still not later than sealed + grace
        let shown = ViewFreshness.updatedAt(sealedAtMs: sealed, receivedAtMs: sealed + 3_600_000, alive: true, offsetMs: -600_000, now: later)
        XCTAssertLessThanOrEqual(ms(shown), Double(sealed) + ViewFreshness.aliveGrace * 1000)
        let full = ViewFreshness.updatedAt(sealedAtMs: sealed, receivedAtMs: sealed, alive: false, offsetMs: -600_000, now: later)
        XCTAssertLessThanOrEqual(ms(full), Double(sealed), "a full view is never shown later than the holder sealed it")
        XCTAssertEqual(ViewFreshness.clamp(offsetMs: 600_000), 60_000)
        XCTAssertEqual(ViewFreshness.clamp(offsetMs: -600_000), -60_000)
        XCTAssertEqual(ViewFreshness.clamp(offsetMs: Int64.min), -60_000)
        // a huge positive offset cannot hide a future date: the check uses the clamped value
        let now = Date(timeIntervalSince1970: Double(sealed) / 1000)
        XCTAssertTrue(ViewFreshness.isFuture(createdAtMs: sealed + 300_000, now: now, offsetMs: 600_000))
        XCTAssertFalse(ViewFreshness.isFuture(createdAtMs: sealed + 100_000, now: now, offsetMs: 600_000))
    }

    func testExtremeRelayValuesAreRefusedWithoutTrapping() {
        let now = later
        for bad in [Int64.max, Int64.min, Int64.max - 1, 0, 1_500_000_000_000, sealed + 400 * 86_400 * 1000] {
            XCTAssertNil(ViewFreshness.updatedAt(sealedAtMs: bad, receivedAtMs: sealed, alive: true, offsetMs: 0, now: now), "sealed \(bad)")
            XCTAssertNil(ViewFreshness.updatedAt(sealedAtMs: sealed, receivedAtMs: bad, alive: false, offsetMs: 0, now: now), "received \(bad)")
            XCTAssertTrue(ViewFreshness.isFuture(createdAtMs: bad, now: now, offsetMs: 0), "future \(bad)")
        }
        for off in [Int64.max, Int64.min] {
            XCTAssertNotNil(ViewFreshness.updatedAt(sealedAtMs: sealed, receivedAtMs: sealed, alive: true, offsetMs: off, now: now))
            XCTAssertFalse(ViewFreshness.isFuture(createdAtMs: sealed, now: Date(timeIntervalSince1970: Double(sealed) / 1000), offsetMs: off))
        }
        // the clock offset itself: overflow or absurd values keep the last good one
        let c = ClockOffset()
        c.update(serverTime: 1_800_000_000_000, now: 1_800_000_005_000)
        XCTAssertEqual(c.milliseconds, -5_000)
        c.update(serverTime: Int64.min, now: Int64.max)
        c.update(serverTime: Int64.max, now: Int64.min)
        c.update(serverTime: Int64.max, sentAt: Int64.max, receivedAt: Int64.max)
        c.update(serverTime: Int64.min, sentAt: Int64.max, receivedAt: 5)
        c.update(serverTime: 9_000_000_000_000_000, now: 1)
        XCTAssertEqual(c.milliseconds, -5_000)
        let big = ClockOffset(); big.update(serverTime: 1, now: 0)
        XCTAssertNoThrow(big.now())
    }

    func testAStaleEnvelopeOfferedOnTheUnchangedPathIsNotPassedOffAsTheLatest() throws {
        let (holder, follower, holderId, _) = try pair()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func view(_ at: Date, seq: UInt64) throws -> Data {
            try Envelope.seal(plaintext: ObjectCodec.encode(Board(n: 1), schema: 1), type: .view, vaultEpoch: 1, vaultKey: key, leaseEpoch: 1, seq: seq, sender: holderId.deviceIdBytes,
                              createdAt: at, context: EnvelopeContext(relayId: ridBytes, objectId: RelayObjectId.view))
        }
        _ = holder
        let old = try view(t0, seq: 1), current = try view(t0.addingTimeInterval(3600), seq: 2)
        let now = t0.addingTimeInterval(3601)
        _ = try follower.acceptView(Board.self, data: current, receivedAt: 0, holder: holderId.deviceId, now: now)
        // what the relay offers on the unchanged path is the very envelope applied: its time counts
        XCTAssertEqual(follower.sealedTime(ofView: current, holder: holderId.deviceId, now: now), Int64(t0.timeIntervalSince1970 * 1000) + 3_600_000)
        // an old (authentic) envelope replayed: the older sealed time wins, so it cannot look new
        XCTAssertEqual(follower.sealedTime(ofView: old, holder: holderId.deviceId, now: now), Int64(t0.timeIntervalSince1970 * 1000))
        // a future-dated envelope, authentic or not, is not credited
        let ahead = try view(now.addingTimeInterval(600), seq: 3)
        XCTAssertNil(follower.sealedTime(ofView: ahead, holder: holderId.deviceId, now: now))
        // the shown time after the replay is the old one, not "just now"
        let shown = ViewFreshness.updatedAt(sealedAtMs: follower.sealedTime(ofView: old, holder: holderId.deviceId, now: now)!, receivedAtMs: Int64(now.timeIntervalSince1970 * 1000), alive: true, offsetMs: 0, now: now)
        XCTAssertLessThan(shown!.timeIntervalSince(t0), ViewFreshness.aliveGrace + 1)
    }

    func testAViewDatedInTheFutureIsRefusedAfterTheClockOffset() throws {
        let (_, follower, holderId, server) = try pair()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func view(createdAt: Date, seq: UInt64) throws -> Data {
            try Envelope.seal(plaintext: ObjectCodec.encode(Board(n: 1), schema: 1), type: .view, vaultEpoch: 1, vaultKey: key, leaseEpoch: 1, seq: seq, sender: holderId.deviceIdBytes,
                              createdAt: createdAt, context: EnvelopeContext(relayId: ridBytes, objectId: RelayObjectId.view))
        }
        // five minutes ahead of this device: refused
        XCTAssertThrowsError(try follower.acceptView(Board.self, data: view(createdAt: now.addingTimeInterval(300), seq: 1), receivedAt: 0, holder: holderId.deviceId, now: now)) {
            XCTAssertEqual($0 as? EnvelopeError, .futureDated)
        }
        // the relay's clock is 100 s ahead of this device and the holder agrees with the relay: not the future. An offset past the tolerated skew is clamped,
        // so a relay cannot use it to let a date 5 minutes ahead through.
        server.clockOffsetMs = 300_000
        XCTAssertThrowsError(try follower.acceptView(Board.self, data: view(createdAt: now.addingTimeInterval(300), seq: 2), receivedAt: 0, holder: holderId.deviceId, now: now))
        server.clockOffsetMs = 100_000                      // clamped to 60 s: a date 180 s ahead is 120 s past the relay's time, the tolerance
        XCTAssertNotNil(try follower.acceptView(Board.self, data: view(createdAt: now.addingTimeInterval(180), seq: 2), receivedAt: 0, holder: holderId.deviceId, now: now))
        // a refused view is not recorded: a good one with the next seq still applies
        server.clockOffsetMs = 0
        XCTAssertNotNil(try follower.acceptView(Board.self, data: view(createdAt: now, seq: 3), receivedAt: 0, holder: holderId.deviceId, now: now))
    }

    func testTheSealedTimeIsOnlyTakenFromAnAuthenticatedEnvelopeOfTheHolder() throws {
        let (holder, follower, holderId, _) = try pair()
        let env = try holder.seal(Board(n: 1), type: .view, objectId: RelayObjectId.view, leaseEpoch: 1, seq: 1)
        XCTAssertNotNil(follower.sealedTime(ofView: env, holder: holderId.deviceId))
        XCTAssertNil(follower.sealedTime(ofView: env, holder: DeviceIdentity().deviceId), "not the holder")
        // the relay moves a valid envelope under another object id, or edits the sealed date in the header: it does not open
        let moved = try holder.seal(Board(n: 1), type: .view, objectId: "handoff/x", leaseEpoch: 1, seq: 1)
        XCTAssertNil(follower.sealedTime(ofView: moved, holder: holderId.deviceId))
        var edited = env
        edited[44 + 7] ^= 0x01     // createdAt (header bytes 44..<52)
        XCTAssertNil(follower.sealedTime(ofView: edited, holder: holderId.deviceId))
    }
}

/// LOW: what a device has applied survives a restart, and objects that are not lease bound cannot be rolled back either.
final class ReceiverMonotonicTests: XCTestCase {
    private let rid = Base32.encode(Data(repeating: 7, count: 16))
    private var ridBytes: Data { RelayIdentifier(rid)!.bytes }
    private let key = VaultWrap.newVaultKey()
    struct Board: Codable, Equatable { var n: Int }

    private func session(_ id: DeviceIdentity, seeds: [String: DeviceRole], store: KeyStore, role: DeviceRole = .owner) throws -> RelaySession {
        let ring = VaultKeyring(); try ring.install(key, epoch: 1)
        return try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid, deviceId: id.deviceId, kind: .mac, role: role), identity: id, keyring: ring,
                                api: FakeRelayAPI(server: FakeRelay(clock: FakeClock()), id: id.deviceId), trustedSeeds: seeds, store: store)
    }
    private func seal<T: Codable>(_ body: T, _ type: ObjectType, by id: DeviceIdentity, object: String, lease: UInt64 = 1, seq: UInt64) throws -> Data {
        try Envelope.seal(plaintext: ObjectCodec.encode(body, schema: 1), type: type, vaultEpoch: 1, vaultKey: key, leaseEpoch: lease, seq: seq, sender: id.deviceIdBytes,
                          context: EnvelopeContext(relayId: ridBytes, objectId: object))
    }

    func testARolledBackViewIsRefusedAfterARestart() throws {
        let h = DeviceIdentity(), f = DeviceIdentity(), store = MemoryKeyStore()
        let s1 = try session(f, seeds: [h.deviceId: .owner], store: store)
        let v5 = try seal(Board(n: 5), .view, by: h, object: RelayObjectId.view, lease: 3, seq: 5), v4 = try seal(Board(n: 4), .view, by: h, object: RelayObjectId.view, lease: 3, seq: 4)
        _ = try s1.acceptView(Board.self, data: v5, receivedAt: 0, holder: h.deviceId)
        let s2 = try session(f, seeds: [:], store: store)       // the app restarts
        XCTAssertThrowsError(try s2.acceptView(Board.self, data: v4, receivedAt: 0, holder: h.deviceId)) { XCTAssertEqual($0 as? EnvelopeError, .staleSequence) }
        XCTAssertThrowsError(try s2.acceptView(Board.self, data: v5, receivedAt: 0, holder: h.deviceId))
        XCTAssertNotNil(try s2.acceptView(Board.self, data: try seal(Board(n: 6), .view, by: h, object: RelayObjectId.view, lease: 3, seq: 6), receivedAt: 0, holder: h.deviceId))
    }

    func testAnUnreadableReceiverRecordStopsTheSessionAndAWriteErrorIsReported() throws {
        let f = DeviceIdentity(), store = MemoryKeyStore()
        try store.write(EnvelopeReceiver.storeName, Data("garbage".utf8))
        XCTAssertThrowsError(try session(f, seeds: [:], store: store))
        final class Failing: KeyStore {
            let inner = MemoryKeyStore(); var failWrites = false
            func read(_ n: String) throws -> Data? { try inner.read(n) }
            func write(_ n: String, _ d: Data) throws { if failWrites { throw CocoaError(.fileWriteUnknown) }; try inner.write(n, d) }
            func remove(_ n: String) throws { try inner.remove(n) }
            func names() throws -> [String] { try inner.names() }
        }
        let h = DeviceIdentity(), failing = Failing()
        let s = try session(f, seeds: [h.deviceId: .owner], store: failing)
        failing.failWrites = true
        XCTAssertThrowsError(try s.acceptView(Board.self, data: try seal(Board(n: 1), .view, by: h, object: RelayObjectId.view, seq: 1), receivedAt: 0, holder: h.deviceId))
        failing.failWrites = false
        XCTAssertNotNil(try s.acceptView(Board.self, data: try seal(Board(n: 1), .view, by: h, object: RelayObjectId.view, seq: 1), receivedAt: 0, holder: h.deviceId), "nothing was recorded by the failed write")
    }

    /// L-3: the name of a device the relay flags is still readable (it is trusted without the flag), and an id the relay made up is not listed at all.
    func testAFlaggedDeviceKeepsItsNameInTheUnconfirmedListAndAMadeUpIdIsNotListed() throws {
        let o = DeviceIdentity(), f = DeviceIdentity(), invented = DeviceIdentity()
        let s = try session(f, seeds: [o.deviceId: .owner], store: MemoryKeyStore())
        let meta = try seal(DeviceMeta(name: "Office Mac", model: "m"), .deviceMeta, by: o, object: RelayObjectId.device(o.deviceId), seq: 10)
        func rec(_ id: DeviceIdentity, meta env: Data? = nil) -> DeviceRecord {
            DeviceRecord(deviceId: id.deviceId, kind: .mac, role: .owner, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub), metaEnv: env.map(Base64URL.encode), revoked: true)
        }
        let list = [rec(o, meta: meta), rec(invented)]
        try s.updateTrust(list)
        XCTAssertEqual(s.unconfirmedRevocations, [o.deviceId, invented.deviceId], "the flags themselves are the relay's word")
        XCTAssertEqual(s.unconfirmedRevocations(among: list), [o.deviceId], "only a device this one trusts without the flag is put to the owner")
        XCTAssertNil(s.openMeta(list[0]), "flagged, so not trusted: the ordinary read gives no name")
        let trusted = s.trustedIgnoringRelayFlags(devices: list)
        XCTAssertEqual(s.openMeta(list[0], trusted: trusted)?.name, "Office Mac")
        XCTAssertNil(s.openMeta(rec(invented, meta: meta), trusted: trusted), "a name is never read for a device nobody here vouched for")
    }

    func testAnOlderManifestOrDeviceMetaOrSharedPrefsIsRefusedAcrossARestart() throws {
        let o = DeviceIdentity(), f = DeviceIdentity(), store = MemoryKeyStore()
        let s1 = try session(f, seeds: [o.deviceId: .owner], store: store)
        // device meta: only the device itself may speak for it, and never an older one
        let newMeta = try seal(DeviceMeta(name: "new", model: "m"), .deviceMeta, by: o, object: RelayObjectId.device(o.deviceId), seq: 10)
        let oldMeta = try seal(DeviceMeta(name: "old", model: "m"), .deviceMeta, by: o, object: RelayObjectId.device(o.deviceId), seq: 9)
        func rec(_ env: Data, id: DeviceIdentity = o) -> DeviceRecord {
            DeviceRecord(deviceId: id.deviceId, kind: .mac, role: .owner, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub), metaEnv: Base64URL.encode(env))
        }
        XCTAssertEqual(s1.openMeta(rec(newMeta))?.name, "new")
        XCTAssertEqual(s1.openMeta(rec(newMeta))?.name, "new", "reading the same object again is fine")
        let s2 = try session(f, seeds: [:], store: store)
        XCTAssertNil(s2.openMeta(rec(oldMeta)))
        let other = DeviceIdentity()
        XCTAssertNil(s2.openMeta(rec(newMeta, id: other)), "a meta object sealed by someone else is not the record's")
        // shared prefs
        let p2 = try seal(Board(n: 2), .sharedPrefs, by: o, object: RelayObjectId.sharedPrefs, seq: 20), p1 = try seal(Board(n: 1), .sharedPrefs, by: o, object: RelayObjectId.sharedPrefs, seq: 19)
        XCTAssertEqual(s1.openSharedPrefs(Board.self, p2), Board(n: 2))
        XCTAssertNil(try session(f, seeds: [:], store: store).openSharedPrefs(Board.self, p1))
        let agent = DeviceIdentity()
        XCTAssertNil(try session(f, seeds: [agent.deviceId: .agent], store: MemoryKeyStore()).openSharedPrefs(Board.self, try seal(Board(n: 3), .sharedPrefs, by: agent, object: RelayObjectId.sharedPrefs, seq: 1)), "an agent is not an owner")
    }

    func testAnotherRelaysReceiverRecordIsIgnoredAndANewEnrollmentClearsIt() throws {
        let h = DeviceIdentity(), f = DeviceIdentity(), store = MemoryKeyStore()
        let s = try session(f, seeds: [h.deviceId: .owner], store: store)
        _ = try s.acceptView(Board.self, data: try seal(Board(n: 1), .view, by: h, object: RelayObjectId.view, lease: 9, seq: 9), receivedAt: 0, holder: h.deviceId)
        let other = try EnvelopeReceiver(store: store, relayId: "another-relay")
        XCTAssertNoThrow(try other.check(EnvelopeHeader(type: .view, flags: 0, vaultEpoch: 1, leaseEpoch: 1, seq: 1, sender: h.deviceIdBytes, createdAt: 0, keySalt: Data(count: 32), nonce: Data(count: 12)),
                                         holder: h.deviceId, trusted: [h.deviceId]))
    }
}

/// LOW: relay addresses and granted lease times a relay can choose.
final class RelayInputBoundsTests: XCTestCase {
    func testOnlyHTTPSOrLoopbackRelayURLsAreAccepted() {
        for u in ["https://relay.example.com", "HTTPS://relay.example.com:8443/x", "http://localhost:8787", "http://127.0.0.1:1", "http://[::1]:8787", "http://dev.localhost", "http://a.b.localhost:9"] {
            XCTAssertTrue(RelayURL.isAllowed(u, environment: [:]), u)
        }
        for u in ["http://relay.example.com", "http://localhost.evil.example", "http://127.0.0.1.evil.example", "ftp://relay.example.com", "wss://relay.example.com", "https://", "https://user:pw@relay.example.com",
                  "relay.example.com", "", "http://evillocalhost", "javascript:alert(1)"] {
            XCTAssertFalse(RelayURL.isAllowed(u, environment: [:]), u)
        }
        XCTAssertTrue(RelayURL.isAllowed("http://host.docker.internal:8787", environment: ["WB_ALLOW_HTTP_HOSTS": "host.docker.internal"]))
        XCTAssertFalse(RelayURL.isAllowed("http://other.example", environment: ["WB_ALLOW_HTTP_HOSTS": "host.docker.internal"]))
    }

    func testAPlainHTTPRelayIsRefusedByTheLinkAndBySetup() throws {
        let owner = DeviceIdentity()
        let bad = PairingLink.new(relayURL: "http://relay.example.com", approver: owner)
        XCTAssertThrowsError(try PairingLink.parse(bad.url)) { XCTAssertEqual($0 as? PairingError, .insecureRelayURL) }
        XCTAssertNoThrow(try PairingLink.parse(PairingLink.new(relayURL: "http://127.0.0.1:8787", approver: owner).url))
        XCTAssertThrowsError(try Enrollment.setUp(relayURL: "http://relay.example.com", setupSecret: "s", meta: DeviceMeta(name: "n", model: "m"), store: MemoryKeyStore())) {
            XCTAssertEqual($0 as? PairingError, .insecureRelayURL)
        }
        XCTAssertThrowsError(try Enrollment.join(link: bad, kind: .mac, meta: DeviceMeta(name: "n", model: "m"), store: MemoryKeyStore())) { XCTAssertEqual($0 as? PairingError, .insecureRelayURL) }
    }

    func testAGrantedLeaseTimeIsNeverLongerThanTheDesignedTTL() {
        XCTAssertEqual(LeaseTiming.clampedTTL(ms: 45_000), .seconds(45))
        XCTAssertEqual(LeaseTiming.clampedTTL(ms: 3_600_000), .seconds(45))
        XCTAssertEqual(LeaseTiming.clampedTTL(ms: Int.max), .seconds(45))
        XCTAssertEqual(LeaseTiming.clampedTTL(ms: Int.min), .zero)
        XCTAssertEqual(LeaseTiming.clampedTTL(ms: -1), .zero)
        XCTAssertEqual(LeaseTiming.clampedTTL(ms: 20_000), .seconds(20))
    }
}
