#if os(macOS)
import Foundation
import LilasIPC
import LilasIPCServer
@testable import WaitBoardCore
import WaitBoardHost
import XCTest
@testable import WaitBoardAgentIPC

private struct AllowWrite: Authorizer {
    func authorize(_ request: AuthRequest) -> AuthDecision { .allowed(.verifiedPeer) }
}

private let secrets = ["Acme/Widget", "secret-job", "Secret title", "SecretOrg", "feat-branch", "Deploy Prod"]
private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private func ciRun(_ id: Int, status: String, conclusion: String? = nil) -> WaitState.Run {
    WaitState.Run(repo: "Acme/Widget", id: id, workflow: "Deploy Prod", headSha: "abc1234", branch: "feat-branch", event: "push", pr: 7, status: status, conclusion: conclusion,
                  failedJobs: conclusion == "failure" ? ["secret-job"] : [], url: "https://github.com/Acme/Widget/actions/runs/\(id)", createdAt: t0, updatedAt: t0)
}

private func state(runs: [WaitState.Run], trains: [WaitState.Train] = [], updatedAt: Date = Date()) -> WaitState {
    WaitState(updatedAt: updatedAt, pollInterval: 15, runs: runs,
              prs: [WaitState.PR(repo: "Acme/Widget", number: 7, headSha: "abc1234", open: true, url: "https://github.com/Acme/Widget/pull/7", checks: .init(), failedChecks: ["secret-job"], updatedAt: t0)],
              rate: WaitState.Rate(rest: .init(limit: 5000, remaining: 4321, resetAt: nil), graphql: nil), trains: trains)
}

private let summary = BoardSummary(updatedAt: Date(), runners: [.init(org: "SecretOrg", arch: "arm64", busy: 1, total: 2, queued: 3, oldestWaitSeconds: 9)],
                                   failures: [.init(key: "Acme/Widget#9", title: "Secret title", detail: "secret-job failed", url: "https://x/y", seen: false)])

final class AgentIPCTests: XCTestCase {
    private var dir = ""
    private var service: AgentIPCService?
    private var woke = 0

    override func setUpWithError() throws {
        // a short path: the socket path must fit in sun_path
        dir = NSTemporaryDirectory() + "wbi" + String(UUID().uuidString.prefix(6))
        try FileManager.default.createDirectory(atPath: dir + "/agent", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() {
        service?.stop()
        try? FileManager.default.removeItem(atPath: dir)
    }

    private var socket: String { dir + "/agent/waitboard-agent.sock" }
    private func write(_ s: WaitState, _ b: BoardSummary? = summary) throws {
        try s.write(path: dir + "/state.json")
        if let b { try b.write(path: dir + "/board-summary.json") }
    }
    private func start(authorizer: Authorizer = ReadOnlyAuthorizer(), facts: AgentFacts = AgentFacts(githubRequestsThisHour: 12, relayPaired: false)) throws -> IPCClient {
        let s = try AgentIPCService(socketPath: socket, supportDir: dir, facts: { facts }, authorizer: authorizer, wake: { [self] in woke += 1 })
        try s.start()
        service = s
        return IPCClient(socketPath: socket, clientName: "wb-test", timeoutMs: 3000)
    }

    func testSocketIsPrivateInsideADirectoryOfMode0700() throws {
        _ = try start()
        var info = stat()
        XCTAssertEqual(lstat(socket, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(lstat(dir + "/agent", &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }

    func testSocketPathDefaultsToTheAgentDirAndOnlyADebugBuildHonoursTheEnv() {
        let env = ["WB_IPC_SOCKET": "/t/x.sock"]
        XCTAssertEqual(AgentIPCPaths.socketPath(agentDir: "/a/agent", env: [:], isDebug: true), "/a/agent/waitboard-agent.sock")
        XCTAssertEqual(AgentIPCPaths.socketPath(agentDir: "/a/agent", env: env, isDebug: true), "/t/x.sock")
        XCTAssertEqual(AgentIPCPaths.socketPath(agentDir: "/a/agent", env: ["WB_IPC_SOCKET": ""], isDebug: true), "/a/agent/waitboard-agent.sock")
        XCTAssertEqual(AgentIPCPaths.socketPath(agentDir: "/a/agent", env: env, isDebug: false), "/a/agent/waitboard-agent.sock")
    }

    func testCapabilitiesDeclareOnlyWhatIsMounted() async throws {
        let client = try start()
        let caps = try await client.capabilities()
        XCTAssertEqual(caps.methods, IPCProtocol.Method.all)
        XCTAssertEqual(caps.metrics, AgentIPCSnapshot.metricNames)
        XCTAssertEqual(caps.items, ["ci-runs", "pull-requests", "runners", "failures", "trains"])
        XCTAssertEqual(caps.eventTypes, ["build-failed", "build-passed", "train-removed"])
        XCTAssertEqual(caps.actions.map(\.id), ["ack", "watch", "notify-session"])
        XCTAssertTrue(caps.actions.allSatisfy { $0.risk == .normal })
    }

    func testStatusCarriesCountsAndNoPrivateText() async throws {
        try write(state(runs: [ciRun(1, status: "in_progress"), ciRun(2, status: "completed", conclusion: "failure")]))
        let client = try start()
        let status = try await client.status()
        let text = String(decoding: try JSONEncoder().encode(status), as: UTF8.self)
        for secret in secrets { XCTAssertFalse(text.contains(secret), "leaked \(secret)") }
        func metric(_ name: String) -> Double? { status.metrics.first { $0.name == name }?.value }
        XCTAssertEqual(metric("ci.runs.running"), 1)
        XCTAssertEqual(metric("ci.runs.failed"), 1)
        XCTAssertEqual(metric("failures.unseen"), 1)
        XCTAssertEqual(metric("runners.queued"), 3)
        XCTAssertEqual(metric("github.rest.remaining"), 4321)
        XCTAssertEqual(metric("github.requests.hour"), 12)
        XCTAssertEqual(status.items.map(\.id), AgentIPCSnapshot.itemKinds)
        XCTAssertEqual(status.items.first { $0.id == "ci-runs" }?.state, "failed")
        XCTAssertEqual(status.items.first { $0.id == "failures" }?.actions, ["ack"])
        XCTAssertEqual(status.health, .ok)
        XCTAssertTrue(status.summary.count < 120)
    }

    func testStatusWithoutAStateFileIsDegradedAndStaleStateToo() async throws {
        let client = try start()
        let none = try await client.status()
        XCTAssertEqual(none.health, .degraded)
        XCTAssertTrue(none.items.isEmpty)
        try write(state(runs: [], updatedAt: t0))
        let stale = try await client.status()
        XCTAssertEqual(stale.health, .degraded)
        XCTAssertTrue(stale.summary.hasSuffix("(stale)"))
    }

    func testEventsAreOneLinersWithoutRepoNamesAndTheFirstLookReplaysNothing() async throws {
        try write(state(runs: [ciRun(1, status: "in_progress"), ciRun(2, status: "in_progress")], trains: [WaitState.Train(repo: "Acme/Widget", phase: "ci")]))
        let client = try start()
        let sub = try await client.subscribe()
        try write(state(runs: [ciRun(1, status: "completed", conclusion: "failure"), ciRun(2, status: "completed", conclusion: "success")]))
        XCTAssertGreaterThan(service?.tick() ?? 0, 0)
        var seen: [Event] = []
        for await event in sub.events {
            seen.append(event)
            if seen.count == 3 { break }
        }
        XCTAssertEqual(Set(seen.map(\.type)), ["build-failed", "build-passed", "train-removed"])
        for e in seen {
            XCTAssertTrue(e.hasValidBody)
            for secret in secrets { XCTAssertFalse((e.title + e.body + e.id).contains(secret)) }
        }
        XCTAssertEqual(AgentIPCSnapshot.events(previous: nil, current: state(runs: [ciRun(1, status: "completed", conclusion: "failure")]), now: t0), [])
    }

    func testWriteActionsAreDeniedWithTheDefaultPolicy() async throws {
        let client = try start()
        do { _ = try await client.invoke(action: "ack", args: ["all": true]); XCTFail("must be denied") }
        catch IPCError.remote(let code, _) { XCTAssertEqual(code, IPCErrorCode.unauthorized) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/ack-requests"))
    }

    func testActionsWriteTheSameRequestFilesTheCommandLineDoes() async throws {
        try write(state(runs: [ciRun(2, status: "completed", conclusion: "failure")]))
        let client = try start(authorizer: AllowWrite())
        let ack = try await client.invoke(action: "ack", args: ["all": true])
        XCTAssertTrue(ack.ok)
        XCTAssertEqual(AckCLI.pendingKeys(directory: dir + "/ack-requests"), ["Acme/Widget#9"])
        let watch = try await client.invoke(action: "watch", args: ["op": "add", "repo": "acme/widget"])
        XCTAssertTrue(watch.ok)
        XCTAssertEqual(WatchCLI.pending(directory: dir + "/watch-requests"), [WatchRequest(op: .add, repo: "acme/widget")])
        let note = try await client.invoke(action: "notify-session", args: ["session": "s1", "message": "done"])
        XCTAssertTrue(note.ok)
        XCTAssertEqual(NotifySessionCLI.pending(directory: dir + "/notice-requests"), [SessionNotice(session: "s1", title: "Claude Code", message: "done")])
        XCTAssertEqual(woke, 3)
    }

    func testActionsRejectBadArguments() async throws {
        let client = try start(authorizer: AllowWrite())
        let bad: [(String, [String: IPCScalar])] = [("ack", ["all": IPCScalar.bool(false)]), ("watch", ["op": "add", "repo": "../etc"]), ("watch", ["op": "drop", "repo": "a/b"]),
                               ("notify-session", ["session": "s", "message": .string(String(repeating: "x", count: 501))]), ("notify-session", ["session": "s"])]
        for (action, args) in bad {
            do { _ = try await client.invoke(action: action, args: args); XCTFail("\(action) accepted bad args") }
            catch IPCError.remote(let code, _) { XCTAssertEqual(code, IPCErrorCode.invalidParams) }
        }
        XCTAssertEqual(woke, 0)
    }

    func testConfigIsReadOnly() async throws {
        try write(state(runs: []))
        let client = try start(authorizer: AllowWrite(), facts: AgentFacts(relayPaired: true))
        let values = try await client.configGet().values
        XCTAssertEqual(values["relay.paired"], .bool(true))
        XCTAssertEqual(values["poll.intervalSeconds"], .number(15))
        do { _ = try await client.configSet(values: ["relay.paired": false]); XCTFail("config.set must refuse") }
        catch IPCError.remote(let code, _) { XCTAssertEqual(code, IPCErrorCode.invalidParams) }
    }
}
#endif
