#if os(macOS)
import Foundation
import LilasIPC
import LilasIPCServer
@testable import WaitBoardCore
import WaitBoardHost
import XCTest
@testable import WaitBoardAgentIPC
@testable import WaitBoardAgentLink

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private func ciRun(_ id: Int, status: String, conclusion: String? = nil) -> WaitState.Run {
    WaitState.Run(repo: "Acme/Widget", id: id, workflow: "CI", headSha: "abc1234", branch: "main", event: "push", pr: nil, status: status, conclusion: conclusion,
                  failedJobs: [], url: "https://github.com/Acme/Widget/actions/runs/\(id)", createdAt: t0, updatedAt: t0)
}

private func status(health: Health = .ok, metrics: [String: Double] = [:], failuresActions: [String] = ["ack"], trains: [String] = []) -> StatusResult {
    StatusResult(health: health, summary: "s", metrics: metrics.sorted { $0.key < $1.key }.map { Metric(name: $0.key, value: $0.value) }, items: [
        Item(id: "failures", title: "Unseen failures", state: "attention", badges: ["unseen:1"], actions: failuresActions),
        Item(id: "trains", title: "Merge trains", state: "idle", badges: trains),
    ])
}

final class AgentBoardMappingTests: XCTestCase {
    func testCountsAndMenuComeFromMetrics() {
        let s = AgentBoardMapping.snapshot(from: status(metrics: [
            "ci.runs.running": 3, "ci.runs.failed": 2, "prs.open": 4, "failures.unseen": 1, "runners.busy": 2, "runners.total": 5, "runners.queued": 6,
            "github.rest.remaining": 4321, "poll.interval.seconds": 15,
        ], trains: ["active:1", "failed:2"]))
        XCTAssertEqual(s.running, 3); XCTAssertEqual(s.failed, 2); XCTAssertEqual(s.prsOpen, 4); XCTAssertEqual(s.unseenFailures, 1)
        XCTAssertEqual(s.runnersBusy, 2); XCTAssertEqual(s.runnersTotal, 5); XCTAssertEqual(s.runnersQueued, 6)
        XCTAssertEqual(s.restRemaining, 4321); XCTAssertEqual(s.pollIntervalSeconds, 15)
        XCTAssertEqual(s.trains, ["active": 1, "failed": 2])
        XCTAssertTrue(s.canAck); XCTAssertFalse(s.degraded)
        XCTAssertEqual(s.menu, MenuStatus(running: 3, queued: 6, unseenFailure: true, offline: false))
    }

    func testMissingMetricsAreZeroAndDegradedMeansOffline() {
        let s = AgentBoardMapping.snapshot(from: status(health: .degraded, failuresActions: []))
        XCTAssertEqual(s.running, 0); XCTAssertNil(s.restRemaining)
        XCTAssertFalse(s.canAck)
        XCTAssertTrue(s.degraded); XCTAssertTrue(s.menu.offline)
    }

    func testBoardCarriesTheMenuAndNoRows() {
        let s = AgentSnapshot(running: 2, unseenFailures: 1)
        let b = AgentBoardMapping.board(from: s, updatedAt: t0)
        XCTAssertEqual(b.menu, s.menu); XCTAssertEqual(b.updatedAt, t0)
        XCTAssertTrue(b.ci.isEmpty && b.train.isEmpty && b.runners.isEmpty)
    }

    func testOnlyTheAgentOfOurProtocolMajorIsTrusted() {
        XCTAssertTrue(AgentBoardMapping.isExpectedServer(HelloResult(tool: "waitboard-agent", version: "1", protocolVersion: "1.3")))
        XCTAssertFalse(AgentBoardMapping.isExpectedServer(HelloResult(tool: "heavy", version: "1", protocolVersion: "1.0")))
        XCTAssertFalse(AgentBoardMapping.isExpectedServer(HelloResult(tool: "waitboard-agent", version: "1", protocolVersion: "2.0")))
        XCTAssertFalse(AgentBoardMapping.isExpectedServer(HelloResult(tool: "waitboard-agent", version: "1", protocolVersion: "x")))
    }

    func testErrorsBecomeWriteOutcomesWithWords() {
        XCTAssertEqual(AgentBoardMapping.outcome(for: IPCError.remote(code: IPCErrorCode.unauthorized, message: "no")), .notAuthorized)
        XCTAssertEqual(AgentBoardMapping.outcome(for: IPCError.remote(code: IPCErrorCode.rateLimited, message: "")), .rateLimited)
        XCTAssertEqual(AgentBoardMapping.outcome(for: IPCError.remote(code: IPCErrorCode.confirmationRequired, message: "")), .needsConfirmation)
        XCTAssertEqual(AgentBoardMapping.outcome(for: IPCError.remote(code: IPCErrorCode.invalidParams, message: "bad")), .refused("bad"))
        XCTAssertEqual(AgentBoardMapping.outcome(for: IPCError.unavailable(.noSocket)), .agentGone)
        XCTAssertEqual(AgentBoardMapping.outcome(for: IPCError.timedOut(afterMs: 1)), .agentGone)
        XCTAssertEqual(AgentBoardMapping.outcome(for: InvokeResult(ok: true, summary: "done")), .done("done"))
        XCTAssertEqual(AgentBoardMapping.outcome(for: InvokeResult(ok: false, summary: "no")), .refused("no"))
        for o in [AgentWriteOutcome.notAuthorized, .rateLimited, .needsConfirmation, .agentGone, .refused("x")] { XCTAssertNotNil(o.notice, "\(o)") }
        XCTAssertNil(AgentWriteOutcome.done("x").notice)
    }

    func testBackoffDoublesAndStopsAtTheCap() {
        let b = ReconnectBackoff(base: 1, cap: 15)
        XCTAssertEqual((0..<6).map { b.delay(afterFailures: $0) }, [1, 2, 4, 8, 15, 15])
        XCTAssertEqual(b.delay(afterFailures: 1000), 15)
        XCTAssertEqual(b.delay(afterFailures: -3), 1)
    }

    func testProbeReportUsesTheStatusJsonCountNames() throws {
        let r = AgentProbe.report(AgentSnapshot(running: 1, failed: 2, prsOpen: 3, unseenFailures: 4, runnersBusy: 5, runnersTotal: 6, runnersQueued: 7), socket: "/s")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as? [String: Any])
        let counts = try XCTUnwrap(json["counts"] as? [String: Int])
        XCTAssertEqual(counts, ["runsRunning": 1, "runsFailed": 2, "prsOpen": 3, "failuresUnseen": 4, "runnersBusy": 5, "runnersTotal": 6, "runnersQueued": 7])
        XCTAssertEqual(json["mode"] as? String, "agent")
        XCTAssertEqual(AgentProbe.report(nil, socket: "/s").mode, "standalone")
    }
}

final class AgentLinkHubTests: XCTestCase {
    func testConcurrentFirstReadsSeeOneLink() {
        for _ in 0..<50 {
            let hub = AgentLinkHub(socketPath: "/nonexistent/x.sock", serverVerifier: nil)
            let seen = Changes2()
            DispatchQueue.concurrentPerform(iterations: 64) { _ in seen.add(ObjectIdentifier(hub.link)) }
            XCTAssertEqual(Set(seen.ids).count, 1)
        }
    }

    func testHandlerSetAfterInitIsCalledByTheLink() {
        let hub = AgentLinkHub(socketPath: "/nonexistent/x.sock", serverVerifier: nil)
        let got = Changes()
        hub.onChange { got.add($0) }
        let exp = expectation(description: "no agent leaves nil")
        hub.link.start()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { hub.link.stop(); exp.fulfill() }
        wait(for: [exp], timeout: 3)
        XCTAssertNil(hub.link.snapshot)
    }
}

private final class Changes2: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [ObjectIdentifier] = []
    func add(_ i: ObjectIdentifier) { lock.withLock { all.append(i) } }
    var ids: [ObjectIdentifier] { lock.withLock { all } }
}

private struct Trust: IPCServerVerifier { let ok: Bool; func isTrusted(auditToken: Data?) -> Bool { ok } }

final class AgentServerTrustTests: XCTestCase {
    private func requirement(_ v: IPCServerVerifier) -> String? { (v as? SecCodeServerVerifier)?.requirement }

    func testReleaseTrustsOnlyTheSameTeam() {
        XCTAssertEqual(requirement(AgentServerTrust.verifier(isDebug: false, teamId: "TEAM123")),
                       "anchor apple generic and identifier \"waitboard-agent\" and certificate leaf[subject.OU] = \"TEAM123\"")
        XCTAssertNil(requirement(AgentServerTrust.verifier(isDebug: false, teamId: nil)), "no Team ID: trust nobody")
    }

    func testDebugWithoutATeamAcceptsTheIdentifierAlone() {
        XCTAssertEqual(requirement(AgentServerTrust.verifier(isDebug: true, teamId: nil)), "identifier \"waitboard-agent\"")
        XCTAssertNotNil(requirement(AgentServerTrust.verifier(isDebug: true, teamId: "T")))
    }

    func testNobodyIsTrustedWithoutAPeer() {
        XCTAssertFalse(AgentServerTrust.verifier(isDebug: true, teamId: nil).isTrusted(auditToken: nil))
    }
}

/// Against the real server: the same code the agent runs, on a temporary socket.
final class AgentLinkLiveTests: XCTestCase {
    private var dir = ""
    private var service: AgentIPCService?

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "wbl" + String(UUID().uuidString.prefix(6))
        try FileManager.default.createDirectory(atPath: dir + "/agent", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    override func tearDown() { service?.stop(); try? FileManager.default.removeItem(atPath: dir) }

    private var socket: String { dir + "/agent/waitboard-agent.sock" }
    private func startServer() throws {
        let state = WaitState(updatedAt: Date(), pollInterval: 15, runs: [ciRun(1, status: "in_progress"), ciRun(2, status: "completed", conclusion: "failure")], prs: [], rate: WaitState.Rate(rest: nil, graphql: nil), trains: [])
        try state.write(path: dir + "/state.json")
        try BoardSummary(updatedAt: Date(), runners: [.init(org: "O", arch: "arm64", busy: 1, total: 2, queued: 3, oldestWaitSeconds: 1)],
                         failures: [.init(key: "k", title: "t", detail: "d", seen: false)]).write(path: dir + "/board-summary.json")
        let s = try AgentIPCService(socketPath: socket, supportDir: dir, wake: {})
        try s.start()
        service = s
    }

    func testFetchOnceReadsTheAgentAndAWriteIsRefusedInWords() async throws {
        try startServer()
        let snap = try await AgentLink.fetchOnce(socketPath: socket, serverVerifier: nil)
        XCTAssertEqual(snap.running, 1); XCTAssertEqual(snap.failed, 1); XCTAssertEqual(snap.unseenFailures, 1); XCTAssertEqual(snap.runnersQueued, 3)
        let link = AgentLink(socketPath: socket, serverVerifier: nil) { _ in }
        let outcome = await link.ack()
        XCTAssertEqual(outcome, .notAuthorized)
        XCTAssertNotNil(outcome.notice)
    }

    func testAServerTheVerifierRefusesIsNeverUsed() async throws {
        try startServer()
        do { _ = try await AgentLink.fetchOnce(socketPath: socket, serverVerifier: Trust(ok: false)); XCTFail("expected a refusal") } catch {}
        let link = AgentLink(socketPath: socket, serverVerifier: Trust(ok: false)) { _ in }
        let outcome = await link.ack()
        XCTAssertNotEqual(outcome, .notAuthorized, "the request must not have reached the server")
        _ = try await AgentLink.fetchOnce(socketPath: socket, serverVerifier: Trust(ok: true))
    }

    func testNoSocketMeansNoAgent() async {
        do { _ = try await AgentLink.fetchOnce(socketPath: socket, serverVerifier: nil); XCTFail("expected an error") } catch { XCTAssertTrue((error as? IPCError)?.isUnavailable ?? false) }
        let outcome = await AgentLink(socketPath: socket, serverVerifier: nil) { _ in }.ack()
        XCTAssertEqual(outcome, .agentGone)
    }

    func testLinkConnectsThenFollowsTheAgentAwayAndBack() async throws {
        let changes = Changes()
        let link = AgentLink(socketPath: socket, backoff: ReconnectBackoff(base: 0.1, cap: 0.2), timeoutMs: 1500, serverVerifier: nil) { changes.add($0) }
        link.statusInterval = 0.2
        link.start()
        defer { link.stop() }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertNil(link.snapshot, "no agent yet")
        try startServer()
        try await waitFor { link.snapshot != nil }
        XCTAssertEqual(link.snapshot?.running, 1)
        service?.stop(); service = nil
        try await waitFor { link.snapshot == nil }
        try startServer()
        try await waitFor { link.snapshot != nil }
        XCTAssertTrue(changes.values.contains { $0 == nil } && changes.values.contains { $0 != nil })
    }

    private func waitFor(_ cond: @escaping () -> Bool) async throws {
        for _ in 0..<80 { if cond() { return }; try await Task.sleep(nanoseconds: 100_000_000) }
        XCTFail("timed out")
    }
}

private final class Changes: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [AgentSnapshot?] = []
    func add(_ s: AgentSnapshot?) { lock.withLock { all.append(s) } }
    var values: [AgentSnapshot?] { lock.withLock { all } }
}
#endif
