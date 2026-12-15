import Darwin
import Foundation
import LilasIPC
import XCTest
@testable import LilasIPCServer

final class ServerAuthorizationTests: XCTestCase {
    private let signed = VerifiedPeer(identifier: "com.lilas.test.good", teamId: "TEAM123456")

    func testUnsignedPeerCannotInvoke() throws {
        let fixture = try ServerFixture(
            authorizer: DefaultAuthorizer(pairing: PairingAuthorizer(store: FilePairingStore(path: "/nonexistent"))),
            verifier: StubPeerVerifier(answer: .rejected("requirement-not-satisfied"))
        )
        defer { fixture.stop() }
        let client = try fixture.client()
        XCTAssertEqual(errorCode(client.call(1, "invoke", ["action": "loop.pause"])), IPCErrorCode.unauthorized)
        XCTAssertEqual(errorCode(client.call(2, "config.set", ["values": ["mode": "x"]])), IPCErrorCode.unauthorized)
        // Read level stays open to anyone who reaches the 0600 socket.
        XCTAssertEqual((client.call(3, "status")?["result"] as? [String: Any])?["health"] as? String, "ok")
        XCTAssertEqual(fixture.ran.current, [])
        let entries = fixture.waitForAudit(3)
        XCTAssertEqual(entries.first?.outcome, .denied)
        XCTAssertNil(entries.first?.peer)
    }

    func testMissingPeerEvidenceFailsClosed() throws {
        let fixture = try ServerFixture(
            authorizer: DefaultAuthorizer(pairing: PairingAuthorizer(store: FilePairingStore(path: "/nonexistent")))
        )
        defer { fixture.stop() }
        // Default verifier denies everyone.
        XCTAssertEqual(errorCode(try fixture.client().call(1, "invoke", ["action": "loop.pause"])), IPCErrorCode.unauthorized)
    }

    func testVerifiedPeerCanInvokeAndSetConfig() throws {
        let fixture = try ServerFixture(
            authorizer: DefaultAuthorizer(pairing: PairingAuthorizer(store: FilePairingStore(path: "/nonexistent"))),
            verifier: StubPeerVerifier(answer: .verified(signed))
        )
        defer { fixture.stop() }
        let client = try fixture.client()
        let invoked = client.call(1, "invoke", ["action": "loop.pause", "args": ["minutes": 30]])
        XCTAssertEqual((invoked?["result"] as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertEqual(fixture.ran.current, ["loop.pause"])
        XCTAssertNotNil(client.call(2, "config.set", ["values": ["mode": "quiet"]])?["result"])
        let entries = fixture.waitForAudit(2)
        XCTAssertEqual(entries.first?.peer, "com.lilas.test.good")
        XCTAssertEqual(entries.first?.source, .verifiedPeer)
        XCTAssertEqual(entries.first?.action, "loop.pause")
    }

    func testHighRiskNeedsVerifiedPeerAndConfirm() throws {
        let verified = try ServerFixture(
            authorizer: DefaultAuthorizer(pairing: PairingAuthorizer(store: FilePairingStore(path: "/nonexistent"))),
            verifier: StubPeerVerifier(answer: .verified(signed))
        )
        defer { verified.stop() }
        let client = try verified.client()
        XCTAssertEqual(errorCode(client.call(1, "invoke", ["action": "pairing.revoke"])), IPCErrorCode.confirmationRequired)
        XCTAssertEqual(verified.ran.current, [])
        XCTAssertNotNil(client.call(2, "invoke", ["action": "pairing.revoke", "confirm": true])?["result"])
        XCTAssertEqual(verified.ran.current, ["pairing.revoke"])
    }

    func testPairedTokenCanInvokeWithinScope() throws {
        let fixtureTokens = try TokenFixture.load()
        let token = try XCTUnwrap(fixtureTokens.examples.first { $0.valid }?.token)
        let directory = try makeSocketDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let nowMs = Date().timeIntervalSince1970 * 1000
        let path = try writePairings([
            PairingRecord(
                id: "p1", label: "t", hash: PairingToken.hash(token), scopes: ["loop.pause", "pairing.revoke"],
                createdAt: nowMs - 1000, expiresAt: nowMs + 3_600_000
            ),
        ], in: directory)
        let fixture = try ServerFixture(
            authorizer: DefaultAuthorizer(pairing: PairingAuthorizer(store: FilePairingStore(path: path)))
        )
        defer { fixture.stop() }
        let client = try fixture.client()
        let auth: [String: Any] = ["token": token]

        let inScope = client.call(1, "invoke", ["action": "loop.pause", "auth": auth])
        XCTAssertEqual((inScope?["result"] as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertEqual(fixture.ran.current, ["loop.pause"])
        // Outside the scope list.
        XCTAssertEqual(errorCode(client.call(2, "invoke", ["action": "loop.resume", "auth": auth])), IPCErrorCode.unauthorized)
        // High-risk is refused even when listed in the scope.
        XCTAssertEqual(
            errorCode(client.call(3, "invoke", ["action": "pairing.revoke", "confirm": true, "auth": auth])),
            IPCErrorCode.unauthorized
        )
        // config.set needs its own scope.
        XCTAssertEqual(errorCode(client.call(4, "config.set", ["values": ["a": 1], "auth": auth])), IPCErrorCode.unauthorized)
        // Read level is allowed.
        XCTAssertNotNil(client.call(5, "status", ["auth": auth])?["result"])
        // No token and no verified peer: the same action is refused.
        XCTAssertEqual(errorCode(client.call(6, "invoke", ["action": "loop.pause"])), IPCErrorCode.unauthorized)
        XCTAssertEqual(fixture.ran.current, ["loop.pause"])
        XCTAssertEqual(fixture.waitForAudit(6)[0].source, .pairingToken)
    }

    func testBadTokensAreDeniedEvenForRead() throws {
        let token = try XCTUnwrap(TokenFixture.load().examples.first?.token)
        let directory = try makeSocketDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let nowMs = Date().timeIntervalSince1970 * 1000
        let path = try writePairings([
            PairingRecord(id: "expired", hash: PairingToken.hash(token), scopes: ["loop.pause"], createdAt: nowMs - 2000, expiresAt: nowMs - 1000),
            PairingRecord(id: "revoked", hash: PairingToken.hash("lipc_" + String(repeating: "A", count: 43)), scopes: ["loop.pause"],
                          createdAt: nowMs - 2000, expiresAt: nowMs + 100_000, revokedAt: nowMs - 10),
        ], in: directory)
        let fixture = try ServerFixture(authorizer: DefaultAuthorizer(pairing: PairingAuthorizer(store: FilePairingStore(path: path))))
        defer { fixture.stop() }
        let client = try fixture.client()
        let revokedToken = "lipc_" + String(repeating: "A", count: 43)
        for (index, candidate) in [token, revokedToken, "lipc_short", "", "lipc_" + String(repeating: "B", count: 43)].enumerated() {
            let response = client.call(index + 1, "status", ["auth": ["token": candidate]])
            XCTAssertEqual(errorCode(response), IPCErrorCode.unauthorized, "token \(candidate)")
        }
        // A token field of the wrong type is a presented-but-invalid token.
        XCTAssertEqual(errorCode(client.call(9, "status", ["auth": ["token": 12]])), IPCErrorCode.unauthorized)
    }

    func testPairingFileWithLooseModeIsIgnored() throws {
        let token = try XCTUnwrap(TokenFixture.load().examples.first?.token)
        let directory = try makeSocketDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let nowMs = Date().timeIntervalSince1970 * 1000
        let path = try writePairings(
            [PairingRecord(id: "p", hash: PairingToken.hash(token), scopes: ["loop.pause"], createdAt: nowMs, expiresAt: nowMs + 100_000)],
            in: directory, mode: 0o644
        )
        let fixture = try ServerFixture(authorizer: DefaultAuthorizer(pairing: PairingAuthorizer(store: FilePairingStore(path: path))))
        defer { fixture.stop() }
        XCTAssertEqual(
            errorCode(try fixture.client().call(1, "invoke", ["action": "loop.pause", "auth": ["token": token]])),
            IPCErrorCode.unauthorized
        )
    }

    func testTokenFixtureFromTSVerifies() throws {
        let file = try TokenFixture.load()
        XCTAssertFalse(file.examples.isEmpty)
        for example in file.examples {
            XCTAssertEqual(PairingToken.isWellFormed(example.token), example.valid)
            XCTAssertEqual(PairingToken.hash(example.token), example.sha256)
        }
        for invalid in file.invalid {
            XCTAssertFalse(PairingToken.isWellFormed(invalid), invalid)
        }
    }
}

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

    func testInvokeOfUnknownActionAndOversizedSummary() throws {
        let fixture = try ServerFixture(authorizer: AllowAllAuthorizer())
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

    func testRateLimitKeyFollowsIdentity() {
        XCTAssertEqual(IPCServer.rateLimitKey(nil, uid: 501), "uid:501")
        XCTAssertEqual(IPCServer.rateLimitKey(VerifiedPeer(identifier: "com.x", teamId: "T1")), "peer:T1:com.x")
        XCTAssertNotEqual(
            IPCServer.rateLimitKey(VerifiedPeer(identifier: "com.x", teamId: "T1")),
            IPCServer.rateLimitKey(VerifiedPeer(identifier: "com.x", teamId: "T2"))
        )
    }

    func testReconnectingDoesNotRefillAnUnverifiedCallersBucket() throws {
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

    func testReconnectingDoesNotRefillAVerifiedCallersBucket() throws {
        let limiter = RateLimiter(capacity: 3, refillPerSecond: 0.001) { 0 }
        let fixture = try ServerFixture(
            verifier: StubPeerVerifier(answer: .verified(VerifiedPeer(identifier: "com.lilas.test.good", teamId: "T1"))),
            rateLimiter: limiter
        )
        defer { fixture.stop() }
        var limited = 0
        for index in 0..<10 {
            let client = try fixture.client()
            // Two requests per connection, a fresh connection each round.
            for call in 0..<2 where errorCode(client.call(index * 2 + call, "status")) == IPCErrorCode.rateLimited { limited += 1 }
        }
        XCTAssertEqual(limited, 17)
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
        let token = try XCTUnwrap(TokenFixture.load().examples.first?.token)
        let fixture = try ServerFixture(audit: FileAuditLog(path: auditPath))
        defer { fixture.stop() }
        let client = try fixture.client()
        _ = client.call(1, "status")
        _ = client.call(2, "invoke", ["action": "loop.pause", "args": ["secret": "hunter2"], "auth": ["token": token]])
        _ = client.call(3, "bogus.method")
        _ = fixture.waitForAudit(3)

        var info = stat()
        XCTAssertEqual(lstat(auditPath, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        let text = try String(contentsOfFile: auditPath, encoding: .utf8)
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertFalse(text.contains(token))
        XCTAssertFalse(text.contains("hunter2"))
        let second = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        XCTAssertEqual(second["method"] as? String, "invoke")
        XCTAssertEqual(second["action"] as? String, "loop.pause")
        XCTAssertEqual(second["outcome"] as? String, "denied")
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
        // The server has no verified peer for this client, so write is refused.
        do {
            _ = try await client.invoke(action: "loop.pause")
            XCTFail("an unverified client must not invoke")
        } catch IPCError.remote(let code, _) {
            XCTAssertEqual(code, IPCErrorCode.unauthorized)
        }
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

    func testServeAdoptedDescriptorTrustsOnlyTheVouchedPeer() throws {
        let fixture = try ServerFixture(
            authorizer: DefaultAuthorizer(pairing: PairingAuthorizer(store: FilePairingStore(path: "/nonexistent")))
        )
        defer { fixture.stop() }
        func pair() throws -> (RawClient, Int32) {
            var fds: [Int32] = [0, 0]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
            return (RawClient(adopting: fds[0]), fds[1])
        }
        let (vouchedClient, vouchedEnd) = try pair()
        XCTAssertTrue(fixture.server.serve(adoptedDescriptor: vouchedEnd, verifiedPeer: VerifiedPeer(identifier: "com.lilas.front")))
        XCTAssertNotNil(vouchedClient.call(1, "invoke", ["action": "loop.pause"])?["result"])

        let (strangerClient, strangerEnd) = try pair()
        XCTAssertTrue(fixture.server.serve(adoptedDescriptor: strangerEnd, verifiedPeer: nil))
        XCTAssertEqual(errorCode(strangerClient.call(1, "invoke", ["action": "loop.pause"])), IPCErrorCode.unauthorized)
        XCTAssertEqual(fixture.waitForAudit(2).first?.peer, "com.lilas.front")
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

/// Test-only: allows every level.
struct AllowAllAuthorizer: Authorizer {
    func authorize(_ request: AuthRequest) -> AuthDecision { .allowed(.verifiedPeer) }
}
