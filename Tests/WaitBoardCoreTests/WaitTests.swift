import XCTest
@testable import WaitBoardCore
@testable import WaitBoardHost

final class WaitTests: XCTestCase {
    // MARK: arguments

    func parse(_ a: String) -> WaitArgs? { if case .success(let v) = WaitArgParser.parse(a.split(separator: " ").map(String.init)) { return v } else { return nil } }

    func testArguments() {
        XCTAssertEqual(parse("123"), WaitArgs(target: .run(123), repo: nil, workflow: nil, timeout: 3600))
        XCTAssertEqual(parse("123 --repo a/b --timeout 90s")?.timeout, 90)
        XCTAssertEqual(parse("123 --repo a/b")?.repo, "a/b")
        XCTAssertEqual(parse("https://github.com/a/b/actions/runs/55/job/9"), WaitArgs(target: .run(55), repo: "a/b", workflow: nil, timeout: 3600))
        XCTAssertEqual(parse("pr 7"), WaitArgs(target: .pr(7), repo: nil, workflow: nil, timeout: 3600))
        XCTAssertEqual(parse("pr a/b#7")?.repo, "a/b")
        XCTAssertEqual(parse("pr https://github.com/a/b/pull/7/files"), WaitArgs(target: .pr(7), repo: "a/b", workflow: nil, timeout: 3600))
        XCTAssertEqual(parse("--sha HEAD --workflow CI --timeout 2h"), WaitArgs(target: .sha("HEAD"), repo: nil, workflow: "CI", timeout: 7200))
        XCTAssertEqual(WaitArgParser.duration("30"), 1800)
    }

    func testBadArgumentsAreUsageErrors() {
        for bad in ["", "abc", "pr", "pr x", "123 456", "--timeout 0 123", "--bogus 1", "--workflow CI 123", "123 --repo nope", "pr a/b#7 --repo c/d"] {
            XCTAssertNil(parse(bad), bad)
        }
    }

    // MARK: evaluator

    // MARK: evaluator

    func testRunVerdicts() {
        let w = waitReq(.run, run: 9)
        guard case .pending = WaitEvaluator.evaluate(w, state: waitState(), now: t0) else { return XCTFail("unknown run: keep waiting") }
        guard case .pending(let p, _) = WaitEvaluator.evaluate(w, state: waitState([waitRun()]), now: t0) else { return XCTFail() }
        XCTAssertTrue(p.contains("in_progress"), p)
        XCTAssertEqual(WaitEvaluator.evaluate(w, state: waitState([waitRun(status: "completed", conclusion: "success")]), now: t0),
                       .done(code: 0, line: "waitboard: Acme/Widget run 9 \"CI\": success in 4m10s; https://github.com/Acme/Widget/actions/runs/9"))
        XCTAssertEqual(WaitEvaluator.evaluate(w, state: waitState([waitRun(status: "completed", conclusion: "failure", failed: ["build", "test"])]), now: t0),
                       .done(code: 1, line: "waitboard: Acme/Widget run 9 \"CI\": failure; failed jobs: build, test; https://github.com/Acme/Widget/actions/runs/9"))
        guard case .done(3, _) = WaitEvaluator.evaluate(w, state: waitState([waitRun(status: "completed", conclusion: "cancelled")]), now: t0) else { return XCTFail("cancelled is 3") }
        guard case .done(1, _) = WaitEvaluator.evaluate(w, state: waitState([waitRun(status: "completed", conclusion: "timed_out")]), now: t0) else { return XCTFail("timed out run is a failure") }
        guard case .done(0, _) = WaitEvaluator.evaluate(w, state: waitState([waitRun(status: "completed", conclusion: "skipped")]), now: t0) else { return XCTFail("skipped is fine") }
        guard case .done(1, let line) = WaitEvaluator.evaluate(w, state: waitState(waits: [WaitState.Ack(id: w.id, status: "notFound")]), now: t0) else { return XCTFail() }
        XCTAssertTrue(line.contains("not found"), line)
    }

    func testShaWaitsForTheRunToAppearThenForAllRuns() {
        let w = waitReq(.sha, sha: "abc1234", age: 20)
        guard case .pending(let p, _) = WaitEvaluator.evaluate(w, state: waitState(), now: t0) else { return XCTFail() }
        XCTAssertTrue(p.contains("no run yet"), p)
        let gone = waitReq(.sha, sha: "abc1234", age: 700)
        guard case .done(4, _) = WaitEvaluator.evaluate(gone, state: waitState(), now: t0) else { return XCTFail("nothing ever started: timeout code") }
        let mixed = waitState([waitRun(1, status: "completed", conclusion: "success"), waitRun(2, status: "in_progress", workflow: "Deploy")])
        guard case .pending(let q, _) = WaitEvaluator.evaluate(w, state: mixed, now: t0) else { return XCTFail() }
        XCTAssertTrue(q.contains("1 of 2 runs still going"), q)
        let other = waitState([waitRun(3, status: "completed", conclusion: "success", sha: "ffff")])
        guard case .pending = WaitEvaluator.evaluate(w, state: other, now: t0) else { return XCTFail("another commit's run is not ours") }
        let done = waitState([waitRun(1, status: "completed", conclusion: "success"), waitRun(2, status: "completed", conclusion: "failure", failed: ["lint"], workflow: "Lint")])
        guard case .done(1, let line) = WaitEvaluator.evaluate(w, state: done, now: t0) else { return XCTFail() }
        XCTAssertTrue(line.contains("Lint failure (lint)"), line)
        let named = waitReq(.sha, sha: "abc1234", workflow: "lint")
        guard case .done(1, _) = WaitEvaluator.evaluate(named, state: done, now: t0) else { return XCTFail("workflow filter, case-insensitive") }
    }

    func testShaGivesSiblingWorkflowsTimeToAppear() {
        var fresh = waitRun(1, status: "completed", conclusion: "success")
        fresh.createdAt = t0.addingTimeInterval(-5)
        guard case .pending = WaitEvaluator.evaluate(waitReq(.sha, sha: "abc1234"), state: waitState([fresh]), now: t0) else { return XCTFail("5 s after the run appeared: wait for siblings") }
        guard case .done(0, _) = WaitEvaluator.evaluate(waitReq(.sha, sha: "abc1234", workflow: "CI"), state: waitState([fresh]), now: t0) else { return XCTFail("a named workflow needs no grace") }
    }

    func testPRVerdicts() {
        let w = waitReq(.pr, pr: 7)
        guard case .pending(let p, let head) = WaitEvaluator.evaluate(w, state: waitState(prs: [waitPR(.init(pass: 2, run: 1, queue: 1))]), now: t0) else { return XCTFail() }
        XCTAssertTrue(p.contains("2/4 checks done"), p)
        XCTAssertEqual(head, "abc1234def")
        guard case .done(0, let ok) = WaitEvaluator.evaluate(w, state: waitState(prs: [waitPR(.init(pass: 4))]), now: t0) else { return XCTFail() }
        XCTAssertTrue(ok.contains("all 4 checks passed"), ok)
        guard case .done(1, let bad) = WaitEvaluator.evaluate(w, state: waitState(prs: [waitPR(.init(pass: 3, fail: 1), failed: ["test"])]), now: t0) else { return XCTFail() }
        XCTAssertTrue(bad.contains("1 of 4 checks failed: test"), bad)
        guard case .done(3, _) = WaitEvaluator.evaluate(w, state: waitState(prs: [waitPR(.init(pass: 3, cancelled: 1))]), now: t0) else { return XCTFail() }
        guard case .pending = WaitEvaluator.evaluate(w, state: waitState(prs: [waitPR(.init())]), now: t0) else { return XCTFail("no checks yet: right after a push") }
        guard case .done(0, _) = WaitEvaluator.evaluate(waitReq(.pr, pr: 7, age: 400), state: waitState(prs: [waitPR(.init())]), now: t0) else { return XCTFail("a PR without CI is not a hang") }
        guard case .done(3, _) = WaitEvaluator.evaluate(w, state: waitState(prs: [waitPR(.init(pass: 1), open: false)]), now: t0) else { return XCTFail("merged or closed") }
    }

    // MARK: fallback

    func testFallbackRunUsesOneRequestAndNamesFailedJobs() {
        var calls: [[String]] = []
        let fb = GHFallback(gh: { args in
            calls.append(args)
            if args[1].hasSuffix("/jobs?per_page=100") { return (0, #"{"jobs":[{"name":"test","conclusion":"failure"}]}"#, "") }
            return (0, runJSON(5, status: "completed", conclusion: "failure"), "")
        })
        let w = waitReq(.run, run: 5)
        guard case .success(let st) = fb.fetch(w, now: t0) else { return XCTFail() }
        XCTAssertEqual(st.runs.first?.failedJobs, ["test"])
        XCTAssertEqual(calls.count, 2, "the run, then the jobs once it failed")
        calls = []
        let running = GHFallback(gh: { args in calls.append(args); return (0, runJSON(5), "") })
        _ = running.fetch(w, now: t0)
        XCTAssertEqual(calls.count, 1, "one request per round while it runs (gh run watch makes two)")
        XCTAssertEqual(calls.first, ["api", "repos/acme/widget/actions/runs/5"])
    }

    func testFallbackFailureAndMissingGh() {
        let w = waitReq(.run, run: 5)
        guard case .failure(let e) = GHFallback(gh: { _ in (127, "", "no such file") }).fetch(w) else { return XCTFail() }
        XCTAssertTrue(e.fatal)
        guard case .failure(let e2) = GHFallback(gh: { _ in (1, "", "HTTP 502") }).fetch(w) else { return XCTFail() }
        XCTAssertFalse(e2.fatal)
    }

    func testWaitLoopFallsBackWhenThereIsNoState() {
        let dir = NSTemporaryDirectory() + "waitboard-loop-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = WaitRequest(kind: .run, repo: "acme/widget", run: 5, createdAt: Date(), expiresAt: Date().addingTimeInterval(600))
        let fb = GHFallback(gh: { _ in (0, runJSON(5, status: "completed", conclusion: "success"), "") })
        let code = WaitCLI.wait(w, timeout: 20, statePath: dir + "/state.json", store: WaitRequestStore(directory: dir + "/req"), fallback: fb)
        XCTAssertEqual(code, 0)
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: dir + "/req")) ?? []).isEmpty, "no request is left behind")
    }

    func testWaitLoopReadsAFreshStateWithoutGh() throws {
        let dir = NSTemporaryDirectory() + "waitboard-loop-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = WaitRequest(kind: .run, repo: "acme/widget", run: 5, createdAt: Date(), expiresAt: Date().addingTimeInterval(600))
        var r = waitRun(5, status: "completed", conclusion: "success"); r.updatedAt = Date()
        try WaitState(updatedAt: Date(), pollInterval: 15, pid: getpid(), runs: [r], waits: [.init(id: w.id, status: "tracking")]).write(path: dir + "/state.json")
        let fb = GHFallback(gh: { _ in XCTFail("gh must not be called"); return (1, "", "") })
        XCTAssertEqual(WaitCLI.wait(w, timeout: 20, statePath: dir + "/state.json", store: WaitRequestStore(directory: dir + "/req"), fallback: fb), 0)
    }

    func testWaitLoopTimesOut() throws {
        let dir = NSTemporaryDirectory() + "waitboard-loop-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let w = WaitRequest(kind: .run, repo: "acme/widget", run: 5, createdAt: Date(), expiresAt: Date().addingTimeInterval(600))
        var r = waitRun(5); r.updatedAt = Date()
        try WaitState(updatedAt: Date(), pollInterval: 15, pid: getpid(), runs: [r], waits: [.init(id: w.id, status: "tracking")]).write(path: dir + "/state.json")
        XCTAssertEqual(WaitCLI.wait(w, timeout: 1, statePath: dir + "/state.json", store: WaitRequestStore(directory: dir + "/req"), readEvery: 0.2), 4)
    }
}
