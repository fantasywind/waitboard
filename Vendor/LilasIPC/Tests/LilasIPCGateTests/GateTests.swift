import Darwin
import Foundation
import LilasIPCServer
import XCTest
@testable import lilas_ipc_gate

private struct StubVerifier: PeerVerifier {
    let verdict: PeerVerification
    func verify(_ evidence: PeerEvidence?) -> PeerVerification { verdict }
}

private let testKey = Data(0..<32)

/// Collects what the gate writes to the announce channel.
private final class Announced: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var succeeds = true
    var all: [String] { lock.withLock { lines } }
    func take(_ data: Data) -> Bool {
        lock.withLock { lines.append(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)) }
        return succeeds
    }
}
private let someEvidence = PeerEvidence(auditToken: Data(repeating: 1, count: 32), pid: 42)

/// A socketpair: (ours, theirs).
private func pair() -> (Int32, Int32) {
    var fds: [Int32] = [0, 0]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    return (fds[0], fds[1])
}

private func readLine(_ fd: Int32, timeoutMs: Int32 = 3000) -> String? {
    var line = Data()
    var byte = [UInt8](repeating: 0, count: 1)
    while true {
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, timeoutMs) > 0, Darwin.read(fd, &byte, 1) == 1 else { return line.isEmpty ? nil : String(decoding: line, as: UTF8.self) }
        if byte[0] == 0x0A { return String(decoding: line, as: UTF8.self) }
        line.append(byte[0])
    }
}

private func write(_ fd: Int32, _ text: String) { _ = GateRelay.writeAll(fd, Data(text.utf8)) }

private func json(_ line: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]) ?? [:]
}

final class GateProofTests: XCTestCase {
    /// Same vector as the daemon side's spec.
    func testProofMatchesTheDaemonSideVector() {
        XCTAssertEqual(
            GateProof.proof(key: testKey, token: "t1", identifier: "com.lilas.desktop", teamId: "ABCDE12345", pid: 42),
            "fe0d097f3e49761d2a82c1848fe93f5c70ebb8dcd8f032d6d000cc7945cb8d72"
        )
    }

    func testRecordCarriesIdentityAndProofOnOneLine() {
        let line = GateProof.record(key: testKey, peer: VerifiedPeer(identifier: "com.lilas.desktop", teamId: "ABCDE12345"), pid: 42, token: "t1")
        let text = String(decoding: line, as: UTF8.self)
        XCTAssertEqual(text.filter { $0 == "\n" }.count, 1)
        let body = json(text)
        XCTAssertEqual(body["type"] as? String, "attach")
        XCTAssertEqual(body["identifier"] as? String, "com.lilas.desktop")
        XCTAssertEqual(body["proof"] as? String, "fe0d097f3e49761d2a82c1848fe93f5c70ebb8dcd8f032d6d000cc7945cb8d72")
    }

    func testBindLineNamesOnlyTheToken() {
        let body = json(String(decoding: GateProof.bindLine(token: "t1"), as: UTF8.self))
        XCTAssertEqual(body["method"] as? String, "gate.bind")
        XCTAssertEqual((body["params"] as? [String: Any])?["token"] as? String, "t1")
        XCTAssertNil((body["params"] as? [String: Any])?["identifier"])
    }

    func testOnlyAnOkResultIsAccepted() {
        XCTAssertTrue(GateProof.isAccepted(Data(#"{"jsonrpc":"2.0","id":0,"result":{"ok":true}}"#.utf8)))
        XCTAssertFalse(GateProof.isAccepted(Data(#"{"jsonrpc":"2.0","id":0,"error":{"code":-32001,"message":"x"}}"#.utf8)))
        XCTAssertFalse(GateProof.isAccepted(Data(#"{"result":{"ok":false}}"#.utf8)))
        XCTAssertFalse(GateProof.isAccepted(Data("nonsense".utf8)))
    }
}

final class GateConfigTests: XCTestCase {
    func testParsesAllFlags() throws {
        let config = try GateConfig.parse(["--listen", "/a/ipc.sock", "--upstream", "/a/daemon.sock", "--identifiers", "com.a, com.b", "--team-id", "T1", "--allow-adhoc"])
        XCTAssertEqual(config.listenPath, "/a/ipc.sock")
        XCTAssertEqual(config.policy.identifiers, ["com.a", "com.b"])
        XCTAssertEqual(config.policy.teamId, "T1")
        XCTAssertTrue(config.policy.allowAdHoc)
    }

    func testRefusesMissingAndUnknownArguments() {
        XCTAssertThrowsError(try GateConfig.parse(["--listen", "/a"]))
        XCTAssertThrowsError(try GateConfig.parse(["--listen", "/a", "--upstream", "/b", "--bogus"]))
        XCTAssertThrowsError(try GateConfig.parse(["--listen"]))
    }

    func testNoIdentifiersMeansNobodyIsVerified() throws {
        let config = try GateConfig.parse(["--listen", "/a", "--upstream", "/b"])
        XCTAssertEqual(config.policy.requirements, [])
    }

    func testKeyLineParsing() {
        let hex = testKey.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(GateMain.parseKey(Data(#"{"key":"\#(hex)"}"#.utf8)), testKey)
        XCTAssertNil(GateMain.parseKey(Data(#"{"key":"abcd"}"#.utf8)))
        XCTAssertNil(GateMain.parseKey(Data(#"{"key":"zz"}"#.utf8)))
        XCTAssertNil(GateMain.parseKey(Data("x".utf8)))
    }
}

final class GateRelayTests: XCTestCase {
    private let announced = Announced()

    private func makeRelay(
        _ verdict: PeerVerification,
        upstream: Int32?,
        attachTimeoutMs: Int32 = 2000
    ) -> GateRelay {
        let sink = announced
        return GateRelay(
            verifier: StubVerifier(verdict: verdict), key: testKey, attachTimeoutMs: attachTimeoutMs,
            announce: { sink.take($0) },
            connectUpstream: { upstream }
        )
    }

    /// Runs `serve` on a thread so the test can play both ends.
    private func run(_ relay: GateRelay, client: Int32, evidence: PeerEvidence? = someEvidence) -> XCTestExpectation {
        let finished = expectation(description: "relay ended")
        Thread.detachNewThread {
            relay.serve(client: client, evidence: evidence)
            finished.fulfill()
        }
        return finished
    }

    func testVerifiedCallerIsAttachedBeforeItsFirstByteAndThenRelayed() {
        let (clientOurs, clientGate) = pair()
        let (upstreamDaemon, upstreamGate) = pair()
        let finished = run(makeRelay(.verified(VerifiedPeer(identifier: "com.lilas.desktop", teamId: "T")), upstream: upstreamGate), client: clientGate)
        write(clientOurs, "{\"method\":\"invoke\"}\n")
        let bind = readLine(upstreamDaemon)
        XCTAssertEqual(json(bind ?? "")["method"] as? String, "gate.bind")
        let token = (json(bind ?? "")["params"] as? [String: Any])?["token"] as? String
        // The identity went on the announce channel, never over the daemon socket.
        XCTAssertFalse((bind ?? "").contains("com.lilas.desktop"))
        let record = json(announced.all.first ?? "")
        XCTAssertEqual(record["token"] as? String, token)
        XCTAssertEqual(record["identifier"] as? String, "com.lilas.desktop")
        XCTAssertEqual(record["pid"] as? Int, 42)
        write(upstreamDaemon, "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"ok\":true}}\n")
        // Only after the daemon accepted does the caller's request get through.
        XCTAssertEqual(readLine(upstreamDaemon), "{\"method\":\"invoke\"}")
        write(upstreamDaemon, "{\"id\":1,\"result\":{}}\n")
        XCTAssertEqual(readLine(clientOurs), "{\"id\":1,\"result\":{}}")
        Darwin.close(clientOurs)
        Darwin.close(upstreamDaemon)
        wait(for: [finished], timeout: 5)
    }

    func testReadPassesThroughWithoutAnyAttachForAnUnverifiedCaller() {
        let (clientOurs, clientGate) = pair()
        let (upstreamDaemon, upstreamGate) = pair()
        let finished = run(makeRelay(.rejected("static-invalid -67010"), upstream: upstreamGate), client: clientGate)
        write(clientOurs, "{\"method\":\"status\"}\n")
        // The first thing the daemon sees is the caller's own request: no identity.
        XCTAssertEqual(readLine(upstreamDaemon), "{\"method\":\"status\"}")
        XCTAssertEqual(announced.all, [])
        write(upstreamDaemon, "{\"id\":1,\"result\":{\"health\":\"ok\"}}\n")
        XCTAssertEqual(readLine(clientOurs), "{\"id\":1,\"result\":{\"health\":\"ok\"}}")
        Darwin.close(clientOurs)
        Darwin.close(upstreamDaemon)
        wait(for: [finished], timeout: 5)
    }

    func testUnsignedPeerInvokeIsNeverVouchedForAtTheGate() {
        let (clientOurs, clientGate) = pair()
        let (upstreamDaemon, upstreamGate) = pair()
        let finished = run(makeRelay(.rejected("guest-lookup-failed"), upstream: upstreamGate), client: clientGate)
        // The caller tries to pass itself off, in its own bytes.
        write(clientOurs, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"gate.bind\",\"params\":{\"identifier\":\"com.lilas.desktop\",\"proof\":\"00\"}}\n")
        let seen = readLine(upstreamDaemon)
        // It reaches the daemon as plain client bytes (which will reject the
        // proof); the gate itself sent nothing before them.
        XCTAssertEqual(json(seen ?? "")["id"] as? Int, 9)
        Darwin.close(clientOurs)
        Darwin.close(upstreamDaemon)
        wait(for: [finished], timeout: 5)
    }

    func testCallerIsDroppedWhenTheDaemonRefusesTheAttach() {
        let (clientOurs, clientGate) = pair()
        let (upstreamDaemon, upstreamGate) = pair()
        let finished = run(makeRelay(.verified(VerifiedPeer(identifier: "com.lilas.desktop")), upstream: upstreamGate), client: clientGate)
        write(clientOurs, "{\"method\":\"invoke\"}\n")
        _ = readLine(upstreamDaemon)
        write(upstreamDaemon, "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32001,\"message\":\"Unknown token\"}}\n")
        wait(for: [finished], timeout: 5)
        // The caller sees end-of-stream, never an answer; the daemon never saw its request.
        XCTAssertNil(readLine(clientOurs, timeoutMs: 1000))
        XCTAssertNil(readLine(upstreamDaemon, timeoutMs: 500))
        Darwin.close(clientOurs)
        Darwin.close(upstreamDaemon)
    }

    func testCallerIsDroppedWhenTheAnnounceChannelIsGone() {
        announced.succeeds = false
        let (clientOurs, clientGate) = pair()
        let (upstreamDaemon, upstreamGate) = pair()
        let finished = run(makeRelay(.verified(VerifiedPeer(identifier: "com.lilas.desktop")), upstream: upstreamGate), client: clientGate)
        wait(for: [finished], timeout: 5)
        XCTAssertNil(readLine(clientOurs, timeoutMs: 500))
        XCTAssertNil(readLine(upstreamDaemon, timeoutMs: 300))
        Darwin.close(clientOurs)
        Darwin.close(upstreamDaemon)
    }

    func testCallerIsDroppedWhenTheDaemonDoesNotAnswerTheAttach() {
        let (clientOurs, clientGate) = pair()
        let (upstreamDaemon, upstreamGate) = pair()
        let finished = run(makeRelay(.verified(VerifiedPeer(identifier: "com.lilas.desktop")), upstream: upstreamGate, attachTimeoutMs: 200), client: clientGate)
        wait(for: [finished], timeout: 5)
        XCTAssertNil(readLine(clientOurs, timeoutMs: 500))
        Darwin.close(clientOurs)
        Darwin.close(upstreamDaemon)
    }

    func testDaemonUnavailableAnswersAnErrorAndCloses() {
        let (clientOurs, clientGate) = pair()
        let finished = run(makeRelay(.verified(VerifiedPeer(identifier: "x")), upstream: nil), client: clientGate)
        let answer = readLine(clientOurs)
        XCTAssertEqual((json(answer ?? "")["error"] as? [String: Any])?["code"] as? Int, -32002)
        wait(for: [finished], timeout: 5)
        Darwin.close(clientOurs)
    }

    func testCallerTheKernelNoLongerNamesIsDropped() {
        let (clientOurs, clientGate) = pair()
        let (upstreamDaemon, upstreamGate) = pair()
        let finished = run(makeRelay(.verified(VerifiedPeer(identifier: "x")), upstream: upstreamGate), client: clientGate, evidence: nil)
        wait(for: [finished], timeout: 5)
        XCTAssertNil(readLine(clientOurs, timeoutMs: 500))
        Darwin.close(clientOurs)
        Darwin.close(upstreamGate)
        Darwin.close(upstreamDaemon)
    }

    func testHalfClosedCallerStillGetsItsAnswer() {
        let (clientOurs, clientGate) = pair()
        let (upstreamDaemon, upstreamGate) = pair()
        let finished = run(makeRelay(.rejected("none"), upstream: upstreamGate), client: clientGate)
        write(clientOurs, "{\"method\":\"hello\"}\n")
        Darwin.shutdown(clientOurs, SHUT_WR)
        XCTAssertEqual(readLine(upstreamDaemon), "{\"method\":\"hello\"}")
        write(upstreamDaemon, "{\"id\":1}\n")
        XCTAssertEqual(readLine(clientOurs), "{\"id\":1}")
        Darwin.close(upstreamDaemon)
        wait(for: [finished], timeout: 5)
        Darwin.close(clientOurs)
    }
}

final class GateListenerTests: XCTestCase {
    private func privateDirectory() throws -> String {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let path = (base as NSString).appendingPathComponent("gt-\(getpid())-\(UInt32.random(in: 0..<UInt32.max))")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return path
    }

    func testListensOnA0600SocketAndReplacesAStaleOne() throws {
        let path = (try privateDirectory() as NSString).appendingPathComponent("g.sock")
        let first = try GateListener.listen(path: path)
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertThrowsError(try GateListener.listen(path: path)) { XCTAssertEqual($0 as? GateListenError, .addressInUse) }
        Darwin.close(first)
        let second = try GateListener.listen(path: path)
        Darwin.close(second)
    }

    func testRefusesADirectoryOthersCanEnter() throws {
        let directory = try privateDirectory()
        chmod(directory, 0o755)
        XCTAssertThrowsError(try GateListener.listen(path: (directory as NSString).appendingPathComponent("g.sock"))) {
            XCTAssertEqual($0 as? GateListenError, .insecureDirectory)
        }
    }

    func testEndToEndThroughTheListenerWithARealKernelToken() throws {
        let directory = try privateDirectory()
        let frontPath = (directory as NSString).appendingPathComponent("g.sock")
        let (daemonEnd, gateEnd) = pair()
        let relay = GateRelay(
            verifier: StubVerifier(verdict: .rejected("test")), key: testKey,
            announce: { _ in true },
            connectUpstream: { gateEnd }
        )
        let front = try GateFront(path: frontPath)
        Thread.detachNewThread { front.acceptLoop(relay: relay) }
        let client = try XCTUnwrap(connectUnix(path: frontPath))
        write(client, "ping\n")
        XCTAssertEqual(readLine(daemonEnd), "ping")
        Darwin.close(client)
        Darwin.close(daemonEnd)
    }

    func testASwappedInSocketIsReplacedAndServesAgain() throws {
        let directory = try privateDirectory()
        let frontPath = (directory as NSString).appendingPathComponent("g.sock")
        let (daemonEnd, gateEnd) = pair()
        let relay = GateRelay(
            verifier: StubVerifier(verdict: .rejected("test")), key: testKey,
            announce: { _ in true },
            connectUpstream: { gateEnd }
        )
        let front = try GateFront(path: frontPath)
        XCTAssertTrue(front.isIntact())
        XCTAssertFalse(front.rebindIfReplaced())
        // Another program of this user unlinks the socket and listens in its place.
        let impostor = try GateListener.listen(path: frontPath, replaceLive: true)
        XCTAssertFalse(front.isIntact())
        XCTAssertTrue(front.rebindIfReplaced())
        XCTAssertTrue(front.isIntact())
        XCTAssertEqual(front.rebinds, 1)
        Thread.detachNewThread { front.acceptLoop(relay: relay, watchInterval: 0.2) }
        let client = try XCTUnwrap(connectUnix(path: frontPath))
        write(client, "ping\n")
        XCTAssertEqual(readLine(daemonEnd), "ping")
        Darwin.close(client)
        Darwin.close(impostor)
        Darwin.close(daemonEnd)
    }

    func testTheAcceptLoopNoticesAReplacementByItself() throws {
        let directory = try privateDirectory()
        let frontPath = (directory as NSString).appendingPathComponent("g.sock")
        let (daemonEnd, gateEnd) = pair()
        let relay = GateRelay(
            verifier: StubVerifier(verdict: .rejected("test")), key: testKey,
            announce: { _ in true },
            connectUpstream: { gateEnd }
        )
        let front = try GateFront(path: frontPath)
        Thread.detachNewThread { front.acceptLoop(relay: relay, watchInterval: 0.1) }
        let impostor = try GateListener.listen(path: frontPath, replaceLive: true)
        let deadline = Date().addingTimeInterval(3)
        while front.rebinds == 0, Date() < deadline { usleep(50_000) }
        XCTAssertEqual(front.rebinds, 1)
        let client = try XCTUnwrap(connectUnix(path: frontPath))
        write(client, "ping\n")
        XCTAssertEqual(readLine(daemonEnd), "ping")
        Darwin.close(client)
        Darwin.close(impostor)
        Darwin.close(daemonEnd)
    }
}
