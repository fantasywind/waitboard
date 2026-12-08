import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
@testable import WaitBoardCore
@testable import WaitBoardRelay

/// The owner side of the cloud agent (relay DESIGN 8.3): what is sent, who signs it, and that the GitHub token and the agent's private keys go nowhere else.
final class CloudAgentTests: XCTestCase {
    private let rid = RelayIdentifier(Base32.encode(Data(repeating: 9, count: 16)))!
    private let url = "https://relay.example.com"
    private let token = "github_pat_acme_widget_0123456789abcdef"

    /// Serves `/v1/info`, `/v1/devices` and the cloud routes; records every request.
    final class Stub: HTTPTransport {
        var cloudAgent = true
        var devices: [DeviceRecord] = []
        var cloudReply = 201
        var requests: [URLRequest] = []
        var status = #"{"enabled":true,"state":"running","lastStartMs":1,"lastError":null}"#
        func send(_ request: URLRequest) throws -> HTTPReply {
            requests.append(request)
            let path = request.url?.path ?? "", method = request.httpMethod ?? ""
            func ok(_ body: String, _ status: Int = 200) -> HTTPReply { HTTPReply(status: status, headers: ["Content-Type": "application/json"], body: Data(body.utf8)) }
            switch (method, path) {
            case ("GET", "/v1/info"): return ok(#"{"protocols":[1],"relayVersion":"t","initialized":true,"features":{"apns":false,"cloudAgent":\#(cloudAgent)}}"#)
            case ("GET", "/v1/devices"):
                struct R: Encodable { var vaultEpoch: UInt32; var devices: [DeviceRecord] }
                return HTTPReply(status: 200, headers: [:], body: try JSONEncoder().encode(R(vaultEpoch: 1, devices: devices)))
            case ("GET", "/v1/agent/cloud"): return ok(status)
            case ("POST", "/v1/agent/cloud"): return cloudReply == 201 ? ok("{}", 201) : ok(#"{"error":{"code":"unavailable","message":"relay says: github_pat_acme_widget_0123456789abcdef"}}"#, cloudReply)
            default: return ok("{}")
            }
        }
        func cloudPosts() -> [URLRequest] { requests.filter { $0.httpMethod == "POST" && $0.url?.path == "/v1/agent/cloud" } }
    }

    private func record(_ id: DeviceIdentity, kind: DeviceKind = .mac, role: DeviceRole = .owner, approval: (Approval, String)? = nil) -> DeviceRecord {
        DeviceRecord(deviceId: id.deviceId, kind: kind, role: role, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub),
                     approval: approval?.0, approvalSig: approval?.1, approvedBy: approval?.0.approverDeviceId)
    }

    private struct World {
        var owner: DeviceIdentity
        var session: RelaySession
        var store: MemoryKeyStore
        var server: FakeRelay
        var stub: Stub
        var client: RelayHTTPClient
        var vaultKey: Data
    }

    private func world(role: DeviceRole = .owner, relayURL: String? = nil, extra: [DeviceIdentity] = []) throws -> World {
        let owner = DeviceIdentity(), server = FakeRelay(clock: FakeClock()), stub = Stub(), store = MemoryKeyStore()
        let key = VaultWrap.newVaultKey()
        let ring = VaultKeyring()
        try ring.install(key, epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes), issuer: owner.deviceId)
        let list = [record(owner)] + extra.map { record($0) }
        server.deviceList = list; stub.devices = list
        let base = relayURL ?? url
        let session = try RelaySession(config: RelayConfig(relayURL: base, relayId: rid.text, deviceId: owner.deviceId, kind: .mac, role: role), identity: owner, keyring: ring,
                                       api: server.api(for: owner.deviceId), trustedSeeds: Dictionary(uniqueKeysWithValues: extra.map { ($0.deviceId, DeviceRole.owner) }), store: store)
        return World(owner: owner, session: session, store: store, server: server, stub: stub, client: RelayHTTPClient(baseURL: base, identity: owner, transport: stub), vaultKey: key)
    }

    // MARK: enabling

    private struct Posted: Decodable {
        struct Dev: Decodable { var deviceId: String; var signPub: String; var kxPub: String; var approval: Approval; var approvalSig: String }
        struct Bundle: Decodable { var deviceId: String; var signPriv: String; var kxPriv: String; var githubToken: String }
        var device: Dev
        var vaultWrap: String
        var bundle: Bundle
    }

    func testEnableSendsASignedApprovalAWrapAndTheBundleInOneRequest() throws {
        let w = try world()
        let id = try w.session.enableCloudAgent(githubToken: "  \(token)\n", acceptedTrustStatement: true, client: w.client)
        let req = try XCTUnwrap(w.stub.cloudPosts().first)
        XCTAssertEqual(w.stub.cloudPosts().count, 1)
        let p = try JSONDecoder().decode(Posted.self, from: try XCTUnwrap(req.httpBody))
        // the agent's id derives from the keys in the request, and the bundle names the same device
        let signPub = try XCTUnwrap(Base64URL.decode(p.device.signPub)), kxPub = try XCTUnwrap(Base64URL.decode(p.device.kxPub))
        XCTAssertEqual(DeviceIdentity.deviceId(signPub: signPub, kxPub: kxPub), p.device.deviceId)
        XCTAssertEqual(p.device.deviceId, id)
        XCTAssertEqual(p.bundle.deviceId, id)
        XCTAssertEqual(p.bundle.githubToken, token, "the token is trimmed and sent as typed")
        // the private keys in the bundle are the ones behind the public keys
        let sign = try Curve25519.Signing.PrivateKey(rawRepresentation: try XCTUnwrap(Base64URL.decode(p.bundle.signPriv)))
        let kx = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: try XCTUnwrap(Base64URL.decode(p.bundle.kxPriv)))
        XCTAssertEqual(sign.publicKey.rawRepresentation, signPub)
        XCTAssertEqual(kx.publicKey.rawRepresentation, kxPub)
        // approval: an agent-cf device, role agent, approved by this owner, signed by it
        let a = p.device.approval
        XCTAssertEqual(a.device.kind, .agentCF)
        XCTAssertEqual(a.role, .agent)
        XCTAssertEqual(a.approverDeviceId, w.owner.deviceId)
        XCTAssertEqual(a.relayId, rid.text)
        XCTAssertEqual(a.vaultEpoch, 1)
        XCTAssertEqual(a.device.deviceId, id)
        XCTAssertTrue(a.verify(signature: p.device.approvalSig, approverSignPub: w.owner.signPub))
        XCTAssertFalse(a.verify(signature: p.device.approvalSig, approverSignPub: signPub), "not signed by the agent itself")
        XCTAssertEqual(a.trustedOwnerIds, [w.owner.deviceId], "the approver's own owner roots, as in a pairing approval")
        XCTAssertEqual(a.vaultDigest, Base64URL.encode(VaultChain.genesis(relayId: rid.bytes)))
        // the wrap in the request is the one in the approval, and only the agent's key opens it, to the vault key
        XCTAssertEqual(a.wraps.map(\.deviceId), [id])
        XCTAssertEqual(a.wraps.first?.wrap, p.vaultWrap)
        let agent = DeviceIdentity(signKey: sign, kxKey: kx)
        XCTAssertEqual(try VaultWrap.unwrap(try XCTUnwrap(Base64URL.decode(p.vaultWrap)), identity: agent, relayId: rid.bytes, epoch: 1), w.vaultKey)
        XCTAssertThrowsError(try VaultWrap.unwrap(try XCTUnwrap(Base64URL.decode(p.vaultWrap)), identity: w.owner, relayId: rid.bytes, epoch: 1))
        // the request itself is signed by this device like any other, over the exact body
        let h = Dictionary(uniqueKeysWithValues: ["WB-Timestamp", "WB-Nonce", "WB-Signature"].compactMap { n in req.value(forHTTPHeaderField: n).map { (n, $0) } })
        XCTAssertTrue(RequestSigning.verify(signPub: w.owner.signPub, method: "POST", path: "/v1/agent/cloud", headers: h, body: try XCTUnwrap(req.httpBody)))
    }

    func testTheTokenAndTheAgentKeysReachNeitherTheKeyStoreNorAnyPrintedForm() throws {
        let w = try world()
        _ = try w.session.enableCloudAgent(githubToken: token, acceptedTrustStatement: true, client: w.client)
        let posted = try JSONDecoder().decode(Posted.self, from: try XCTUnwrap(w.stub.cloudPosts().first?.httpBody))
        let secrets = [Data(token.utf8), try XCTUnwrap(Base64URL.decode(posted.bundle.signPriv)), try XCTUnwrap(Base64URL.decode(posted.bundle.kxPriv)), Data(posted.bundle.signPriv.utf8), Data(posted.bundle.kxPriv.utf8)]
        for name in try w.store.names() {
            let data = try XCTUnwrap(try w.store.read(name))
            for s in secrets { XCTAssertNil(data.range(of: s), "\(name) holds a secret") }
        }
        // only the one request carries the secrets; every other request of the run is free of them
        for r in w.stub.requests where !(r.httpMethod == "POST" && r.url?.path == "/v1/agent/cloud") {
            let body = r.httpBody ?? Data()
            for s in secrets { XCTAssertNil(body.range(of: s)) }
        }
        let bundle = CloudAgentBundle(deviceId: "d", signPriv: posted.bundle.signPriv, kxPriv: posted.bundle.kxPriv, githubToken: token)
        for text in [String(describing: bundle), String(reflecting: bundle), "\(bundle)"] {
            XCTAssertFalse(text.contains(token)); XCTAssertFalse(text.contains(posted.bundle.signPriv)); XCTAssertFalse(text.contains(posted.bundle.kxPriv))
        }
    }

    func testAFailedEnableShowsOurSentenceAndNothingOfTheTokenOrTheRelaysText() throws {
        let w = try world()
        w.stub.cloudReply = 503
        XCTAssertThrowsError(try w.session.enableCloudAgent(githubToken: token, acceptedTrustStatement: true, client: w.client)) { error in
            // whatever text the relay sends back (this one echoes the token) stays out of what is shown and logged
            XCTAssertFalse(RelayErrorMessage.key(for: error).contains("github_pat"))
            XCTAssertEqual(RelayErrorMessage.key(for: error), "The relay is not available right now.")
            if let e = error as? RelayAPIError { XCTAssertFalse(e.logText.contains("github_pat")) }
        }
    }

    func testNothingIsGeneratedOrSentUntilEverythingChecksOut() throws {
        func requestsAfter(_ role: DeviceRole = .owner, relayURL: String? = nil, token t: String = "ok-token", accepted: Bool = true, offered: Bool = true) throws -> (Error?, [URLRequest]) {
            let w = try world(role: role, relayURL: relayURL)
            w.stub.cloudAgent = offered
            do { _ = try w.session.enableCloudAgent(githubToken: t, acceptedTrustStatement: accepted, client: w.client); return (nil, w.stub.requests) } catch { return (error, w.stub.requests) }
        }
        var (e, sent) = try requestsAfter(accepted: false)
        XCTAssertEqual(e as? CloudAgentError, .notAcknowledged); XCTAssertTrue(sent.isEmpty)
        (e, sent) = try requestsAfter(token: " \n ")
        XCTAssertEqual(e as? CloudAgentError, .emptyToken); XCTAssertTrue(sent.isEmpty)
        (e, sent) = try requestsAfter(token: String(repeating: "x", count: 513))
        XCTAssertEqual(e as? CloudAgentError, .tokenTooLong); XCTAssertTrue(sent.isEmpty)
        (e, sent) = try requestsAfter(.agent)
        XCTAssertEqual(e as? CloudAgentError, .notOwner); XCTAssertTrue(sent.isEmpty)
        (e, sent) = try requestsAfter(relayURL: "http://relay.example.com")
        XCTAssertEqual(e as? CloudAgentError, .insecureRelayURL); XCTAssertTrue(sent.isEmpty, "never over plain http to another machine")
        (e, sent) = try requestsAfter(offered: false)
        XCTAssertEqual(e as? CloudAgentError, .notOffered); XCTAssertTrue(sent.allSatisfy { $0.url?.path == "/v1/info" }, "only the anonymous info call, no token sent")
        // this machine's own loopback is fine over http (development)
        (e, sent) = try requestsAfter(relayURL: "http://127.0.0.1:8789")
        XCTAssertNil(e)
        XCTAssertEqual(sent.filter { $0.httpMethod == "POST" }.count, 1)
    }

    func testTheClientRefusesAnAddressOtherThanTheOneItIsPairedWith() throws {
        let w = try world()
        let elsewhere = RelayHTTPClient(baseURL: "https://other.example.net", identity: w.owner, transport: w.stub)
        XCTAssertThrowsError(try w.session.enableCloudAgent(githubToken: token, acceptedTrustStatement: true, client: elsewhere)) { XCTAssertEqual($0 as? CloudAgentError, .insecureRelayURL) }
        XCTAssertTrue(w.stub.requests.isEmpty)
    }

    func testTheTrustStatementIsTheDesignText() {
        XCTAssertTrue(CloudAgentTrust.statement.hasPrefix("The cloud agent runs inside your Cloudflare account, as part of your relay Worker."))
        XCTAssertTrue(CloudAgentTrust.statement.hasSuffix("Use a read-only fine-grained token."))
        XCTAssertTrue(CloudAgentTrust.statement.contains("End-to-end encryption does not apply to a relay that runs the cloud agent."))
    }

    // MARK: status

    func testStatusDecodingKeepsStatesItDoesNotKnow() throws {
        let w = try world()
        XCTAssertEqual(try w.client.cloudAgentStatus(), CloudAgentStatus(enabled: true, state: .running, lastStartMs: 1))
        for (code, state) in [("off", CloudAgentState.off), ("starting", .starting), ("linger", .linger), ("stopping", .stopping), ("failed", .failed), ("hibernating", .unknown("hibernating"))] {
            w.stub.status = #"{"enabled":true,"state":"\#(code)","lastStartMs":null,"lastError":"boom"}"#
            XCTAssertEqual(try w.client.cloudAgentStatus().state, state)
        }
    }

    // MARK: disabling

    func testDisableRotatesTheVaultKeyWithoutTheAgentAndRevokesIt() throws {
        let phone = DeviceIdentity(), agent = DeviceIdentity()
        let w = try world(extra: [phone])
        let approval = Approval(pairingId: "cloud", relayId: rid.text, approverDeviceId: w.owner.deviceId,
                                device: .init(deviceId: agent.deviceId, signPub: Base64URL.encode(agent.signPub), kxPub: Base64URL.encode(agent.kxPub), kind: .agentCF),
                                role: .agent, vaultEpoch: 1, wraps: [])
        let list = [record(w.owner), record(phone), record(agent, kind: .agentCF, role: .agent, approval: (approval, try approval.sign(with: w.owner)))]
        w.server.deviceList = list; w.stub.devices = list
        try w.session.disableCloudAgent(client: w.client)
        let req = try XCTUnwrap(w.stub.requests.last { $0.httpMethod == "DELETE" })
        XCTAssertEqual(req.url?.path, "/v1/agent/cloud")
        struct Body: Decodable { var vault: VaultRotation }
        let rotation = try JSONDecoder().decode(Body.self, from: try XCTUnwrap(req.httpBody)).vault
        XCTAssertEqual(rotation.epoch, 2)
        XCTAssertEqual(Set(rotation.wraps.map(\.deviceId)), [w.owner.deviceId, phone.deviceId], "the agent gets no key")
        XCTAssertTrue(rotation.wraps.allSatisfy { $0.revoked == agent.deviceId && $0.signer == w.owner.deviceId })
        XCTAssertTrue(w.session.chainRevoked.contains(agent.deviceId))
        XCTAssertEqual(w.session.keyring.epoch, 2)
        let h = Dictionary(uniqueKeysWithValues: ["WB-Timestamp", "WB-Nonce", "WB-Signature"].compactMap { n in req.value(forHTTPHeaderField: n).map { (n, $0) } })
        XCTAssertTrue(RequestSigning.verify(signPub: w.owner.signPub, method: "DELETE", path: "/v1/agent/cloud", headers: h, body: try XCTUnwrap(req.httpBody)))
    }

    func testDisableWithoutASingleActiveAgentSendsNothing() throws {
        let w = try world()
        XCTAssertThrowsError(try w.session.disableCloudAgent(client: w.client)) { XCTAssertEqual($0 as? CloudAgentError, .agentNotFound) }
        XCTAssertFalse(w.stub.requests.contains { $0.httpMethod == "DELETE" })
        let agentSession = try world(role: .agent)
        XCTAssertThrowsError(try agentSession.session.disableCloudAgent(client: agentSession.client)) { XCTAssertEqual($0 as? CloudAgentError, .notOwner) }
    }

    // MARK: redirects

    func testTheNoRedirectTransportRefusesToFollowARedirect() throws {
        let t = NoRedirectTransport()
        let task = URLSession.shared.dataTask(with: URL(string: "https://relay.example.com/v1/agent/cloud")!)
        let response = try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://relay.example.com/v1/agent/cloud")!, statusCode: 307, httpVersion: nil, headerFields: ["Location": "https://elsewhere.example.net/"]))
        var followed: URLRequest? = URLRequest(url: URL(string: "https://elsewhere.example.net/")!)
        var called = false
        t.urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: response, newRequest: followed!) { followed = $0; called = true }
        XCTAssertTrue(called)
        XCTAssertNil(followed, "the request is not repeated at the new address")
    }

    func testTheErrorSentencesForTheCloudErrorsAreInTheStringTables() {
        for e in [CloudAgentError.notOwner, .notAcknowledged, .emptyToken, .tokenTooLong, .insecureRelayURL, .notOffered, .agentNotFound] {
            XCTAssertTrue(RelayErrorMessage.allKeys.contains(RelayErrorMessage.key(for: e)), "\(e)")
        }
    }
}
