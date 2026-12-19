import Darwin
import Foundation
import LilasIPC
import XCTest
@testable import LilasIPCServer

final class ServerProtocolTests: XCTestCase {
    func testUnknownMethodRejected() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = try fixture.client()
        XCTAssertEqual(errorCode(client.call(1, "desktop.watch")), IPCErrorCode.methodNotFound)
        XCTAssertEqual(errorCode(client.call(2, "Status")), IPCErrorCode.methodNotFound)
        // The connection survives and still answers a real method.
        XCTAssertNotNil(client.call(3, "hello")?["result"])
    }

    func testMalformedRequestsAreRejectedWithoutKillingTheConnection() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = try fixture.client()
        client.send("{not json")
        XCTAssertEqual(errorCode(client.readJSON()), IPCErrorCode.parseError)
        client.send(#"{"jsonrpc":"1.0","id":1,"method":"hello"}"#)
        XCTAssertEqual(errorCode(client.readJSON()), IPCErrorCode.invalidRequest)
        XCTAssertEqual(errorCode(client.call(2, "invoke", ["action": ""])), IPCErrorCode.invalidParams)
        XCTAssertEqual(errorCode(client.call(3, "invoke", ["args": [:]])), IPCErrorCode.invalidParams)
        XCTAssertEqual(errorCode(client.call(4, "config.get", ["keys": [1]])), IPCErrorCode.invalidParams)
        XCTAssertEqual(errorCode(client.call(5, "subscribe", ["minSeverity": "loud"])), IPCErrorCode.invalidParams)
        XCTAssertEqual(errorCode(client.call(6, "invoke", ["action": "x", "args": ["a": ["nested": 1]]])), IPCErrorCode.invalidParams)
        XCTAssertNotNil(client.call(7, "capabilities")?["result"])
    }

    func testHelloAndCapabilities() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = try fixture.client()
        let hello = client.call(1, "hello", ["client": ["name": "t"], "protocol": "1.0"])?["result"] as? [String: Any]
        XCTAssertEqual(hello?["tool"] as? String, "test-daemon")
        XCTAssertEqual(hello?["protocol"] as? String, "1.0")
        XCTAssertEqual(errorCode(client.call(2, "hello", ["protocol": "2.0"])), IPCErrorCode.unsupportedProtocol)
        let capabilities = client.call(3, "capabilities")?["result"] as? [String: Any]
        XCTAssertEqual((capabilities?["methods"] as? [String])?.count, 7)
        XCTAssertEqual((capabilities?["actions"] as? [[String: Any]])?.count, 4)
    }

    func testStatusViewIsServedOnlyWhenTheDaemonHasIt() throws {
        let fixture = try ServerFixture(statusViews: ["chats": { StatusResult(health: .ok, summary: "chats:0") }])
        defer { fixture.stop() }
        let client = try fixture.client()
        XCTAssertEqual((client.call(1, "status", ["view": "chats"])?["result"] as? [String: Any])?["summary"] as? String, "chats:0")
        XCTAssertEqual((client.call(2, "status")?["result"] as? [String: Any])?["summary"] as? String, "all good")
        // A view the daemon does not serve is refused, never answered with the plain status.
        XCTAssertEqual(errorCode(client.call(3, "status", ["view": "pairings"])), IPCErrorCode.invalidParams)
        XCTAssertEqual(errorCode(client.call(4, "status", ["view": "nope"])), IPCErrorCode.invalidParams)
        XCTAssertEqual(errorCode(client.call(5, "status", ["view": 7])), IPCErrorCode.invalidParams)
    }

    func testInvokeOfUnknownActionAndOversizedSummary() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = try fixture.client()
        XCTAssertEqual(errorCode(client.call(1, "invoke", ["action": "nope"])), IPCErrorCode.invalidParams)
        XCTAssertEqual(errorCode(client.call(2, "invoke", ["action": "loop.long"])), IPCErrorCode.internalError)
    }

    func testRateLimitAnswersRateLimited() throws {
        let now = Locked<Double>(0)
        let limiter = RateLimiter(capacity: 3, refillPerSecond: 1) { now.current }
        let fixture = try ServerFixture(rateLimiter: limiter)
        defer { fixture.stop() }
        let client = try fixture.client()
        XCTAssertNotNil(client.call(1, "status")?["result"])
        XCTAssertNotNil(client.call(2, "status")?["result"])
        XCTAssertNotNil(client.call(3, "status")?["result"])
        XCTAssertEqual(errorCode(client.call(4, "status")), IPCErrorCode.rateLimited)
        now.mutate { $0 = 2000 }
        XCTAssertNotNil(client.call(5, "status")?["result"])
        XCTAssertTrue(fixture.waitForAudit(5).contains { $0.outcome == .rateLimited })
    }

    func testRateLimiterIsPerIdentityAndEvictsOldest() {
        let clock = Locked<Double>(0)
        let limiter = RateLimiter(capacity: 1, refillPerSecond: 1, maxKeys: 4) { clock.current }
        XCTAssertTrue(limiter.tryTake(key: "a"))
        XCTAssertFalse(limiter.tryTake(key: "a"))
        XCTAssertTrue(limiter.tryTake(key: "b"))
        for index in 0..<10 {
            clock.mutate { $0 += 1 }
            XCTAssertTrue(limiter.tryTake(key: "k\(index)"))
        }
        XCTAssertLessThanOrEqual(limiter.keyCount, 4)
        // An evicted bucket was full again anyway.
        XCTAssertTrue(limiter.tryTake(key: "a"))
    }

    func testRateLimitKeyIsOneBucketPerAccount() {
        XCTAssertEqual(IPCServer.rateLimitKey(uid: 501), "uid:501")
        XCTAssertEqual(IPCServer.rateLimitKey(), "uid:\(getuid())")
    }

    func testReconnectingDoesNotRefillTheBucket() throws {
        let limiter = RateLimiter(capacity: 3, refillPerSecond: 0.001) { 0 }
        let fixture = try ServerFixture(rateLimiter: limiter)
        defer { fixture.stop() }
        var limited = 0
        for index in 0..<10 {
            let client = try fixture.client()
            if errorCode(client.call(index, "status")) == IPCErrorCode.rateLimited { limited += 1 }
        }
        XCTAssertEqual(limited, 7)
    }

    func testOversizedRequestClosesTheConnection() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = try fixture.client()
        client.send(String(repeating: "a", count: 2 * 1024 * 1024))
        XCTAssertEqual(errorCode(client.readJSON()), IPCErrorCode.invalidRequest)
        XCTAssertNil(client.readJSON(timeoutMs: 1000))
    }

    func testAuditWritten0600AndNeverHoldsSecrets() throws {
        let directory = try makeSocketDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let auditPath = directory + "/audit/ipc.jsonl"
        let fixture = try ServerFixture(audit: FileAuditLog(path: auditPath))
        defer { fixture.stop() }
        let client = try fixture.client()
        _ = client.call(1, "status")
        _ = client.call(2, "invoke", ["action": "loop.pause", "args": ["secret": "hunter2"]])
        _ = client.call(3, "bogus.method")
        _ = fixture.waitForAudit(3)

        var info = stat()
        XCTAssertEqual(lstat(auditPath, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        let text = try String(contentsOfFile: auditPath, encoding: .utf8)
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertFalse(text.contains("hunter2"))
        let second = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        XCTAssertEqual(second["method"] as? String, "invoke")
        XCTAssertEqual(second["action"] as? String, "loop.pause")
        XCTAssertEqual(second["outcome"] as? String, "ok")
        XCTAssertEqual(second["level"] as? String, "write")
    }

    func testAuditRotatesAndRefusesASymlink() throws {
        let directory = try makeSocketDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/a.jsonl"
        let log = FileAuditLog(path: path, maxBytes: 200, keep: 2)
        for index in 0..<12 { log.record(AuditEntry(connectionId: index, method: "status", outcome: .ok)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + ".1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".3"))

        let target = directory + "/victim"
        FileManager.default.createFile(atPath: target, contents: Data())
        let linked = directory + "/link.jsonl"
        symlink(target, linked)
        FileAuditLog(path: linked).record(AuditEntry(connectionId: 1, method: "status", outcome: .ok))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)).count, 0)
    }
}

final class ServerTransportTests: XCTestCase {
    func testSwiftClientTalksToSwiftServerOverARealSocket() async throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = IPCClient(socketPath: fixture.socketPath, clientName: "swift-client", timeoutMs: 5000)
        let compatibility = try await client.handshake()
        XCTAssertTrue(compatibility.isCompatible)
        let status = try await client.status()
        XCTAssertEqual(status.health, .ok)
        XCTAssertEqual(status.summary, "all good")
        let capabilities = try await client.capabilities()
        XCTAssertEqual(capabilities.methods, IPCProtocol.Method.all)
        // The same account may write without any pairing.
        let invoked = try await client.invoke(action: "loop.pause")
        XCTAssertTrue(invoked.ok)
    }

    func testSubscribeStreamReceivesPublishedEventsAndGap() async throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = IPCClient(socketPath: fixture.socketPath, clientName: "swift-client", timeoutMs: 5000)
        let subscription = try await client.subscribe(types: ["note"], minSeverity: .notice)
        func event(_ id: String, _ type: String, _ severity: Severity) -> Event {
            Event(id: id, source: "t", type: type, severity: severity, title: "t", body: "b", ts: 1)
        }
        // Filtered out by type and by severity.
        XCTAssertEqual(fixture.server.publish(event("e0", "other", .critical)), 0)
        XCTAssertEqual(fixture.server.publish(event("e1", "note", .info)), 0)
        XCTAssertEqual(fixture.server.publish(event("e2", "note", .warning)), 1)
        var iterator = subscription.events.makeAsyncIterator()
        let received = await iterator.next()
        XCTAssertEqual(received?.id, "e2")
        // A body that breaks the envelope rule is never pushed.
        let long = Event(id: "bad", source: "t", type: "note", severity: .critical, title: "t", body: String(repeating: "x", count: 121), ts: 1)
        XCTAssertEqual(fixture.server.publish(long), 0)
    }

    func testListenRefusesUnsafePlacesAndReplacesStaleSockets() throws {
        let directory = try makeSocketDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        func makeServer() -> IPCServer {
            IPCServer(configuration: IPCServerConfiguration(tool: "t", version: "1", status: { StatusResult(health: .ok, summary: "") }))
        }
        // A directory open to others.
        let loose = directory + "/loose"
        mkdir(loose, 0o755)
        XCTAssertThrowsError(try makeServer().listen(path: loose + "/s.sock")) {
            XCTAssertEqual($0 as? IPCServerStartError, .insecureDirectory)
        }
        // A regular file or a symlink where the socket should be.
        let file = directory + "/file.sock"
        FileManager.default.createFile(atPath: file, contents: Data())
        XCTAssertThrowsError(try makeServer().listen(path: file)) { XCTAssertEqual($0 as? IPCServerStartError, .notASocket) }
        let link = directory + "/link.sock"
        symlink(file, link)
        XCTAssertThrowsError(try makeServer().listen(path: link)) { XCTAssertEqual($0 as? IPCServerStartError, .notASocket) }
        // A live server holds the path.
        let path = directory + "/live.sock"
        let first = makeServer()
        try first.listen(path: path)
        XCTAssertThrowsError(try makeServer().listen(path: path)) { XCTAssertEqual($0 as? IPCServerStartError, .addressInUse) }
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        // Stopping removes the socket; a stale file (no listener) is replaced.
        first.stop()
        XCTAssertNotEqual(lstat(path, &info), 0)
        let stale = makeServer()
        try stale.listen(path: path)
        stale.stop()
    }
}

final class SlowClientTests: XCTestCase {
    func testSlowClientIsDropped() throws {
        let fixture = try ServerFixture(requestDeadlineMs: 300)
        defer { fixture.stop() }
        let slow = try fixture.client()
        // Trickle a never-finished line: each byte arrives well inside the idle
        // timeout, so only the whole-request deadline can end it.
        for _ in 0..<12 {
            slow.send(partial: "{")
            usleep(60_000)
        }
        let reply = slow.readJSON(timeoutMs: 2000)
        XCTAssertEqual(errorCode(reply), IPCErrorCode.invalidRequest)
        XCTAssertNil(slow.readJSON(timeoutMs: 1000), "the connection is closed after the error")
        // A prompt client on the same server is unaffected.
        XCTAssertEqual(try fixture.client().call(1, "hello")?["result"] != nil, true)
    }

    func testPromptRequestSurvivesAfterSlowStart() throws {
        let fixture = try ServerFixture(requestDeadlineMs: 2000)
        defer { fixture.stop() }
        let client = try fixture.client()
        XCTAssertNotNil(client.call(1, "hello")?["result"])
        usleep(300_000)
        XCTAssertNotNil(client.call(2, "status")?["result"])
    }
}

final class HighRiskActionListTests: XCTestCase {
    private struct Golden: Decodable {
        let highRisk: [String]
        let downgradedToNormal: [String]
    }

    private func golden() throws -> Golden {
        let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/high-risk-actions.golden.json")
        return try JSONDecoder().decode(Golden.self, from: Data(contentsOf: url))
    }

    func testListMatchesGoldenSharedWithTypeScript() throws {
        XCTAssertEqual(ActionRegistry.highRiskActions, Set(try golden().highRisk))
    }

    func testHighRiskIdsMustBeDeclaredHigh() throws {
        for id in try golden().highRisk {
            let registry = ActionRegistry()
            XCTAssertThrowsError(try registry.registerAction(CapabilityAction(id: id)) { _ in ActionOutcome(ok: true) })
            XCTAssertNoThrow(try registry.registerAction(CapabilityAction(id: id, risk: .high)) { _ in ActionOutcome(ok: true) })
        }
    }

    func testDowngradedIdsRegisterAsNormal() throws {
        for id in try golden().downgradedToNormal {
            XCTAssertFalse(ActionRegistry.highRiskActions.contains(id))
            XCTAssertNoThrow(try ActionRegistry().registerAction(CapabilityAction(id: id)) { _ in ActionOutcome(ok: true) })
        }
    }
}

final class SameAccountTrustTests: XCTestCase {
    func testSameUidWritesWithoutConfirmationAndAuditsTheLevel() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = try fixture.client()
        XCTAssertEqual((client.call(1, "invoke", ["action": "loop.pause"])?["result"] as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertNotNil(client.call(2, "config.set", ["values": ["mode": "x"]])?["result"])
        XCTAssertEqual(fixture.ran.current, ["loop.pause"])
        let entries = fixture.waitForAudit(2)
        XCTAssertEqual(entries.map(\.level), [.write, .write])
        XCTAssertEqual(entries.map(\.outcome), [.ok, .ok])
    }

    func testAuthFieldsAreIgnored() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let reply = try fixture.client().call(1, "invoke", ["action": "loop.pause", "auth": ["token": "lipc_x"]])
        XCTAssertNotNil(reply?["result"])
    }
}

final class HighRiskConfirmationTests: XCTestCase {
    private let args: [String: Any] = ["id": "a1"]

    /// A client already subscribed to confirmations; returns it with its stream.
    private func subscribed(_ fixture: ServerFixture, types: [String]?) throws -> RawClient {
        let watcher = try fixture.client()
        var params: [String: Any] = [:]
        if let types { params["types"] = types }
        XCTAssertNotNil(watcher.call(1, "subscribe", params)?["result"])
        return watcher
    }

    private func proof(from event: [String: Any]?) throws -> (id: String, nonce: String) {
        let params = try XCTUnwrap(event?["params"] as? [String: Any])
        let confirmation = try XCTUnwrap((params["event"] as? [String: Any])?["confirmation"] as? [String: Any])
        return (try XCTUnwrap(confirmation["id"] as? String), try XCTUnwrap(confirmation["nonce"] as? String))
    }

    private func request(_ client: RawClient, id: Int, args: [String: Any]? = nil, proof: (id: String, nonce: String)? = nil, confirm: Bool = true) -> [String: Any]? {
        var params: [String: Any] = ["action": "approval.approve"]
        if let args { params["args"] = args }
        if confirm { params["confirm"] = true }
        if let proof { params["confirmation"] = ["id": proof.id, "nonce": proof.nonce] }
        return client.call(id, "invoke", params)
    }

    func testUnconfirmedHighRiskDoesNotRunAndNeverLeaksTheNonce() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let watcher = try subscribed(fixture, types: ["confirmation.requested"])
        let client = try fixture.client()
        let reply = client.call(1, "invoke", ["action": "approval.approve", "args": args])
        XCTAssertEqual(errorCode(reply), IPCErrorCode.confirmationRequired)
        let error = try XCTUnwrap(reply?["error"] as? [String: Any])
        XCTAssertEqual(error["message"] as? String, "High-risk action: needs human confirmation")
        let data = try XCTUnwrap(error["data"] as? [String: Any])
        XCTAssertEqual(data["code"] as? String, "CONFIRMATION_REQUIRED")
        let confirmationId = try XCTUnwrap(data["confirmationId"] as? String)
        XCTAssertTrue(confirmationId.hasPrefix("cfm_"))
        XCTAssertEqual(confirmationId.count, 4 + 32)
        XCTAssertEqual(fixture.ran.current, [])

        let event = watcher.readJSON()
        let granted = try proof(from: event)
        XCTAssertEqual(granted.id, confirmationId)
        XCTAssertEqual(granted.nonce.count, 32)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: reply as Any), as: UTF8.self)
        XCTAssertFalse(text.contains(granted.nonce), "the nonce must never be in the response")
        let pushed = try XCTUnwrap((event?["params"] as? [String: Any])?["event"] as? [String: Any])
        XCTAssertEqual(pushed["type"] as? String, "confirmation.requested")
        XCTAssertEqual(pushed["source"] as? String, "test-daemon")
        XCTAssertEqual(pushed["severity"] as? String, "notice")
        XCTAssertEqual(pushed["body"] as? String, "approval.approve")
        XCTAssertEqual(pushed["title"] as? String, "approval.approve")
        XCTAssertEqual(pushed["id"] as? String, "confirm-\(confirmationId)")
        XCTAssertEqual(pushed["actions"] as? [String], [])

        // The event is not in the audit, and neither is the nonce.
        let entry = fixture.waitForAudit(2).first { $0.method == "invoke" }
        XCTAssertEqual(entry?.outcome, .confirmationRequired)
        XCTAssertEqual(entry?.level, .highRisk)
        XCTAssertEqual(entry?.action, "approval.approve")
    }

    func testConfirmTrueWithoutAProofIsTreatedAsUnconfirmed() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = try fixture.client()
        XCTAssertEqual(errorCode(request(client, id: 1)), IPCErrorCode.confirmationRequired)
        XCTAssertEqual(fixture.ran.current, [])
    }

    func testOnlyExplicitTypeSubscriptionsGetTheEvent() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let unspecified = try subscribed(fixture, types: nil)
        let other = try subscribed(fixture, types: ["note"])
        let explicit = try subscribed(fixture, types: ["note", "confirmation.requested"])
        _ = request(try fixture.client(), id: 1, confirm: false)
        XCTAssertNotNil(explicit.readJSON())
        XCTAssertNil(unspecified.readJSON(timeoutMs: 300))
        XCTAssertNil(other.readJSON(timeoutMs: 300))
        // Ordinary events still reach a subscription without types.
        XCTAssertEqual(fixture.server.publish(Event(id: "n", source: "t", type: "note", severity: .info, title: "t", body: "b", ts: 1)), 3)
    }

    func testProofRunsTheActionExactlyOnce() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let watcher = try subscribed(fixture, types: ["confirmation.requested"])
        let client = try fixture.client()
        _ = request(client, id: 1, args: args, confirm: false)
        let granted = try proof(from: watcher.readJSON())
        let done = request(client, id: 2, args: args, proof: granted)
        XCTAssertEqual((done?["result"] as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertEqual(fixture.ran.current, ["approval.approve"])
        XCTAssertEqual(errorCode(request(client, id: 3, args: args, proof: granted)), IPCErrorCode.unauthorized)
        XCTAssertEqual(fixture.ran.current, ["approval.approve"])
    }

    func testWrongNonceBurnsTheEntry() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let watcher = try subscribed(fixture, types: ["confirmation.requested"])
        let client = try fixture.client()
        _ = request(client, id: 1, confirm: false)
        let granted = try proof(from: watcher.readJSON())
        let reply = request(client, id: 2, proof: (granted.id, String(repeating: "0", count: 32)))
        XCTAssertEqual(errorCode(reply), IPCErrorCode.unauthorized)
        XCTAssertEqual((reply?["error"] as? [String: Any])?["message"] as? String, "Confirmation invalid or expired")
        // The right nonce no longer works.
        XCTAssertEqual(errorCode(request(client, id: 3, proof: granted)), IPCErrorCode.unauthorized)
        XCTAssertEqual(fixture.ran.current, [])
        XCTAssertEqual(fixture.waitForAudit(4).filter { $0.method == "invoke" }.map(\.outcome), [.confirmationRequired, .denied, .denied])
    }

    func testChangedArgsAreRefusedAndBurnTheEntry() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let watcher = try subscribed(fixture, types: ["confirmation.requested"])
        let client = try fixture.client()
        _ = request(client, id: 1, args: args, confirm: false)
        let granted = try proof(from: watcher.readJSON())
        XCTAssertEqual(errorCode(request(client, id: 2, args: ["id": "other"], proof: granted)), IPCErrorCode.unauthorized)
        XCTAssertEqual(errorCode(request(client, id: 3, args: args, proof: granted)), IPCErrorCode.unauthorized)
        XCTAssertEqual(fixture.ran.current, [])
    }

    func testExpiredConfirmationIsRefused() throws {
        let clock = Locked<Double>(1_000)
        let fixture = try ServerFixture(confirmationClock: { clock.current })
        defer { fixture.stop() }
        let watcher = try subscribed(fixture, types: ["confirmation.requested"])
        let client = try fixture.client()
        _ = request(client, id: 1, confirm: false)
        let granted = try proof(from: watcher.readJSON())
        clock.mutate { $0 += 121 }
        XCTAssertEqual(errorCode(request(client, id: 2, proof: granted)), IPCErrorCode.unauthorized)
        XCTAssertEqual(fixture.ran.current, [])
    }

    func testStillValidJustBeforeTheTTL() throws {
        let clock = Locked<Double>(1_000)
        let fixture = try ServerFixture(confirmationClock: { clock.current })
        defer { fixture.stop() }
        let watcher = try subscribed(fixture, types: ["confirmation.requested"])
        let client = try fixture.client()
        _ = request(client, id: 1, confirm: false)
        let granted = try proof(from: watcher.readJSON())
        clock.mutate { $0 += 119 }
        XCTAssertNotNil(request(client, id: 2, proof: granted)?["result"])
    }

    func testAnUnknownProofIsRefused() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        XCTAssertEqual(errorCode(request(try fixture.client(), id: 1, proof: ("cfm_nope", "00"))), IPCErrorCode.unauthorized)
    }

    func testAMalformedProofIsInvalidParams() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = try fixture.client()
        XCTAssertEqual(
            errorCode(client.call(1, "invoke", ["action": "approval.approve", "confirm": true, "confirmation": ["id": 1]])),
            IPCErrorCode.invalidParams
        )
    }

    func testUnknownActionStaysInvalidParams() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        XCTAssertEqual(errorCode(try fixture.client().call(1, "invoke", ["action": "nope", "confirm": true])), IPCErrorCode.invalidParams)
    }

    func testPendingConfirmationsAreCappedAtThirtyTwo() {
        let store = ConfirmationStore()
        let first = store.create(action: "a", args: [:])
        for _ in 0..<32 { _ = store.create(action: "a", args: [:]) }
        XCTAssertEqual(store.count, 32)
        XCTAssertFalse(store.consume(id: first.id, nonce: first.nonce, action: "a", args: [:]), "the oldest was dropped")
    }

    func testArgsDigestIgnoresKeyOrderButNotValues() {
        let a: ActionArgs = ["x": 1, "y": "z"]
        let b: ActionArgs = ["y": "z", "x": 1]
        XCTAssertEqual(ConfirmationStore.digest(action: "k", args: a), ConfirmationStore.digest(action: "k", args: b))
        XCTAssertNotEqual(ConfirmationStore.digest(action: "k", args: a), ConfirmationStore.digest(action: "k", args: ["x": 2, "y": "z"]))
        XCTAssertNotEqual(ConfirmationStore.digest(action: "k", args: a), ConfirmationStore.digest(action: "j", args: a))
    }

    func testClientInvokeThrowsConfirmationRequiredThenSucceedsWithTheProof() async throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let ipc = IPCClient(socketPath: fixture.socketPath, clientName: "swift-client", timeoutMs: 5000)
        let subscription = try await ipc.subscribe(types: [IPCProtocol.confirmationEventType])
        var confirmationId = ""
        do {
            _ = try await ipc.invoke(action: "approval.approve")
            XCTFail("a high-risk call must ask for confirmation")
        } catch let IPCError.confirmationRequired(id) {
            confirmationId = id
        }
        var iterator = subscription.events.makeAsyncIterator()
        let event = await iterator.next()
        let granted = try XCTUnwrap(event?.confirmation)
        XCTAssertEqual(granted.id, confirmationId)
        let result = try await ipc.invoke(action: "approval.approve", confirm: true, confirmation: granted)
        XCTAssertTrue(result.ok)
        XCTAssertEqual(fixture.ran.current, ["approval.approve"])
    }
}
