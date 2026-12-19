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

    func testTelemetrySendsTheViewParamsAndKeepsThePartialFlag() async throws {
        let server = try start { connection in
            defer { connection.close() }
            while let line = connection.readLine() {
                let request = ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any]) ?? [:]
                let id = request["id"] ?? 1
                if request["method"] as? String == "hello" {
                    connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"tool":"lilas","version":"1.0.0","protocol":"1.0"}}"#)
                    continue
                }
                let params = (request["params"] as? [String: Any]) ?? [:]
                let echoed = ["view", "chart", "range", "loop"].compactMap { key in (params[key] as? String).map { "\(key)=\($0)" } }
                    .joined(separator: ",")
                connection.write(
                    #"{"jsonrpc":"2.0","id":\#(id),"result":{"health":"ok","summary":"\#(echoed)","metrics":[{"name":"telemetry.kpi.wakesToday","value":3,"series":[{"ts":1,"value":2},{"ts":2,"value":3,"partial":true}]}],"items":[]}}"#
                )
            }
        }
        let result = try await client(server).telemetry(chart: "kpi", range: "7d")
        XCTAssertEqual(result.summary, "view=telemetry,chart=kpi,range=7d")
        XCTAssertEqual(result.metrics.first?.series?.map(\.partial), [nil, true])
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

    // MARK: - Human confirmation

    func testInvokeSurfacesAConfirmationRequestAsATypedError() async throws {
        let server = try start { connection in
            defer { connection.close() }
            while let line = connection.readLine() {
                let text = String(decoding: line, as: UTF8.self)
                let id = (try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["id"] ?? 0
                if text.contains(#""method":"hello""#) {
                    connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"tool":"t","version":"1","protocol":"1.0"}}"#)
                } else {
                    connection.write(
                        #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32003,"message":"High-risk action: needs human confirmation","data":{"code":"CONFIRMATION_REQUIRED","confirmationId":"cfm_abc"}}}"#
                    )
                }
            }
        }
        let ipc = client(server)
        do {
            _ = try await ipc.invoke(action: "approval.approve")
            XCTFail("expected a confirmation request")
        } catch let error as IPCError {
            XCTAssertEqual(error, .confirmationRequired(id: "cfm_abc"))
        }
    }

    // MARK: - Peer gate

    /// Records what each accepted connection received.
    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var connectionMethods: [[String]] = []
        func add(_ methods: [String]) { lock.withLock { connectionMethods.append(methods) } }
        var perConnection: [[String]] { lock.withLock { connectionMethods } }
    }

    private func recordingServer(_ tally: Tally) throws -> TestServer {
        try start { connection in
            defer { connection.close() }
            var methods: [String] = []
            while let line = connection.readLine() {
                let request = ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any]) ?? [:]
                let id = request["id"] ?? 0
                let method = (request["method"] as? String) ?? ""
                methods.append(method)
                tally.add(methods)
                if method == "hello" {
                    connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"tool":"t","version":"1","protocol":"1.0"}}"#)
                } else {
                    connection.write(#"{"jsonrpc":"2.0","id":\#(id),"result":{"ok":true,"summary":"done"}}"#)
                }
            }
        }
    }

    func testThePeerGateRunsOnTheConnectionThatThenCarriesTheRequest() async throws {
        let tally = Tally()
        let server = try recordingServer(tally)
        let gated = Locked<[Int32]>([])
        let requestsSeenByGate = Locked<[Int]>([])
        let ipc = client(server)
        _ = try await ipc.invoke(action: "secret.import", args: ["key": "k"], peerGate: { descriptor in
            gated.mutate { $0.append(descriptor) }
            // A connected socket, and no request has been written yet.
            var address = sockaddr_un()
            var length = socklen_t(MemoryLayout<sockaddr_un>.size)
            let named = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(descriptor, $0, &length) }
            }
            XCTAssertEqual(named, 0)
            requestsSeenByGate.mutate { $0.append(tally.perConnection.filter { $0.contains("invoke") }.count) }
            return nil
        })
        XCTAssertEqual(gated.value.count, 1, "the gate ran once, on one connection")
        XCTAssertEqual(requestsSeenByGate.value, [0], "before the gate returned nothing had been sent")
        // `hello` has its own connection and carries no secret; `invoke` has one, used once.
        let invokeConnections = tally.perConnection.filter { $0.contains("invoke") }
        XCTAssertEqual(invokeConnections.count, 1)
        XCTAssertEqual(invokeConnections.first, ["invoke"], "nothing else shares the vetted connection")
    }

    func testARefusedPeerGetsNoRequestAndIsNotRetried() async throws {
        let tally = Tally()
        let server = try recordingServer(tally)
        let gateRuns = Locked<Int>(0)
        let ipc = client(server)
        do {
            _ = try await ipc.invoke(action: "secret.import", args: ["key": "k"], peerGate: { _ in
                gateRuns.mutate { $0 += 1 }
                return "peer-signature"
            })
            XCTFail("expected the peer to be refused")
        } catch let error as IPCError {
            XCTAssertEqual(error, .unavailable(.peerRejected("peer-signature")))
        }
        XCTAssertEqual(gateRuns.value, 1, "no reconnect and retry, which would need a new check")
        XCTAssertTrue(tally.perConnection.allSatisfy { !$0.contains("invoke") }, "the request never left")
    }

    func testACallWithoutAGateIsUnchanged() async throws {
        let tally = Tally()
        let server = try recordingServer(tally)
        let result = try await client(server).invoke(action: "loop.pause")
        XCTAssertTrue(result.ok)
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
