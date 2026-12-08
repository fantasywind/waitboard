import XCTest
@testable import WaitBoardCore
@testable import WaitBoardActivity

// The phone's own card (plan A): one activity, every "notify me" CI on it. The scenario file the holder's planner shares (LiveStagePlannerTests) covers the
// ordering, cap and timing rules; these cover what is particular to the foreground planner.
final class LiveActivityPlannerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func check(_ n: String, _ s: CheckStatus) -> CheckRow { CheckRow(name: n, status: s, timeText: "", url: nil) }

    private func row(_ id: String, tone: Tone, checks: [CheckRow], notify: Bool = true, title: String = "api · #219") -> CIRow {
        CIRow(id: id, sha: "abcdef0123", title: title, subtitle: "Add rate limiting", elapsedText: "4 min", statusText: "", rowStatus: "", tone: tone, segments: checks.map(\.status),
              sessionText: "", checks: checks, etaText: "about 3 min", prURL: "https://github.com/acme/api/pull/219", runURL: nil, stale: false, notifyOn: notify, failureKey: nil, elapsedSort: 0)
    }

    private func board(_ rows: [CIRow] = [], results: [CIResult] = []) -> BoardState { var b = BoardState(updatedAt: now); b.ci = rows; b.results = results; return b }
    private func plan(_ b: BoardState, _ cur: LiveActivityState?, at: TimeInterval = 0) -> LiveActivityAction { LiveActivityPlanner.plan(board: b, current: cur, now: now.addingTimeInterval(at)) }

    func testNothingStartsWithoutNotifyMeEvenWhenCIRuns() {
        XCTAssertEqual(plan(board([row("a", tone: .run, checks: [check("build", .run)], notify: false)]), nil), .none)
    }

    func testNotifyMeOnARunningCIStartsTheCard() {
        guard case .start(let s) = plan(board([row("a", tone: .run, checks: [check("build", .pass), check("integration", .run), check("deploy-preview", .queue)])]), nil) else { return XCTFail() }
        XCTAssertEqual(s.rows.count, 1); XCTAssertEqual(s.waiting, 1); XCTAssertFalse(s.isFinal)
        let r = s.rows[0]
        XCTAssertEqual(r.rowId, "a"); XCTAssertEqual(r.repo, "api"); XCTAssertEqual(r.ref, "#219"); XCTAssertEqual(r.done, 1); XCTAssertEqual(r.total, 3); XCTAssertEqual(r.phase, .running)
        XCTAssertEqual(r.url, "https://github.com/acme/api/pull/219")
    }

    func testProgressUpdatesAndNoChangeDoesNothing() {
        let r1 = row("a", tone: .run, checks: [check("build", .run)])
        guard case .start(let s0) = plan(board([r1]), nil) else { return XCTFail() }
        XCTAssertEqual(plan(board([r1]), s0, at: 30), .none, "only the clock moved")
        let r2 = row("a", tone: .run, checks: [check("build", .pass), check("e2e", .run)])
        guard case .update(let s1) = plan(board([r2]), s0, at: 30) else { return XCTFail() }
        XCTAssertEqual(s1.rows[0].done, 1); XCTAssertEqual(s1.startedAt, s0.startedAt, "the start time stays")
    }

    func testAFailureStaysOnTheCardForFiveMinutesThenTheCardEnds() {
        let r = row("a", tone: .run, checks: [check("build", .pass), check("e2e", .run)])
        guard case .start(let s0) = plan(board([r]), nil) else { return XCTFail() }
        let failed = row("a", tone: .fail, checks: [check("lint", .fail), check("e2e (chromium)", .fail), check("build", .pass)])
        guard case .update(let s1) = plan(board([failed]), s0, at: 10) else { return XCTFail("a failure is an update, the card stays") }
        XCTAssertEqual(s1.rows[0].phase, .failed); XCTAssertEqual(s1.rows[0].failedName, "lint"); XCTAssertEqual(s1.rows[0].failedCount, 2); XCTAssertTrue(s1.isFinal)
        XCTAssertEqual(plan(board([failed]), s1, at: 10 + 299), .none, "still within the five minutes")
        guard case .end(let s2) = plan(board([failed]), s1, at: 10 + 300) else { return XCTFail() }
        XCTAssertEqual(s2.rows.map(\.phase), [.failed], "the card closes still listing the result")
    }

    func testARowThatLeftTheBoardIsPassedOrFailedFromTheResults() {
        let r = row("a", tone: .run, checks: [check("build", .run), check("unit", .queue)])
        guard case .start(let s0) = plan(board([r]), nil) else { return XCTFail() }
        guard case .update(let ok) = plan(board(), s0, at: 5) else { return XCTFail() }
        XCTAssertEqual(ok.rows[0].phase, .passed); XCTAssertEqual(ok.rows[0].done, ok.rows[0].total)
        let res = CIResult(key: "a", sha: "x", outcome: .failed, failedNames: ["unit"], checkCount: 2, finishedAt: now, startedAt: nil, sessionKey: "", sessionNames: [], label: "api #219", prURL: nil, runURL: nil)
        guard case .update(let bad) = plan(board(results: [res]), s0, at: 5) else { return XCTFail() }
        XCTAssertEqual(bad.rows[0].phase, .failed); XCTAssertEqual(bad.rows[0].failedName, "unit")
    }

    func testASecondNotifyMeCIJoinsTheSameCardAndNeverStartsAnother() {
        let a = row("a", tone: .run, checks: [check("build", .run)]), b = row("b", tone: .run, checks: [check("build", .run)], title: "web · #7")
        guard case .start(let s0) = plan(board([a]), nil) else { return XCTFail() }
        guard case .update(let s1) = plan(board([a, b]), s0, at: 5) else { return XCTFail("the new CI is an update of the same card") }
        XCTAssertEqual(Set(s1.rows.map(\.rowId)), ["a", "b"]); XCTAssertEqual(s1.waiting, 2)
        if case .start = plan(board([a, b]), s1, at: 6) { XCTFail("a second activity must not start") }
    }

    func testTheCardCapsAtFourRowsAndCountsTheRest() {
        let rows = (1...6).map { row("r\($0)", tone: .run, checks: [check("build", .run)], title: "repo\($0) · #\($0)") }
        guard case .start(let s) = plan(board(rows), nil) else { return XCTFail() }
        XCTAssertEqual(s.rows.count, LiveSummary.maxRows); XCTAssertEqual(s.waiting, 6)
    }

    func testFailedFirstThenSoonestThenQueuedLast() {
        var soon = row("soon", tone: .run, checks: [check("a", .pass), check("b", .run)], title: "soon · #1"); soon.etaSeconds = 120
        var later = row("later", tone: .run, checks: [check("a", .pass), check("b", .run)], title: "later · #2"); later.etaSeconds = 900
        var queued = row("queued", tone: .queue, checks: [check("a", .queue)], title: "q · #3"); queued.runnerLabel = "ARM64"; queued.waitedSeconds = 250
        guard case .start(let s0) = plan(board([queued, later, soon]), nil) else { return XCTFail() }
        XCTAssertEqual(s0.rows.map(\.rowId), ["soon", "later", "queued"])
        XCTAssertEqual(s0.rows[2].runner, "ARM64"); XCTAssertEqual(s0.rows[2].queuedSince, Date(timeIntervalSince1970: 1_800_000_000 - 4 * 60), "250 s ago, to the nearest minute: the same for every poll")
        XCTAssertEqual(s0.fastestEtaAt, s0.rows[0].etaAt)
        let failedRow = row("later", tone: .fail, checks: [check("a", .fail)], title: "later · #2")
        guard case .update(let s1) = plan(board([queued, failedRow, soon]), s0, at: 5) else { return XCTFail() }
        XCTAssertEqual(s1.rows.map(\.rowId), ["later", "soon", "queued"], "failed first")
    }

    func testOnlyAPRPageOnGitHubOrAConfiguredHostIsLinked() {
        let ghe: Set<String> = ["ghe.example.com"]
        let ok = ["https://github.com/acme/api/pull/1", "HTTPS://GitHub.com:443/acme/api/pull/1?x=1#y", "https://ghe.example.com/acme/api/pull/9"]
        for u in ok { XCTAssertEqual(LiveSummary.prURL(u, hosts: ghe), u, u) }
        let refused = ["waitboard://github.com/acme/api/pull/1", "javascript:alert(1)//github.com/pull/1", "http://github.com/acme/api/pull/1", "https://evil.example/acme/api/pull/1",
                       "https://github.com.evil.example/acme/api/pull/1", "https://github.com@evil.example/acme/api/pull/1", "https://evil.example@github.com/acme/api/pull/1",
                       "https://github.com:8443/acme/api/pull/1", "https://github.com/acme/api/commit/abc", "https://github.com/?x=/pull/1", "https://github.com", "https://github.com/acme/ api/pull/1",
                       "https://gіthub.com/acme/api/pull/1", "https://ghe.example.com/acme/api/pull/9", "", "https://"]
        for u in refused { XCTAssertNil(LiveSummary.prURL(u, hosts: u.contains("ghe.") ? [] : ghe), u) }
        XCTAssertNil(LiveSummary.prURL(nil))
    }

    func testALinkIsLimitedInUTF8BytesNotCharacters() {
        let tail = "https://github.com/acme/api/pull/1"
        let fits = tail + "/" + String(repeating: "a", count: LiveSummary.maxURL - tail.utf8.count - 1)
        XCTAssertNotNil(LiveSummary.prURL(fits)); XCTAssertNil(LiveSummary.prURL(fits + "a"))
        // 40 CJK characters are 40 by `count` and 120 UTF-8 bytes
        let wide = tail + "/" + String(repeating: "測", count: 40)
        XCTAssertLessThan(wide.count, LiveSummary.maxURL); XCTAssertGreaterThan(wide.utf8.count, LiveSummary.maxURL)
        XCTAssertNil(LiveSummary.prURL(wide))
    }

    func testACIBeyondTheFourthRowIsFollowedAndItsFailureTakesTheFirstPlace() {
        func running(_ n: Int) -> CIRow { var r = row("r\(n)", tone: .run, checks: [check("build", .run)], title: "repo\(n) · #\(n)"); r.etaSeconds = TimeInterval(n * 100); return r }
        let rows = (1...5).map(running)
        let first = LiveActivityPlanner.plan(board: board(rows), current: nil, tracked: nil, now: now)
        guard case .start(let s0) = first.action else { return XCTFail() }
        XCTAssertEqual(s0.rows.map(\.rowId), ["r1", "r2", "r3", "r4"]); XCTAssertEqual(s0.waiting, 5); XCTAssertEqual(first.tracked.count, 5)
        // the fifth fails: it was never on the card, but it is known, so it is put in the first place
        let failed = row("r5", tone: .fail, checks: [check("lint", .fail)], title: "repo5 · #5")
        let second = LiveActivityPlanner.plan(board: board(Array(rows[0..<4]) + [failed]), current: s0, tracked: first.tracked, now: now.addingTimeInterval(5))
        guard case .update(let s1) = second.action else { return XCTFail("a failure of a hidden CI is an update") }
        XCTAssertEqual(s1.rows.map(\.rowId), ["r5", "r1", "r2", "r3"]); XCTAssertEqual(s1.rows[0].phase, .failed); XCTAssertEqual(s1.waiting, 4)
        // without `tracked` (an activity that is not the holder's) only the card's own rows are known
        let blind = LiveActivityPlanner.plan(board: board(Array(rows[0..<4]) + [failed]), current: s0, now: now.addingTimeInterval(5))
        guard case .update(let s2) = blind else { return XCTFail() }
        XCTAssertEqual(s2.rows.map(\.rowId), ["r1", "r2", "r3", "r4"], "r5 is not known to it, and a failed CI is not taken in as a new one")
    }
}
