import Darwin
import XCTest
@testable import LilasIPC

final class IPCClientTests: XCTestCase {
    private var servers: [TestServer] = []

    override func tearDown() {
        servers.forEach { $0.stop() }
        servers = []
    }

    private func start(_ handler: @escaping @Sendable (ServerConnection) -> Void) throws -> TestServer {
        let server = try TestServer(handler: handler)
        servers.append(server)
        return server
    }

    private func client(_ server: TestServer, timeoutMs: Int = 3_000) -> IPCClient {
        IPCClient(socketPath: server.socketPath, clientName: "tests", clientVersion: "0", timeoutMs: timeoutMs)
    }

    func testReadAndWriteMethodsAgainstFixtureServer() async throws {
        let server = try start(fixtureResponder())
        let ipc = client(server)

        let hello = try await ipc.hello()
        XCTAssertEqual(hello.tool, "lilas")
        let caps = try await ipc.capabilities()
        XCTAssertEqual(caps.methods.count, 7)
        let status = try await ipc.status()
        XCTAssertEqual(status.summary, "2 jobs running")
        let invoked = try await ipc.invoke(action: "loop.pause", args: ["minutes": 30])
        XCTAssertEqual(invoked.summary, "paused for 30 minutes")
        let values = try await ipc.configGet(keys: ["notifications.disabled"])
        XCTAssertEqual(values.values["notifications.disabled"], .bool(false))
        let set = try await ipc.configSet(values: ["notifications.disabled": true])
        XCTAssertTrue(set.ok)
    }

    func testMajorMismatchDegrades() async throws {
        let server = try start { connection in
            defer { connection.close() }
            while let line = connection.readLine() {
                let id = ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["id"] ?? 1
                connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"tool":"future","version":"9.0.0","protocol":"2.0"}}"#)
            }
        }
        let ipc = client(server)
        let outcome = try await ipc.handshake()
        guard case let .degraded(hello) = outcome else { return XCTFail("expected degraded, got \(outcome)") }
        XCTAssertEqual(hello?.protocolVersion, "2.0")

        do {
            _ = try await ipc.status()
            XCTFail("status must refuse on a degraded client")
        } catch let error as IPCError {
            XCTAssertEqual(error, .incompatibleProtocol(server: "2.0"))
        }
    }

    func testMinorMismatchStaysCompatible() async throws {
        let server = try start { connection in
            defer { connection.close() }
            while let line = connection.readLine() {
                let id = ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["id"] ?? 1
                connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"tool":"lilas","version":"1.3.0","protocol":"1.7"}}"#)
            }
        }
        let outcome = try await client(server).handshake()
        XCTAssertTrue(outcome.isCompatible)
    }

    func testUnsupportedProtocolErrorDegrades() async throws {
        let server = try start { connection in
            defer { connection.close() }
            while let line = connection.readLine() {
                let id = ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["id"] ?? 1
                connection.write(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32004,"message":"unsupported"}}"#)
            }
        }
        let outcome = try await client(server).handshake()
        XCTAssertEqual(outcome, .degraded(nil))
    }

    func testUnknownMethodSurfacesRemoteError() async throws {
        let server = try start(fixtureResponder())
        let ipc = client(server)
        _ = try await ipc.handshake()
        // Reach past the public surface to send a method outside the fixed set.
        let connection = try SocketConnection(path: server.socketPath, uid: getuid(), maxLineBytes: 1 << 20, timeoutMs: 2_000)
        defer { connection.close() }
        try connection.send(Data(#"{"jsonrpc":"2.0","id":8,"method":"desktop.watch"}"#.utf8 + [10]), timeoutMs: 2_000)
        let line = try XCTUnwrap(try connection.readLine(timeoutMs: 2_000))
        let response = try JSONDecoder().decode(IPCResponse<EmptyParams>.self, from: line)
        XCTAssertEqual(response.error?.code, IPCErrorCode.methodNotFound)
    }

    func testReadResultWithForbiddenFieldIsRejected() async throws {
        let server = try start { connection in
            defer { connection.close() }
            while let line = connection.readLine() {
                let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
                let id = object?["id"] ?? 1
                if object?["method"] as? String == "hello" {
                    connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"tool":"lilas","version":"1","protocol":"1.0"}}"#)
                } else {
                    connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"health":"ok","summary":"x","body":"secret"}}"#)
                }
            }
        }
        do {
            _ = try await client(server).status()
            XCTFail("expected forbiddenField")
        } catch let error as IPCError {
            XCTAssertEqual(error, .forbiddenField("body"))
        }
    }

    func testRejectsSymlinkedSocket() async throws {
        let server = try start(fixtureResponder())
        let link = server.directory + "/link.sock"
        XCTAssertEqual(symlink(server.socketPath, link), 0)
        let ipc = IPCClient(socketPath: link, clientName: "tests", timeoutMs: 2_000)
        do {
            _ = try await ipc.hello()
            XCTFail("a symlinked socket must be refused")
        } catch let error as IPCError {
            XCTAssertEqual(error, .unavailable(.notASocket))
        }
    }

    func testRejectsOpenDirectoryAndMissingSocket() async throws {
        let server = try start(fixtureResponder())
        chmod(server.directory, 0o755)
        XCTAssertThrowsError(try SocketSecurity.check(path: server.socketPath)) {
            XCTAssertEqual($0 as? IPCError, .unavailable(.insecureDirectory))
        }
        chmod(server.directory, 0o700)
        XCTAssertThrowsError(try SocketSecurity.check(path: server.directory + "/none.sock")) {
            XCTAssertEqual($0 as? IPCError, .unavailable(.noSocket))
        }
        XCTAssertThrowsError(try SocketSecurity.check(path: server.socketPath, uid: getuid() &+ 1)) {
            XCTAssertEqual($0 as? IPCError, .unavailable(.foreignOwner))
        }
    }

    func testSubscribeStreamEndsOnDisconnect() async throws {
        let eventLine = try Fixtures.line("event.notification.json")
        let server = try start { connection in
            defer { connection.close() }
            while let line = connection.readLine() {
                let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
                let id = object?["id"] ?? 1
                if object?["method"] as? String == "hello" {
                    connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"tool":"lilas","version":"1","protocol":"1.0"}}"#)
                } else if object?["method"] as? String == "subscribe" {
                    connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"subscription":"sub-1"}}"#)
                    connection.write(eventLine)
                    // an event for another subscription and one that breaks the body rule are skipped
                    connection.write(#"{"jsonrpc":"2.0","method":"event","params":{"subscription":"other","event":{"id":"x","source":"s","type":"t","severity":"info","title":"t","body":"b","ts":1}}}"#)
                    connection.write(#"{"jsonrpc":"2.0","method":"event","params":{"subscription":"sub-1","event":{"id":"y","source":"s","type":"t","severity":"info","title":"t","body":"two\nlines","ts":1}}}"#)
                    return // closing the connection ends the stream
                }
            }
        }
        let subscription = try await client(server).subscribe(types: ["loop.job.failed"], minSeverity: .notice)
        XCTAssertEqual(subscription.id, "sub-1")
        var received: [Event] = []
        for await event in subscription.events { received.append(event) }
        XCTAssertEqual(received.map(\.id), ["evt-1"])
    }

    func testStoppingIterationClosesTheConnection() async throws {
        let closed = expectation(description: "server saw the client disconnect")
        let server = try start { connection in
            var subscribed = false
            while let line = connection.readLine() {
                let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
                let id = object?["id"] ?? 1
                if object?["method"] as? String == "hello" {
                    connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"tool":"lilas","version":"1","protocol":"1.0"}}"#)
                } else {
                    subscribed = true
                    connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"subscription":"sub-1"}}"#)
                }
            }
            // hello uses its own connection; only the subscribe one counts.
            if subscribed { closed.fulfill() }
            connection.close()
        }
        // The subscription connection is the second one; hello used its own.
        do {
            let subscription = try await client(server).subscribe()
            var iterator = subscription.events.makeAsyncIterator()
            let task = Task { await iterator.next() }
            try await Task.sleep(nanoseconds: 200_000_000)
            task.cancel()
        }
        await fulfillment(of: [closed], timeout: 5)
    }

    func testTimesOutWhenPeerNeverAnswers() async throws {
        let server = try start { connection in
            while connection.readLine() != nil {}
            connection.close()
        }
        do {
            _ = try await client(server, timeoutMs: 300).hello()
            XCTFail("expected timeout")
        } catch let error as IPCError {
            XCTAssertEqual(error, .timedOut(afterMs: 300))
        }
    }

    // MARK: - Server identity

    private struct Verdict: IPCServerVerifier {
        let trusted: Bool
        func isTrusted(auditToken: Data?) -> Bool { trusted && auditToken != nil }
    }

    func testAServerTheVerifierRefusesNeverSeesARequest() async throws {
        let received = Counter()
        let server = try start { connection in
            if connection.readLine() != nil { received.bump() }
        }
        let ipc = IPCClient(
            socketPath: server.socketPath, clientName: "tests", timeoutMs: 1_500,
            serverVerifier: Verdict(trusted: false)
        )
        do {
            _ = try await ipc.hello()
            XCTFail("a refused server must not answer")
        } catch let error as IPCError {
            XCTAssertEqual(error, .unavailable(.untrustedServer))
        }
        usleep(200_000)
        XCTAssertEqual(received.value, 0)
    }

    func testATrustedServerIsServedAndTheKernelNamedIt() async throws {
        let server = try start(fixtureResponder())
        let ipc = IPCClient(socketPath: server.socketPath, clientName: "tests", timeoutMs: 3_000, serverVerifier: Verdict(trusted: true))
        let hello = try await ipc.hello()
        XCTAssertEqual(hello.tool, "lilas")
    }

    func testASwappedInServerFailsTheRealCodeSignatureCheck() async throws {
        // The test process is not the gate: a program that took over the
        // socket path is turned away by the real Security check.
        let server = try start(fixtureResponder())
        let ipc = IPCClient(
            socketPath: server.socketPath, clientName: "tests", timeoutMs: 1_500,
            serverVerifier: SecCodeServerVerifier(identifier: "com.lilas.ipc-gate", allowAdHoc: true)
        )
        do {
            _ = try await ipc.hello()
            XCTFail("an impostor must be refused")
        } catch let error as IPCError {
            XCTAssertEqual(error, .unavailable(.untrustedServer))
        }
    }

    func testTheVerifierTrustsNobodyWithoutATeamOrTheAdHocSwitch() {
        XCTAssertNil(SecCodeServerVerifier(identifier: "com.lilas.ipc-gate").requirement)
        XCTAssertNil(SecCodeServerVerifier(identifier: "bad id", allowAdHoc: true).requirement)
        XCTAssertNil(SecCodeServerVerifier(identifier: "a.b", teamId: #"X" or "1"="1"#).requirement)
        XCTAssertTrue(SecCodeServerVerifier(identifier: "a.b", teamId: "ABCDE12345").requirement?.hasPrefix("anchor apple generic") == true)
        XCTAssertFalse(SecCodeServerVerifier(identifier: "a.b").isTrusted(auditToken: Data(repeating: 1, count: 32)))
        XCTAssertFalse(SecCodeServerVerifier(identifier: "a.b", allowAdHoc: true).isTrusted(auditToken: nil))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func bump() { lock.withLock { count += 1 } }
}
