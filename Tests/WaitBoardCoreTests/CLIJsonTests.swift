import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import WaitBoardCore
@testable import WaitBoardHost

/// Runs `body` with stdout redirected to a file and returns what it printed.
private func captureStdout(_ body: () -> Int32) -> (code: Int32, out: String) {
    let path = NSTemporaryDirectory() + "wb-stdout-" + UUID().uuidString
    fflush(stdout)
    let saved = dup(1)
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    dup2(fd, 1); close(fd)
    let code = body()
    fflush(stdout)
    dup2(saved, 1); close(saved)
    defer { try? FileManager.default.removeItem(atPath: path) }
    return (code, (try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
}

private func makeEngine(history: History? = nil) -> Engine {
    let h = history ?? History(path: tempDir() + "/h.sqlite")
    return Engine(client: GitHubClient(transport: URLRouteTransport(), tokenSource: { "t" }, usage: UsageMeter(history: h, now: t0)), history: h,
                  loader: SessionLoader(jobsDir: tempDir()), prefs: Prefs())
}

private func tempDir() -> String {
    let d = NSTemporaryDirectory() + "wb-cli-json-" + UUID().uuidString
    try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
    return d
}

private let failure = BoardSummary.Failure(key: "Acme/Widget#7:abc1234", title: "Fix the widget", detail: "Failed · gate/e2e", url: "https://github.com/Acme/Widget/pull/7")

private func sampleState(failures: [BoardSummary.Failure] = [failure], trains: [WaitState.Train] = []) -> WaitState {
    WaitState(updatedAt: t0, pollInterval: 15, pid: ProcessInfo.processInfo.processIdentifier,
              runs: [waitRun(1), waitRun(2, status: "completed", conclusion: "failure", failed: ["e2e"])], trains: trains)
}

private func sampleSummary(failures: [BoardSummary.Failure] = [failure], trains: [BoardSummary.TrainEstimate] = []) -> BoardSummary {
    BoardSummary(updatedAt: t0, runners: [BoardSummary.Runner(org: "Acme", arch: "x64", busy: 2, total: 2, queued: 3, oldestWaitSeconds: 600),
                 BoardSummary.Runner(org: "Initech", arch: "", busy: 0, total: 0, queued: 0, oldestWaitSeconds: 0, accessDenied: true)],
                 failures: failures, trains: trains)
}

/// Paths of one temporary data directory.
private struct Files {
    let dir = tempDir()
    var state: String { dir + "/state.json" }
    var summary: String { dir + "/board-summary.json" }
    func cleanup() { try? FileManager.default.removeItem(atPath: dir) }
}

final class CLIJsonTests: LocalizedTestCase {
    func testStatusJsonSchema() throws {
        let f = Files(); defer { f.cleanup() }
        try sampleState().write(path: f.state)
        try sampleSummary().write(path: f.summary)
        let (code, out) = captureStdout { StatusCLI.main(["--json"], statePath: f.state, summaryPath: f.summary, now: t0.addingTimeInterval(30)) }
        XCTAssertEqual(code, 0)
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        XCTAssertEqual(Set(o.keys), ["schemaVersion", "updatedAt", "appRunning", "fresh", "pollIntervalSeconds", "mode", "degraded", "counts", "rate", "runs", "prs", "failures", "trains", "runners"])
        XCTAssertEqual(o["schemaVersion"] as? Int, 1)
        XCTAssertEqual(o["mode"] as? String, "standalone")
        XCTAssertEqual(o["appRunning"] as? Bool, true)
        XCTAssertEqual(o["fresh"] as? Bool, true)
        let counts = try XCTUnwrap(o["counts"] as? [String: Int])
        XCTAssertEqual(counts, ["runsRunning": 1, "runsFailed": 1, "prsOpen": 0, "failuresUnseen": 1, "runnersBusy": 2, "runnersTotal": 2, "runnersQueued": 3])
        XCTAssertEqual((o["failures"] as? [[String: Any]])?.first?["key"] as? String, failure.key)
        // the shape decodes back into the same report
        XCTAssertEqual(try WaitJSON.decoder.decode(StatusCLI.Report.self, from: Data(out.utf8)), StatusCLI.report(sampleState(), summary: sampleSummary(), now: t0.addingTimeInterval(30)))
        // without the summary file the lists are empty but the shape is the same
        let (code2, out2) = captureStdout { StatusCLI.main(["--json"], statePath: f.state, summaryPath: f.dir + "/none.json", now: t0) }
        XCTAssertEqual(code2, 0)
        let o2 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out2.utf8)) as? [String: Any])
        XCTAssertEqual(Set(o2.keys), Set(o.keys))
        XCTAssertEqual((o2["runners"] as? [Any])?.count, 0)
    }

    func testRunnersJsonAndMissingState() throws {
        let f = Files(); defer { f.cleanup() }
        try sampleState().write(path: f.state)
        try sampleSummary().write(path: f.summary)
        let (code, out) = captureStdout { StatusCLI.main(["--json"], runners: true, statePath: f.state, summaryPath: f.summary, now: t0) }
        XCTAssertEqual(code, 0)
        let r = try WaitJSON.decoder.decode(StatusCLI.RunnersReport.self, from: Data(out.utf8))
        XCTAssertEqual(r.runners.map(\.org), ["Acme", "Initech"])
        XCTAssertEqual(r.runners[0].queued, 3)
        XCTAssertTrue(r.runners[1].accessDenied)
        XCTAssertEqual(StatusCLI.main([], statePath: f.dir + "/none.json", summaryPath: f.summary, now: t0), 1)
        XCTAssertEqual(StatusCLI.main(["--bogus"], statePath: f.state, summaryPath: f.summary, now: t0), WaitExit.usage)
    }

    func testAckMarksFailureSeen() throws {
        let f = Files(); defer { f.cleanup() }
        let acks = f.dir + "/acks"
        try sampleSummary().write(path: f.summary)
        var wakeups = 0
        // an unknown key changes nothing
        XCTAssertEqual(AckCLI.main(["nope"], summaryPath: f.summary, directory: acks, now: t0, notify: { wakeups += 1 }), 1)
        XCTAssertEqual(AckCLI.pendingKeys(directory: acks, now: t0), [])
        XCTAssertEqual(AckCLI.main([], summaryPath: f.summary, directory: acks), WaitExit.usage)
        XCTAssertEqual(AckCLI.main(["--all"], summaryPath: f.summary, directory: acks, now: t0, notify: { wakeups += 1 }), 0)
        XCTAssertEqual(wakeups, 1)
        // what the app does with the request files
        var seenByApp = Set<String>()
        seenByApp.formUnion(AckCLI.pendingKeys(directory: acks, now: t0))
        XCTAssertEqual(seenByApp, [failure.key])
        XCTAssertEqual(AckCLI.pendingKeys(directory: acks, now: t0), [], "a request is consumed once")
        // already seen: nothing to do and no request
        var seen = failure; seen.seen = true
        try sampleSummary(failures: [seen]).write(path: f.summary)
        XCTAssertEqual(AckCLI.main(["--all"], summaryPath: f.summary, directory: acks, now: t0, notify: { wakeups += 1 }), 0)
        XCTAssertEqual(wakeups, 1)
        // an expired request is dropped
        try CLIRequestQueue<AckRequest>(directory: acks).enqueue(AckRequest(keys: ["x"]), now: t0, ttl: 10)
        XCTAssertEqual(AckCLI.pendingKeys(directory: acks, now: t0.addingTimeInterval(11)), [])
    }

    func testEngineSummaryListsFailuresAndSeenOnes() throws {
        let engine = makeEngine()
        let snap = snapshot(pr: 1, checks: [check("t", .fail, start: -100, end: -50)])
        engine.load = SessionLoadResult(sessions: [makeSession(prs: [1])], total: 1, failures: 0)
        engine.snapshots = [snap.target: snap]
        let first = engine.boardSummary(now: t0)
        XCTAssertEqual(first.failures.count, 1)
        XCTAssertEqual(first.failures.first?.seen, false)
        let keys: [String] = first.failures.map { $0.key }
        engine.seenFailures.formUnion(keys)
        XCTAssertEqual(engine.boardSummary(now: t0).failures.first?.seen, true)
        // the summary file round trips
        let f = Files(); defer { f.cleanup() }
        try first.write(path: f.summary)
        XCTAssertEqual(BoardSummary.read(path: f.summary), first)
    }

    func testWatchAndNotifySessionWriteRequests() throws {
        let f = Files(); defer { f.cleanup() }
        XCTAssertEqual(WatchCLI.main(["add", "Acme/Widget"], directory: f.dir + "/w", now: t0, notify: {}), 0)
        XCTAssertEqual(WatchCLI.main(["remove", "acme/gadget"], directory: f.dir + "/w", now: t0.addingTimeInterval(1), notify: {}), 0)
        XCTAssertEqual(WatchCLI.main(["add", "not-a-repo"], directory: f.dir + "/w", notify: {}), WaitExit.usage)
        XCTAssertEqual(WatchCLI.main(["add"], directory: f.dir + "/w", notify: {}), WaitExit.usage)
        XCTAssertEqual(WatchCLI.pending(directory: f.dir + "/w", now: t0.addingTimeInterval(2)),
                       [WatchRequest(op: .add, repo: "Acme/Widget"), WatchRequest(op: .remove, repo: "acme/gadget")])
        XCTAssertEqual(WatchCLI.pending(directory: f.dir + "/w", now: t0.addingTimeInterval(2)), [])

        XCTAssertEqual(NotifySessionCLI.main(["s-1", "needs", "your", "review", "--title", "Widget"], directory: f.dir + "/n", now: t0, notify: {}), 0)
        XCTAssertEqual(NotifySessionCLI.main(["s-1"], directory: f.dir + "/n", notify: {}), WaitExit.usage)
        XCTAssertEqual(NotifySessionCLI.pending(directory: f.dir + "/n", now: t0), [SessionNotice(session: "s-1", title: "Widget", message: "needs your review")])
    }

    func testRequestFilesArePrivateOversizedOnesDroppedAndRepoRevalidated() throws {
        let f = Files(); defer { f.cleanup() }
        let dir = f.dir + "/w"
        XCTAssertEqual(WatchCLI.main(["add", "Acme/Widget"], directory: dir, now: t0, notify: {}), 0)
        func mode(_ p: String) -> Int { ((try? FileManager.default.attributesOfItem(atPath: p))?[.posixPermissions] as? Int) ?? -1 }
        XCTAssertEqual(mode(dir), 0o700)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(mode(dir + "/" + files[0]), 0o600)
        XCTAssertTrue(files.allSatisfy { !$0.hasSuffix(".tmp") })
        // oversized: dropped, not read
        let big = Data(repeating: 0x20, count: CLIRequestQueue<WatchRequest>.maxFileBytes + 1)
        try big.write(to: URL(fileURLWithPath: dir + "/big.json"))
        // a hand-written request with a hostile repo string: the app side drops it
        let item = CLIRequestQueue<WatchRequest>.Item(id: "x", createdAt: t0, expiresAt: t0.addingTimeInterval(60), payload: WatchRequest(op: .add, repo: "a/b c?x=1"))
        try WaitJSON.encoder.encode(item).write(to: URL(fileURLWithPath: dir + "/evil.json"))
        XCTAssertEqual(WatchCLI.pending(directory: dir, now: t0), [WatchRequest(op: .add, repo: "Acme/Widget")])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/big.json"))
        XCTAssertNil(WatchCLI.validRepo("../x"))
        XCTAssertNil(WatchCLI.validRepo("a/b/c"))
        XCTAssertEqual(WatchCLI.main(["add", "a/b?c"], directory: dir, notify: {}), WaitExit.usage)
    }

    func testTrainJsonHasEstimate() throws {
        let f = Files(); defer { f.cleanup() }
        try sampleState(trains: [WaitState.Train(repo: "Acme/Widget", phase: "ci", ciDone: 3, ciTotal: 9), WaitState.Train(repo: "Acme/Gadget", phase: "idle")]).write(path: f.state)
        try sampleSummary(trains: [BoardSummary.TrainEstimate(repo: "acme/widget", estimateSeconds: 1500, estimatedDoneAt: t0.addingTimeInterval(900))]).write(path: f.summary)
        let (code, out) = captureStdout { TrainCLI.main(["--json"], statePath: f.state, summaryPath: f.summary, now: t0) }
        XCTAssertEqual(code, 0)
        let arr = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [[String: Any]])
        let widget = try XCTUnwrap(arr.first { $0["repo"] as? String == "Acme/Widget" })
        XCTAssertEqual(widget["estimateSeconds"] as? Double, 1500)
        XCTAssertNotNil(widget["estimatedDoneAt"] as? String)
        XCTAssertEqual(widget["phase"] as? String, "ci", "the fields train --json had are still there")
        let gadget = try XCTUnwrap(arr.first { $0["repo"] as? String == "Acme/Gadget" })
        XCTAssertTrue(gadget["estimateSeconds"] is NSNull, "no log, no guess")
        XCTAssertTrue(gadget.keys.contains("estimatedDoneAt"))
        let text = TrainCLI.describe(WaitState.Train(repo: "Acme/Widget", phase: "ci"), now: t0, estimate: BoardSummary.TrainEstimate(repo: "Acme/Widget", estimateSeconds: 1500, estimatedDoneAt: t0.addingTimeInterval(900)))
        XCTAssertTrue(text.contains("usual trip: 25m00s, expected in 15m00s"), text)
    }

    func testEngineTrainEstimateIsTheMedianOfFinishedTrains() {
        let history = History(path: tempDir() + "/h.sqlite")
        for (i, minutes) in [10.0, 20.0, 40.0].enumerated() {
            history.saveTrainRun(TrainRun(repo: "acme/widget", number: 10 + i, title: "t", url: "u", startedAt: t0.addingTimeInterval(-Double(i + 1) * 7200),
                                          endedAt: t0.addingTimeInterval(-Double(i + 1) * 7200 + minutes * 60), outcome: .landed, members: [], resolved: true))
        }
        let engine = makeEngine(history: history)
        var d = data(train: true, passengers: [101], ci: TrainCI(done: 1, total: 4, failed: 0))
        d.train?.createdAt = t0.addingTimeInterval(-300)
        engine.trainData = ["acme/widget": d]
        let est = engine.boardSummary(now: t0).trains.first
        XCTAssertEqual(est?.estimateSeconds, 1200)
        XCTAssertEqual(est?.estimatedDoneAt, t0.addingTimeInterval(900))
        engine.trainData = ["acme/other": TrainData(repo: "Acme/Other", fetchedAt: t0)]
        XCTAssertEqual(engine.boardSummary(now: t0).trains, [], "a repo with no finished train gets no estimate")
    }

    /// The new commands only read the app's files or write request files: no URLSession, no `gh`, no process.
    func testCliMakesNoNetworkCall() throws {
        let hits = Counter()
        CountingURLProtocol.counter = hits
        URLProtocol.registerClass(CountingURLProtocol.self)
        defer { URLProtocol.unregisterClass(CountingURLProtocol.self) }
        let f = Files(); defer { f.cleanup() }
        try sampleState().write(path: f.state)
        try sampleSummary().write(path: f.summary)
        _ = captureStdout { StatusCLI.main(["--json"], statePath: f.state, summaryPath: f.summary, now: t0) }
        _ = captureStdout { StatusCLI.main([], runners: true, statePath: f.state, summaryPath: f.summary, now: t0) }
        _ = captureStdout { AckCLI.main(["--all"], summaryPath: f.summary, directory: f.dir + "/a", now: t0, notify: {}) }
        _ = captureStdout { WatchCLI.main(["add", "Acme/Widget"], directory: f.dir + "/w", now: t0, notify: {}) }
        _ = captureStdout { NotifySessionCLI.main(["s", "m"], directory: f.dir + "/n", now: t0, notify: {}) }
        _ = captureStdout { TrainCLI.main(["--json"], statePath: f.state, summaryPath: f.summary, now: t0) }
        XCTAssertEqual(hits.value, 0)

        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/WaitBoardHost")
        for name in ["StatusCLI.swift", "AckCLI.swift", "WatchCLI.swift", "TrainCLI.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            for banned in ["URLSession", "URLRequest", "GHFallback", "GitHubClient", "Process()", "Shell.", "posix_spawn"] {
                XCTAssertFalse(text.contains(banned), "\(name) mentions \(banned)")
            }
        }
    }
}

private final class Counter { var value = 0 }

private final class CountingURLProtocol: URLProtocol {
    nonisolated(unsafe) static var counter: Counter?
    override class func canInit(with request: URLRequest) -> Bool { counter?.value += 1; return false }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}
