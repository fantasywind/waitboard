import XCTest
@testable import WaitBoardCore

final class RunTrackerTests: XCTestCase {
    func testTrackerListsRunsAndNamesFailedJobs() {
        let t = URLRouteTransport()
        t.json("actions/runs?per_page=30", """
        {"workflow_runs":[\(runJSON(1, status: "in_progress", pr: 7)),\(runJSON(2, status: "completed", conclusion: "failure")),
        \(runJSON(3, status: "completed", conclusion: "success", updated: t0.addingTimeInterval(-3 * 3600)))]}
        """)
        t.json("runs/2/jobs", #"{"jobs":[{"name":"build","conclusion":"success"},{"name":"test","conclusion":"failure"}]}"#)
        let gh = GitHubClient(transport: t, tokenSource: { "t" })
        let tracker = RunTracker()
        tracker.poll(client: gh, repos: [repoA], hot: [], waiters: [], now: t0)
        let runs = tracker.runEntries(now: t0)
        XCTAssertEqual(runs.map(\.id).sorted(), [1, 2], "a run finished three hours ago is outside the window")
        XCTAssertEqual(runs.first { $0.id == 2 }?.failedJobs, ["test"])
        XCTAssertEqual(runs.first { $0.id == 1 }?.pr, 7)
        XCTAssertEqual(runs.first { $0.id == 1 }?.branch, "feat")
        XCTAssertEqual(runs.first { $0.id == 1 }?.event, "push")
    }

    func testTrackerFollowsARunNobodyListed() {
        let t = URLRouteTransport()
        t.json("actions/runs?per_page=30", #"{"workflow_runs":[]}"#)
        t.json("actions/runs/77", runJSON(77, status: "completed", conclusion: "success"))
        let tracker = RunTracker()
        let w = waitReq(.run, run: 77)
        XCTAssertTrue(tracker.hasPending([w], now: t0))
        tracker.poll(client: GitHubClient(transport: t, tokenSource: { "t" }), repos: [], hot: [], waiters: [w], now: t0)
        XCTAssertTrue(tracker.satisfied(w, now: t0))
        XCTAssertFalse(tracker.hasPending([w], now: t0), "a finished target is not polled again")
        XCTAssertEqual(tracker.waitAcks(for: [w]), [WaitState.Ack(id: w.id, status: "tracking")])
    }

    func testTrackerMarksAMissingRun() {
        let t = URLRouteTransport()
        t.json("actions/runs?per_page=30", #"{"workflow_runs":[]}"#)
        let tracker = RunTracker()
        let w = waitReq(.run, run: 404)
        tracker.poll(client: GitHubClient(transport: t, tokenSource: { "t" }), repos: [], hot: [], waiters: [w], now: t0)
        XCTAssertEqual(tracker.waitAcks(for: [w]).first?.status, "notFound")
        XCTAssertFalse(tracker.hasPending([w], now: t0))
    }

    func testTrackerIdleRepoIsListedAtMostEveryFiveMinutes() {
        let t = URLRouteTransport()
        t.json("actions/runs?per_page=30", #"{"workflow_runs":[]}"#)
        let tracker = RunTracker()
        let gh = GitHubClient(transport: t, tokenSource: { "t" })
        tracker.poll(client: gh, repos: [repoA], hot: [], waiters: [], now: t0)
        tracker.poll(client: gh, repos: [repoA], hot: [], waiters: [], now: t0.addingTimeInterval(15))
        XCTAssertEqual(t.urls.count, 1)
        tracker.poll(client: gh, repos: [repoA], hot: [repoA.slug.lowercased()], waiters: [], now: t0.addingTimeInterval(30))
        XCTAssertEqual(t.urls.count, 1, "a repo with something running is listed once a minute at most")
        tracker.poll(client: gh, repos: [repoA], hot: [repoA.slug.lowercased()], waiters: [], now: t0.addingTimeInterval(61))
        XCTAssertEqual(t.urls.count, 2)
        tracker.poll(client: gh, repos: [repoA], hot: [], waiters: [], now: t0.addingTimeInterval(200))
        XCTAssertEqual(t.urls.count, 2, "nothing running there: not again within five minutes")
        tracker.poll(client: gh, repos: [repoA], hot: [], waiters: [], now: t0.addingTimeInterval(362))
        XCTAssertEqual(t.urls.count, 3)
    }

    func testFailedJobNamesAreLookedUpOncePerFailedRecentRun() {
        let t = URLRouteTransport()
        t.json("actions/runs?per_page=30", """
        {"workflow_runs":[\(runJSON(1, status: "completed", conclusion: "success")),\(runJSON(2, status: "completed", conclusion: "failure")),
        \(runJSON(3, status: "completed", conclusion: "failure", updated: t0.addingTimeInterval(-3 * 3600)))]}
        """)
        t.json("runs/2/jobs", #"{"jobs":[{"name":"test","conclusion":"failure"}]}"#)
        let tracker = RunTracker()
        let gh = GitHubClient(transport: t, tokenSource: { "t" })
        for i in 0..<4 { tracker.poll(client: gh, repos: [repoA], hot: [repoA.slug.lowercased()], waiters: [], now: t0.addingTimeInterval(Double(i) * 15)) }
        XCTAssertEqual(t.urls.filter { $0.contains("/jobs") }.count, 1, "only the recent failed run, once; the success and the three hour old failure are never asked about")
        XCTAssertEqual(tracker.runEntries(now: t0).first { $0.id == 2 }?.failedJobs, ["test"])
    }

    func testWaiterLaneAsksOnlyForTheTarget() {
        let sha = String(repeating: "a", count: 40)
        let t = URLRouteTransport()
        t.json("head_sha=\(sha)", """
        {"workflow_runs":[\(runJSON(5, sha: sha, status: "completed", conclusion: "failure"))]}
        """)
        t.json("runs/5/jobs", #"{"jobs":[{"name":"build","conclusion":"failure"}]}"#)
        let h = History(path: NSTemporaryDirectory() + "waitboard-lane-\(UUID().uuidString).sqlite")
        let gh = GitHubClient(transport: t, tokenSource: { "t" }, usage: UsageMeter(history: h))
        let tracker = RunTracker()
        let w = waitReq(.sha, sha: sha)
        tracker.poll(client: gh, repos: [repoA], hot: [], waiters: [w], now: t0, scope: .waitersOnly)
        XCTAssertEqual(t.urls.count, 2, "the commit's runs, then the failed job names: \(t.urls)")
        XCTAssertTrue(t.urls[0].contains("head_sha="))
        XCTAssertEqual(tracker.runEntries(now: t0).first?.failedJobs, ["build"])
        XCTAssertEqual(Set(h.usageEvents(since: .distantPast).map(\.category)), ["wait-target"])
    }

    func testWaiterLaneKeepsAnOldFinishedRunSomebodyAsksFor() {
        let t = URLRouteTransport()
        t.json("actions/runs/77", runJSON(77, status: "completed", conclusion: "success", updated: t0.addingTimeInterval(-5 * 3600)))
        let tracker = RunTracker()
        let w = waitReq(.run, run: 77)
        tracker.poll(client: GitHubClient(transport: t, tokenSource: { "t" }), repos: [], hot: [], waiters: [w], now: t0, scope: .waitersOnly)
        XCTAssertTrue(tracker.satisfied(w, now: t0))
    }

    func testEngineFastLaneRunsEveryThirtySecondsAndStopsWhenQuotaIsLow() {
        let t = URLRouteTransport()
        let low = ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "300"]
        t.json("actions/runs/77", runJSON(77, status: "in_progress"))
        let path = NSTemporaryDirectory() + "waitboard-engine-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let engine = Engine(client: GitHubClient(transport: t, tokenSource: { "t" }), history: History(path: path))
        engine.waiters = [waitReq(.run, run: 77)]
        XCTAssertTrue(engine.waitersDue(now: t0), "never looked at")
        engine.pollWaiters(now: t0)
        XCTAssertFalse(engine.waitersDue(now: t0.addingTimeInterval(20)))
        XCTAssertTrue(engine.waitersDue(now: t0.addingTimeInterval(30)))
        t.routes = [("actions/runs/77", HTTPReply(status: 200, headers: low, body: Data(runJSON(77, status: "in_progress").utf8)))]
        engine.pollWaiters(now: t0.addingTimeInterval(30))
        XCTAssertFalse(engine.waitersDue(now: t0.addingTimeInterval(70)), "under 10% of the quota the targets follow the main poll")
    }

    func testTrackerPRSummary() {
        let t = URLRouteTransport()
        t.json("actions/runs?per_page=30", #"{"workflow_runs":[]}"#)
        t.json("graphql", """
        {"data":{"t0":{"pullRequest":{"title":"x","url":"https://github.com/Acme/Widget/pull/7","state":"OPEN","isDraft":false,"headRefName":"feat",
        "commits":{"nodes":[{"commit":{"oid":"abc1234def","messageHeadline":"m","committedDate":"2026-01-01T00:00:00Z","statusCheckRollup":{"state":"PENDING","contexts":{"nodes":[
        {"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS"},
        {"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"FAILURE"},
        {"__typename":"CheckRun","name":"e2e","status":"IN_PROGRESS","conclusion":null}]}}}}]}}}}}
        """)
        let tracker = RunTracker()
        let w = waitReq(.pr, pr: 7)
        tracker.poll(client: GitHubClient(transport: t, tokenSource: { "t" }), repos: [], hot: [], waiters: [w], now: t0)
        let p = tracker.prEntries().first
        XCTAssertEqual(p?.checks, WaitState.Counts(pass: 1, fail: 1, run: 1))
        XCTAssertEqual(p?.failedChecks, ["test"])
        XCTAssertEqual(p?.headSha, "abc1234def")
        XCTAssertFalse(tracker.satisfied(w, now: t0), "one check is still running")
    }
}
