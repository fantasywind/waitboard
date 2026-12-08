// DESIGN 4.12: every edge case that has a Swift level (S) or relay level (R) test, driven through the in-process fake relay.
// L18 (seeded quota at hand-over) needs the Engine and lives in EngineModeTests.
import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
import WaitBoardCore
@testable import WaitBoardRelay

final class LeaseScenarioTests: XCTestCase {
    private func macConditions(active: Bool = true) -> DeviceConditions { DeviceConditions(userActive: active, canRunInBackground: true) }
    private func phoneConditions() -> DeviceConditions { DeviceConditions(power: .battery(percent: 80), userActive: true, viewing: true, canRunInBackground: false) }

    // L1
    func testL1_macLidClosedHandsOverWithinASecondAndStopsPolling() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: macConditions()), phone = w.add(.ios, conditions: phoneConditions()), vm = w.add(.agentVM)
        w.run(30)
        XCTAssertTrue(mac.holding)
        mac.conditions.availability = .asleep
        mac.client.releaseNow(reason: "asleep")
        let releasedAt = w.server.now
        XCTAssertEqual(mac.handoffUploads, 1)
        w.run(2)
        XCTAssertTrue(phone.holding, "the foreground phone beats the agent")
        XCTAssertFalse(vm.holding)
        XCTAssertLessThanOrEqual(w.server.github.last(of: mac.id) ?? 0, releasedAt)
    }

    // L2
    func testL2_phoneToBackgroundThenVMAgentTakesOverWithin20Seconds() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: macConditions()), phone = w.add(.ios, conditions: phoneConditions()), vm = w.add(.agentVM)
        mac.conditions.availability = .asleep
        w.run(40)
        XCTAssertTrue(phone.holding)
        phone.conditions.availability = .background
        let at = w.server.now
        var took: Int64?
        for _ in 0..<30 { w.run(1); if vm.holding { took = w.server.now - at; break } }
        XCTAssertNotNil(took)
        XCTAssertLessThanOrEqual(took ?? .max, 20_000)
    }

    // L3
    func testL3_simultaneousAcquireGivesExactlyOneWinner() throws {
        let w = TestWorld()
        let a = w.add(.mac, conditions: macConditions()), b = w.add(.mac, conditions: macConditions())
        for d in [a, b] { _ = try d.client.tick(); _ = try w.server.api(for: d.id).postStatus(StatusBody(LeaseScore.compute(d.conditions, kind: .mac))) }
        w.server.lease.offeredTo = nil
        var results: [Result<AcquireReply, Error>] = []
        for d in [a, b] { results.append(Result { try w.server.api(for: d.id).acquire() }) }
        XCTAssertEqual(results.filter { if case .success = $0 { return true }; return false }.count, 1)
        let losers = results.compactMap { r -> String? in if case .failure(let e) = r { return (e as? RelayAPIError)?.code }; return nil }
        XCTAssertTrue(["not_best", "lease_held"].contains(losers.first ?? ""))
    }

    // L4
    func testL4_holderStopsGitHubBefore30sAndRelayGrantsNoEarlierThan45s() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: macConditions()), other = w.add(.mac, conditions: DeviceConditions(power: .battery(percent: 60), userActive: false, canRunInBackground: true))
        w.run(40)
        XCTAssertTrue(mac.holding)
        w.server.unreachable = [mac.id]               // the relay path breaks, GitHub still works
        let lastRenew = w.server.lease.expiresAt - FakeRelay.ttl
        w.run(70)
        let lastMac = w.server.github.last(of: mac.id) ?? 0
        XCTAssertLessThanOrEqual(lastMac, lastRenew + 30_000, "holder fences itself 30 s after its last renewal")
        let firstOther = w.server.github.entries.first { $0.device == other.id && $0.at > lastRenew }?.at
        XCTAssertNotNil(firstOther)
        XCTAssertGreaterThanOrEqual((firstOther ?? 0), lastRenew + 45_000, "the relay grants it no earlier than the TTL")
        XCTAssertFalse(w.server.github.overlaps(gap: 1_000), "never two devices at the same time")
        XCTAssertTrue(mac.stops.contains(.fenced))
    }

    // L5
    func testL5_uploadWithOldEpochAfterTakeoverIsRejected() throws {
        let w = TestWorld()
        let a = w.add(.mac, conditions: macConditions()), b = w.add(.mac, conditions: DeviceConditions(power: .battery(percent: 60), canRunInBackground: true))
        w.run(20)
        XCTAssertTrue(a.holding)
        let oldEpoch = a.client.leaseEpoch
        w.server.unreachable = [a.id]
        w.run(60)
        XCTAssertTrue(b.holding)
        w.server.unreachable = []
        let before = w.server.viewLatest?.epoch
        XCTAssertThrowsError(try w.server.api(for: a.id).postView(ViewPost(leaseEpoch: oldEpoch, seq: 99, polledAt: 0, unchanged: nil, viewEnv: "AAAA"))) {
            XCTAssertEqual(($0 as? RelayAPIError)?.code, "stale_epoch")
        }
        XCTAssertEqual(w.server.viewLatest?.epoch, before, "followers never see the blob")
        w.run(3)
        XCTAssertFalse(a.holding)
    }

    // L6
    func testL6_betterDeviceWaitsForTheMinimumHoldThenTakesOverWithHandoff() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: macConditions()), phone = w.add(.ios, conditions: phoneConditions())
        mac.conditions.availability = .asleep
        w.run(30)
        XCTAssertTrue(phone.holding)
        let epoch = phone.client.leaseEpoch
        mac.conditions.availability = .available
        w.run(60)            // phone has held about 90 s
        XCTAssertTrue(phone.holding, "no change before 120 s")
        w.run(60)
        XCTAssertTrue(mac.holding)
        XCTAssertGreaterThan(mac.client.leaseEpoch, epoch)
        XCTAssertGreaterThanOrEqual(phone.handoffUploads, 1)
    }

    // L7
    func testL7_macWakingTakesTheLeaseFromTheCloudAgentAtOnce() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: macConditions()), cloud = w.add(.agentCF)
        mac.conditions.availability = .asleep
        w.run(40)
        XCTAssertTrue(cloud.holding)
        mac.conditions.availability = .available
        var took = 0
        for i in 1...10 { w.run(1); if mac.holding { took = i; break } }
        XCTAssertGreaterThan(took, 0)
        XCTAssertLessThanOrEqual(took, 16, "the agent has no socket: it sees the yield in its next renew reply (at most 15 s)")
        XCTAssertFalse(cloud.holding)
        XCTAssertEqual(cloud.handoffUploads, 1)
    }

    // L8
    func testL8_cloudAgentColdStartReachesGitHubWithin60sWhileNobodyElsePolls() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: macConditions())
        w.server.cloudEnabled = true
        w.run(20)
        XCTAssertTrue(mac.holding)
        var cloud: TestDevice?
        w.server.onCloudStart = { [unowned w] in w.server.cloudStartedAt = w.server.now }   // container boot is simulated below
        mac.conditions.availability = .asleep
        mac.client.releaseNow(reason: "asleep")
        let sleepAt = w.server.now
        var booted = false
        for _ in 0..<120 {
            w.run(1)
            if let s = w.server.cloudStartedAt, !booted, w.server.now - s >= 25_000 { cloud = w.add(.agentCF); booted = true }
            if cloud?.holding == true { break }
        }
        XCTAssertNotNil(cloud)
        let first = w.server.github.entries.first { $0.device == cloud?.id }?.at
        XCTAssertNotNil(first)
        XCTAssertLessThanOrEqual((first ?? .max) - sleepAt, 60_000)
        XCTAssertTrue(w.server.github.entries.filter { $0.at > sleepAt && $0.at < (first ?? 0) }.isEmpty, "nobody polls during the start")
    }

    // L9
    func testL9_relayOutageStopsHolderThenDegradedLocalDemandThenOneHolder() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: macConditions()), vm = w.add(.agentVM)
        w.run(30)
        XCTAssertTrue(mac.holding)
        w.server.allDown = true
        mac.localDemand = true
        let outageAt = w.server.now
        w.run(10 * 60)
        XCTAssertTrue(mac.stops.contains(.fenced) || mac.stops.contains(.relayUnreachable))
        XCTAssertTrue(mac.degraded)
        XCTAssertFalse(vm.degraded, "agents never poll without the relay")
        XCTAssertTrue(w.server.github.entries.filter { $0.device == vm.id }.isEmpty)
        XCTAssertTrue(w.server.github.entries.contains { $0.device == mac.id && $0.at > outageAt + 120_000 }, "degraded polling for local demand")
        w.server.allDown = false
        mac.localDemand = false
        w.run(25)
        XCTAssertFalse(mac.degraded)
        XCTAssertEqual(w.devices.filter(\.holding).count, 1)
    }

    // L10
    func testL10_relayRestartKeepsTheLeaseWithoutANewEpoch() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: macConditions())
        w.run(20)
        let epoch = mac.client.leaseEpoch, grants = mac.grants.count
        w.server.restart()
        w.run(60)
        XCTAssertEqual(mac.client.leaseEpoch, epoch)
        XCTAssertEqual(mac.grants.count, grants)
        XCTAssertTrue(mac.holding)
    }

    // L11
    func testL11_holderCrashLeaseExpiresAt45sAndNextImportsTheLatestHandoff() {
        let w = TestWorld()
        let a = w.add(.mac, conditions: macConditions()), b = w.add(.mac, conditions: DeviceConditions(power: .battery(percent: 60), canRunInBackground: true))
        w.run(20)
        XCTAssertTrue(a.holding)
        w.server.latestHandoff = HandoffRef(blobId: "periodic", size: 10, leaseEpoch: a.client.leaseEpoch)
        let lastRenew = w.server.lease.expiresAt - FakeRelay.ttl
        w.devices.removeAll { $0 === a }       // the process is gone
        w.run(60)
        XCTAssertTrue(b.holding)
        XCTAssertGreaterThanOrEqual(w.server.github.entries.first { $0.device == b.id && $0.at > lastRenew }?.at ?? 0, lastRenew + 45_000)
        XCTAssertEqual(b.grants.last?.handoff?.blobId, "periodic")
    }

    // L12
    func testL12_yieldRequestedButHolderDiesHeldUntilExpiryThenSuccessorAcquires() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: macConditions()), phone = w.add(.ios, conditions: phoneConditions())
        mac.conditions.availability = .asleep
        w.run(20)
        XCTAssertTrue(phone.holding)
        w.run(110)                              // held past 120 s
        mac.conditions.availability = .available
        // the relay asks the phone to yield; the phone dies at once
        for _ in 0..<5 { w.clock.advance(.seconds(1)); w.server.processTime(); mac.client.tick(); if w.server.lease.state == "HANDOFF" { break } }
        XCTAssertEqual(w.server.lease.state, "HANDOFF")
        w.devices.removeAll { $0 === phone }
        w.clock.advance(.seconds(21)); w.server.processTime()
        XCTAssertEqual(w.server.lease.state, "HELD", "deadline passed: back to HELD for the dead holder")
        w.run(50)
        XCTAssertTrue(mac.holding)
    }

    // L13
    func testL13_revokedHolderFreesLeaseAndItsRequestsAreRefused() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: macConditions())
        w.run(20)
        let epoch = w.server.lease.epoch
        w.server.revoke(mac.id)
        XCTAssertEqual(w.server.lease.state, "FREE")
        XCTAssertEqual(w.server.lease.epoch, epoch + 1)
        XCTAssertThrowsError(try w.server.api(for: mac.id).postView(ViewPost(leaseEpoch: epoch, seq: 5, polledAt: 0, unchanged: true, viewEnv: nil))) {
            XCTAssertEqual(($0 as? RelayAPIError)?.code, "revoked")
        }
        w.run(2)
        XCTAssertFalse(mac.holding)
    }

    // L14, L15 use the real HTTP client against a verifying transport
    func testL14_deviceClockTenMinutesFastRetriesWithTheMeasuredOffset() throws {
        let identity = DeviceIdentity()
        let transport = VerifyingTransport(identity: identity, serverClockSkewMs: -600_000)
        let api = RelayHTTPClient(baseURL: "https://relay.test", identity: identity, transport: transport)
        let reply = try api.postStatus(StatusBody(LeaseScore.compute(DeviceConditions(), kind: .mac)))
        XCTAssertEqual(reply.lease.state, "FREE")
        XCTAssertEqual(transport.rejections, [.clockSkew], "first request refused, the retry carried the offset")
        _ = try api.postStatus(StatusBody(LeaseScore.compute(DeviceConditions(), kind: .mac)))
        XCTAssertEqual(transport.rejections.count, 1, "later requests are signed with the offset from the start")
    }

    func testL15_replayedSignedRequestIsRejected() throws {
        let identity = DeviceIdentity()
        let v = RequestVerifier()
        let body = Data("{}".utf8)
        let now: Int64 = 1_800_000_000_000
        let h = try RequestSigning.headers(identity: identity, method: "POST", path: "/v1/status", body: body, timestamp: now)
        try v.check(signPub: identity.signPub, revoked: false, deviceId: identity.deviceId, method: "POST", path: "/v1/status", headers: h, body: body, serverNow: now)
        XCTAssertThrowsError(try v.check(signPub: identity.signPub, revoked: false, deviceId: identity.deviceId, method: "POST", path: "/v1/status", headers: h, body: body, serverNow: now + 1000)) {
            XCTAssertEqual($0 as? RequestRejection, .replay)
        }
        // order of checks: unknown device, revoked, skew, replay (read only), signature, then the nonce is written
        XCTAssertThrowsError(try v.check(signPub: nil, revoked: false, deviceId: "x", method: "POST", path: "/", headers: h, body: body, serverNow: now)) { XCTAssertEqual($0 as? RequestRejection, .unknownDevice) }
        XCTAssertThrowsError(try v.check(signPub: identity.signPub, revoked: true, deviceId: "x", method: "POST", path: "/", headers: h, body: body, serverNow: now)) { XCTAssertEqual($0 as? RequestRejection, .revoked) }
        XCTAssertThrowsError(try v.check(signPub: identity.signPub, revoked: false, deviceId: "x", method: "POST", path: "/", headers: h, body: body, serverNow: now + 200_000)) { XCTAssertEqual($0 as? RequestRejection, .clockSkew) }
        var tampered = h; tampered["WB-Nonce"] = "other"
        XCTAssertThrowsError(try v.check(signPub: identity.signPub, revoked: false, deviceId: "y", method: "POST", path: "/v1/status", headers: tampered, body: body, serverNow: now)) { XCTAssertEqual($0 as? RequestRejection, .badSignature) }
    }

    /// DESIGN 2.4: an unsigned or badly signed request leaves no nonce behind, and a hostile timestamp cannot trap the verifier.
    func testNonceIsOnlyWrittenAfterTheSignatureVerifiesAndExtremeTimestampsAreSkew() throws {
        let identity = DeviceIdentity(), v = RequestVerifier()
        let body = Data("{}".utf8), now: Int64 = 1_800_000_000_000
        var h = try RequestSigning.headers(identity: identity, method: "POST", path: "/v1/status", body: body, timestamp: now)
        let sig = h["WB-Signature"]!
        h["WB-Signature"] = Base64URL.encode(Data(repeating: 1, count: 64))
        for n in 0..<20 {
            h["WB-Nonce"] = "n\(n)"
            XCTAssertThrowsError(try v.check(signPub: identity.signPub, revoked: false, deviceId: identity.deviceId, method: "POST", path: "/v1/status", headers: h, body: body, serverNow: now)) { XCTAssertEqual($0 as? RequestRejection, .badSignature) }
        }
        XCTAssertEqual(v.storedNonces, 0)
        var good = try RequestSigning.headers(identity: identity, method: "POST", path: "/v1/status", body: body, timestamp: now)
        good["WB-Signature"] = good["WB-Signature"] ?? sig
        try v.check(signPub: identity.signPub, revoked: false, deviceId: identity.deviceId, method: "POST", path: "/v1/status", headers: good, body: body, serverNow: now)
        XCTAssertEqual(v.storedNonces, 1)
        for ts in [Int64.min, Int64.max, Int64.min + 1, Int64.max - 1] {
            var e = good; e["WB-Timestamp"] = String(ts)
            XCTAssertThrowsError(try v.check(signPub: identity.signPub, revoked: false, deviceId: identity.deviceId, method: "POST", path: "/v1/status", headers: e, body: body, serverNow: now)) { XCTAssertEqual($0 as? RequestRejection, .clockSkew) }
        }
        // the offset the relay reports (Int64.min included) is ignored without trapping
        let c = ClockOffset()
        c.update(serverTime: Int64.min, sentAt: 0, receivedAt: 0)
        c.update(serverTime: Int64.min, now: 0)
        XCTAssertEqual(c.milliseconds, 0)
    }

    // L16
    func testL16_flappingPhoneNeverRegainsTheLeaseWithinTheDebounce() {
        let w = TestWorld()
        let phone = w.add(.ios, conditions: phoneConditions())
        w.run(20)
        XCTAssertTrue(phone.holding)
        let mac = w.add(.mac, conditions: DeviceConditions(power: .battery(percent: 60), canRunInBackground: true))
        var acquisitions = phone.grants.count
        for i in 0..<20 {
            phone.conditions.availability = i % 2 == 0 ? .background : .available
            w.run(3)
        }
        acquisitions = phone.grants.count - acquisitions
        XCTAssertEqual(acquisitions, 0, "every flap resets the 10 s debounce")
        XCTAssertTrue(mac.holding)
        let epoch = mac.client.leaseEpoch
        for i in 0..<10 { phone.conditions.availability = i % 2 == 0 ? .background : .available; w.run(3) }
        XCTAssertEqual(mac.client.leaseEpoch, epoch, "the holder elsewhere keeps the lease")
    }

    // L17
    func testL17_offeredDeviceThatDoesNotAcquireIsSkippedAndTheNextOneIsOffered() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: macConditions()), phone = w.add(.ios, conditions: phoneConditions())
        mac.client.tick()                       // the mac reports its status once, then its app is suspended
        w.devices.removeAll { $0 === mac }
        let start = w.server.now
        var took: Int64?
        for _ in 0..<30 { w.run(1); if phone.holding { took = w.server.now - start; break } }
        XCTAssertNotNil(took)
        XCTAssertLessThanOrEqual(took ?? .max, 16_000)
        XCTAssertGreaterThan(w.server.devices[mac.id]!.skipUntil, w.server.now - 60_000)
    }

    // L19
    func testL19_accountMismatchNeverGetsElected() {
        let w = TestWorld()
        var wrong = macConditions(); wrong.github = .accountMismatch
        let bad = w.add(.mac, conditions: wrong), good = w.add(.ios, conditions: phoneConditions())
        w.run(40)
        XCTAssertFalse(bad.holding)
        XCTAssertTrue(good.holding)
        XCTAssertEqual(LeaseScore.compute(wrong, kind: .mac).reason, .accountMismatch)
        XCTAssertTrue(w.server.github.entries.filter { $0.device == bad.id }.isEmpty)
    }

    // L20
    func testL20_handoffFromANewerSchemaIsIgnoredAndColdStarts() throws {
        let identity = DeviceIdentity()
        let server = FakeRelay(clock: FakeClock())
        server.devices[identity.deviceId] = FakeRelay.Dev(kind: .mac)
        server.updateStatus(identity.deviceId, StatusBody(LeaseScore.compute(DeviceConditions(), kind: .mac)))
        let api = server.api(for: identity.deviceId)
        _ = try api.acquire()
        let ring = VaultKeyring(); let vault = VaultWrap.newVaultKey(); try ring.install(vault, epoch: 1)
        let rid = RelayIdentifier(Base32.encode(Data(repeating: 9, count: 16)))!
        let session = try RelaySession(config: RelayConfig(relayURL: "x", relayId: rid.text, deviceId: identity.deviceId, kind: .mac, role: .owner), identity: identity, keyring: ring, api: api, store: MemoryKeyStore())
        struct State: Codable, Equatable { var n: Int }
        // an older reader meets schema 2
        let blobId = try api.createHandoff(leaseEpoch: 1, size: 1, chunks: 1)
        let plain = try WaitJSON.encoder.encode(ObjectBody(schema: 2, body: State(n: 1)))
        let env = try Envelope.seal(plaintext: plain, type: .handoff, vaultEpoch: 1, vaultKey: vault, leaseEpoch: 1, seq: 1, sender: identity.deviceIdBytes,
                                    context: EnvelopeContext(relayId: rid.bytes, objectId: RelayObjectId.handoff(blobId)))
        try api.putHandoffChunk(blobId: blobId, index: 0, data: env)
        if case .unsupportedSchema = session.downloadHandoff(State.self, ref: HandoffRef(blobId: blobId, size: env.count, leaseEpoch: 1)) {} else { XCTFail("must be ignored") }
        // and a current one round-trips
        let ok = try session.uploadHandoff(State(n: 7), leaseEpoch: 1)
        if case .state(let s, _) = session.downloadHandoff(State.self, ref: HandoffRef(blobId: ok, size: 0, leaseEpoch: 1)) { XCTAssertEqual(s, State(n: 7)) } else { XCTFail() }
    }
}

/// A relay reduced to `/v1/status` that applies the real request checks, with a clock that can be wrong.
final class VerifyingTransport: HTTPTransport {
    let identity: DeviceIdentity
    let skew: Int64
    let verifier = RequestVerifier()
    var rejections: [RequestRejection] = []
    init(identity: DeviceIdentity, serverClockSkewMs: Int64) { self.identity = identity; skew = serverClockSkewMs }

    func send(_ request: URLRequest) throws -> HTTPReply {
        let serverNow = Int64(Date().timeIntervalSince1970 * 1000) + skew
        var headers: [String: String] = [:]
        for name in ["WB-Protocol", "WB-Device", "WB-Timestamp", "WB-Nonce", "WB-Signature"] { if let v = request.value(forHTTPHeaderField: name) { headers[name] = v } }
        let path = request.url.map { $0.path + ($0.query.map { "?" + $0 } ?? "") } ?? ""
        do {
            try verifier.check(signPub: identity.signPub, revoked: false, deviceId: identity.deviceId, method: request.httpMethod ?? "GET", path: path, headers: headers,
                               body: request.httpBody ?? Data(), serverNow: serverNow)
        } catch let r as RequestRejection {
            rejections.append(r)
            let body = #"{"error":{"code":"\#(r.rawValue)","message":"no","serverTime":\#(serverNow)}}"#
            return HTTPReply(status: 401, headers: ["wb-server-time": String(serverNow)], body: Data(body.utf8))
        }
        let reply = #"{"lease":{"state":"FREE","epoch":0},"offer":false,"demand":{"viewers":0,"waits":0}}"#
        return HTTPReply(status: 200, headers: ["wb-server-time": String(serverNow)], body: Data(reply.utf8))
    }
}


/// LOW-beta: a relay cannot jump the lease epoch it announces by thousands in one step (it would use up the receivers' counter range).
final class LeaseEpochJumpTests: XCTestCase {
    func testAnAnnouncedLeaseEpochThatJumpsFarAheadIsRefusedAndASmallStepIsNot() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: DeviceConditions(userActive: true, canRunInBackground: true))
        var lines: [String] = []
        mac.client.log = { lines.append($0) }
        w.run(30)
        XCTAssertTrue(mac.holding)
        let base = mac.client.leaseEpoch
        XCTAssertGreaterThan(base, 0)
        // honest: the next takeover or two
        mac.client.handle(.lease(LeaseInfo(state: "HELD", holder: "x", epoch: base + 2)))
        XCTAssertEqual(mac.client.lastKnownLease?.epoch, base + 2)
        // dishonest: millions in one step, a moment later
        mac.client.handle(.lease(LeaseInfo(state: "HELD", holder: "x", epoch: base + 1_000_000)))
        XCTAssertEqual(mac.client.lastKnownLease?.epoch, base + 2, "the jump is not taken over")
        XCTAssertTrue(lines.contains { $0.hasPrefix("lease epoch refused") })
        // beyond what any receiver records, whatever the elapsed time
        mac.client.handle(.lease(LeaseInfo(state: "HELD", holder: "x", epoch: EnvelopeReceiver.maxCounter + 1)))
        XCTAssertEqual(mac.client.lastKnownLease?.epoch, base + 2)
        // the allowance grows with time (a device that was away for a day sees what honestly happened meanwhile)
        w.clock.advance(.seconds(86_400))
        mac.client.handle(.lease(LeaseInfo(state: "HELD", holder: "x", epoch: base + 2 + 1000 + 10_000)))
        XCTAssertEqual(mac.client.lastKnownLease?.epoch, base + 2 + 1000 + 10_000)
        mac.client.handle(.lease(LeaseInfo(state: "HELD", holder: "x", epoch: base + 2 + 1000 + 10_000 + 1_000_000)))
        XCTAssertEqual(mac.client.lastKnownLease?.epoch, base + 2 + 1000 + 10_000)
    }

    /// L-2: the baseline is in memory only, so a restarted process used to take whatever epoch the relay announced first.
    func testAfterARestartTheBaselineIsWhatTheReceiverPersistedNotTheFirstThingTheRelaySays() throws {
        let w = TestWorld()
        let persisted = EnvelopeReceiver.maxCounter - 5_000_000
        func restarted(floor: UInt64?) -> LeaseClient {
            let c = LeaseClient(deviceId: "x", kind: .mac, api: w.server.api(for: "x"), clock: w.clock, hooks: LeaseHooks(conditions: { DeviceConditions() }))
            c.persistedEpochFloor = { floor }
            return c
        }
        // the relay announces an epoch near the top of the range to a fresh process: with a recorded floor it is refused
        let c = restarted(floor: 40)
        c.handle(.lease(LeaseInfo(state: "HELD", holder: "y", epoch: persisted)))
        XCTAssertNil(c.lastKnownLease, "a jump from the persisted 40 to a huge epoch is not the new baseline")
        c.handle(.lease(LeaseInfo(state: "HELD", holder: "y", epoch: 45)))
        XCTAssertEqual(c.lastKnownLease?.epoch, 45, "an honest step is taken")
        // with nothing recorded the first epoch still sets the baseline (a device that joins a relay that has been running for long)
        let fresh = restarted(floor: nil)
        fresh.handle(.lease(LeaseInfo(state: "HELD", holder: "y", epoch: 123_456)))
        XCTAssertEqual(fresh.lastKnownLease?.epoch, 123_456)
    }

    func testTheReceiverReportsTheHighestRecordedLeaseEpochOfTheCurrentVaultEpochOnly() throws {
        let store = MemoryKeyStore()
        let r = try EnvelopeReceiver(store: store, relayId: "rid")
        func header(_ t: ObjectType, vault: UInt32, lease: UInt64, seq: UInt64) -> EnvelopeHeader {
            EnvelopeHeader(type: t, flags: 0, vaultEpoch: vault, leaseEpoch: lease, seq: seq, sender: Data(count: 16), createdAt: 0, keySalt: Data(count: 32), nonce: Data(count: 12))
        }
        XCTAssertNil(r.leaseEpochFloor(vaultEpoch: 1))
        try r.applied(header(.view, vault: 1, lease: 7, seq: 1))
        try r.applied(header(.handoff, vault: 1, lease: 9, seq: 1))
        XCTAssertEqual(r.leaseEpochFloor(vaultEpoch: 1), 9)
        XCTAssertNil(r.leaseEpochFloor(vaultEpoch: 2), "another vault epoch starts over")
        // it survives a restart
        XCTAssertEqual(try EnvelopeReceiver(store: store, relayId: "rid").leaseEpochFloor(vaultEpoch: 1), 9)
    }

    func testAnAcquireReplyWithAnImplausibleEpochDoesNotMakeThisDeviceTheHolder() {
        let w = TestWorld()
        let mac = w.add(.mac, conditions: DeviceConditions(userActive: true, canRunInBackground: true))
        w.run(30)
        XCTAssertTrue(mac.holding)
        mac.client.releaseNow(reason: "test")
        w.server.lease.epoch += 5_000_000
        w.run(40)
        XCTAssertFalse(mac.holding, "the grant carried an epoch no takeover could have produced")
        XCTAssertEqual(mac.grants.count, 1)
    }
}
