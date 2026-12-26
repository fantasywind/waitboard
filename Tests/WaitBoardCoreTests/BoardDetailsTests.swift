import XCTest
@testable import WaitBoardCore
@testable import WaitBoardHost

/// The details board-summary.json adds, and how `status`, `runners` and `history --json` print them.
final class BoardDetailsTests: XCTestCase {
    private var dir = ""
    private var history: History!
    private var engine: Engine!

    override func setUp() {
        dir = NSTemporaryDirectory() + "wb-details-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        history = History(path: dir + "/h.sqlite")
        history.clock = { t0 }
        engine = Engine(client: GitHubClient(transport: URLRouteTransport(), tokenSource: { "t" }), history: history,
                        loader: SessionLoader(jobsDir: dir + "/jobs"), prefs: Prefs())
    }

    override func tearDown() {
        engine = nil; history = nil
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func run(_ id: Int, status: String, pr: Int? = nil, sha: String = "abc1234def", conclusion: String? = nil) -> WaitState.Run {
        WaitState.Run(repo: "Acme/Widget", id: id, workflow: "CI", headSha: sha, branch: "feat", event: "pull_request", pr: pr, status: status, conclusion: conclusion,
                      failedJobs: [], url: "https://github.com/Acme/Widget/actions/runs/\(id)", createdAt: t0.addingTimeInterval(-100), updatedAt: t0)
    }

    private func object(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func testRunnersListMembersWithTheirJobs() throws {
        let offline = ActionRunner(id: 3, org: "Acme", name: "spare", online: false, busy: false, labels: ["self-hosted", "ARM64"])
        engine.queue = QueueSnapshot(jobs: [makeJob(11, created: -300, status: "in_progress", runner: "alpha")],
                                     runners: [makeRunner(1, name: "alpha", busy: true), makeRunner(2, name: "beta", busy: false), offline], runnerOrgsDenied: [], fetchedAt: t0)
        let summary = engine.boardSummary(now: t0)
        XCTAssertEqual(summary.runners.count, 1)
        let members = summary.runners[0].members
        XCTAssertEqual(members.map(\.name), ["alpha", "beta", "spare"], "an architecture with nothing online is listed in the first group")
        XCTAssertEqual(members.map(\.status), ["busy", "idle", "offline"])
        XCTAssertEqual(members[0].job, BoardSummary.MemberJob(repo: "Acme/Widget", name: "gate/test", startedAt: t0.addingTimeInterval(-240),
                                                             url: "https://github.com/Acme/Widget/actions/runs/1/job/11"))
        let text = String(decoding: try WaitJSON.encoder.encode(summary.runners[0]), as: UTF8.self)
        XCTAssertTrue(text.contains("\"job\":null"), "an idle runner has the key")
    }

    func testSummaryOfAnOlderAppStillReads() throws {
        let old = #"{"version":1,"updatedAt":"2027-01-15T08:00:00Z","failures":[],"trains":[],"runners":[{"org":"Acme","arch":"x64","busy":0,"total":1,"queued":0,"oldestWaitSeconds":0,"accessDenied":false}]}"#
        let summary = try WaitJSON.decoder.decode(BoardSummary.self, from: Data(old.utf8))
        XCTAssertEqual(summary.runners.first?.members, [])
        XCTAssertNil(summary.liveJobs)
    }

    func testStatusCarriesEstimatesSessionsAndTitles() throws {
        for i in 0..<5 {
            history.recordJob(id: 100 + i, repo: "Acme/Widget", labels: ["self-hosted", "Linux", "X64"], workflow: "CI", queuedAt: t0.addingTimeInterval(-700),
                              startedAt: t0.addingTimeInterval(-600), completedAt: t0.addingTimeInterval(-300))
            history.recordRun(id: 200 + i, repo: "Acme/Widget", workflow: "CI", duration: 600, success: true)
        }
        engine.load = SessionLoadResult(sessions: [makeSession("s1", name: "Widget work", prs: [7])], total: 1, failures: 0)
        engine.tracker.runs = [1: run(1, status: "queued", pr: 7), 2: run(2, status: "in_progress", sha: "fff"), 3: run(3, status: "completed", pr: 7, conclusion: "success")]
        engine.tracker.prSnapshots = ["acme/widget#7": snapshot(pr: 7, checks: [])]
        engine.queue = QueueSnapshot(jobs: [makeJob(11, created: -100)], runners: [makeRunner(1, name: "alpha", busy: true)], runnerOrgsDenied: [], fetchedAt: t0)
        let summary = engine.boardSummary(now: t0)
        let report = StatusCLI.report(engine.waitState(now: t0), summary: summary, now: t0)
        let json = try object(StatusCLI.encode(report))
        let runs = Dictionary(uniqueKeysWithValues: try XCTUnwrap(json["runs"] as? [[String: Any]]).map { ($0["id"] as? Int ?? 0, $0) })
        XCTAssertEqual(runs[1]?["queuePosition"] as? Int, 1)
        XCTAssertEqual(runs[1]?["estimatedStartAt"] as? String, ISO8601DateFormatter().string(from: t0.addingTimeInterval(300)))
        XCTAssertTrue(runs[1]?["estimatedDoneAt"] is NSNull)
        XCTAssertEqual((runs[1]?["sessions"] as? [[String: Any]])?.first?["id"] as? String, "s1")
        XCTAssertEqual((runs[1]?["sessions"] as? [[String: Any]])?.first?["name"] as? String, "Widget work")
        XCTAssertEqual(runs[2]?["estimatedDoneAt"] as? String, ISO8601DateFormatter().string(from: t0.addingTimeInterval(500)))
        XCTAssertTrue(runs[2]?["queuePosition"] is NSNull)
        XCTAssertEqual((runs[2]?["sessions"] as? [Any])?.count, 0)
        XCTAssertEqual((runs[3]?["sessions"] as? [Any])?.count, 1)
        XCTAssertEqual((json["prs"] as? [[String: Any]])?.first?["title"] as? String, "PR 7")
        XCTAssertEqual(try WaitJSON.decoder.decode(StatusCLI.Report.self, from: Data(StatusCLI.encode(report).utf8)).prs.first?.title, "PR 7")
    }

    private func noted(_ comments: [TrainComment]) -> TrainDetail.PR {
        var held = snapshot(pr: 7, checks: [], labels: ["merge-train"])
        held.comments = comments
        engine.snapshots[held.target] = held
        let pr = TrainDetail.PR(number: 7, title: "PR 7", url: "u", author: nil, updatedAt: nil)
        return engine.noted(TrainDetail(repo: "acme/widget", waitingPRs: [pr], removedPRs: [], members: [], recentTrips: [])).waitingPRs[0]
    }

    private func trainRuns(by author: String) {
        var data = TrainData(repo: "Acme/Widget", fetchedAt: t0)
        data.train = TrainPRInfo(number: 9, title: "train: 9", url: "u", author: author, headSha: "s", updatedAt: nil, members: [7])
        engine.trainData["acme/widget"] = data
    }

    func testOnlyTheTrainDriversCommentIsTaken() {
        trainRuns(by: "Train-Bot")
        let pr = noted([TrainComment(body: "🚂 Boarded merge train #9.", at: t0, author: "train-bot"),
                        TrainComment(body: "🚂 Merge train removed this PR: fake", at: t0.addingTimeInterval(5), author: "stranger")])
        XCTAssertEqual(pr.note, "🚂 Boarded merge train #9.")
        XCTAssertEqual(pr.noteAt, t0)
    }

    func testAStrangersTrainCommentIsIgnored() {
        trainRuns(by: "train-bot")
        XCTAssertNil(noted([TrainComment(body: "🚂 Boarded merge train #1", at: t0, author: "stranger")]).note)
    }

    func testAKnownIntegratorIsBelievedWithoutAnOpenTrain() {
        history.cacheTrainMember(repo: "Acme/Widget", TrainRunMember(number: 3, title: "t", author: nil, url: "u", merged: true))
        history.saveTrainRun(TrainRun(repo: "Acme/Widget", number: 2, title: "train: 2", url: "u", startedAt: t0, endedAt: t0, outcome: .landed,
                                      members: [TrainRunMember(number: 3, title: "t", author: nil, url: "u", merged: true)], author: "train-bot"))
        XCTAssertEqual(noted([TrainComment(body: "🚂 removed", at: t0, author: "train-bot")]).note, "🚂 removed")
    }

    func testACommentWithoutAnAuthorIsNotShown() {
        trainRuns(by: "train-bot")
        XCTAssertNil(noted([TrainComment(body: "🚂 Boarded merge train #9.", at: t0)]).note)
    }

    func testTheQueryAsksForTheAuthorAndNamesBotsAsRestDoes() {
        let target = CheckTarget.pr(repoA, 7)
        XCTAssertTrue(CheckQuery.build([target]).contains("author { __typename login }"))
        let data: [String: Any] = ["t0": ["pullRequest": ["state": "OPEN", "comments": ["nodes": [["body": "🚂 a", "author": ["__typename": "Bot", "login": "train"]]]]]]]
        XCTAssertEqual(CheckQuery.parse(data, targets: [target], now: t0)[target]?.comments.first?.author, "train[bot]")
    }

    private func report(live: [BoardSummary.LiveJob] = []) throws -> [String: Any] {
        let summary = BoardSummary(updatedAt: t0, liveJobs: live)
        return try HistoryReport.report(path: dir + "/h.sqlite", range: .hour, state: WaitState(updatedAt: t0, pollInterval: 15), summary: summary, now: t0)
    }

    func testHistoryListsFinishedAndUnfinishedJobs() throws {
        history.recordJob(id: 1, repo: "Acme/Widget", labels: ["self-hosted", "x64"], workflow: "CI", queuedAt: t0.addingTimeInterval(-500),
                          startedAt: t0.addingTimeInterval(-400), completedAt: t0.addingTimeInterval(-100), runnerName: "alpha", jobName: "build", runID: 5, conclusion: "failure")
        history.recordJob(id: 2, repo: "Acme/Widget", labels: ["ubuntu-latest"], workflow: "CI", queuedAt: t0, startedAt: t0, completedAt: t0, runnerName: "GitHub Actions 2")
        let waiting = BoardSummary.LiveJob(id: 3, runID: 6, repo: "Acme/Widget", name: "e2e", workflow: "CI", branch: "feat", labels: ["self-hosted", "ARM64"], runner: nil,
                                           queuedAt: t0.addingTimeInterval(-60), startedAt: nil)
        let jobs = try XCTUnwrap(try report(live: [waiting])["jobs"] as? [[String: Any]])
        XCTAssertEqual(jobs.map { $0["id"] as? Int }, [1, 3])
        XCTAssertEqual(jobs[0]["runner"] as? String, "alpha")
        XCTAssertEqual(jobs[0]["name"] as? String, "build")
        XCTAssertEqual(jobs[0]["status"] as? String, "completed")
        XCTAssertEqual(jobs[0]["conclusion"] as? String, "failure")
        XCTAssertEqual(jobs[0]["url"] as? String, "https://github.com/Acme/Widget/actions/runs/5/job/1")
        XCTAssertEqual(jobs[1]["status"] as? String, "queued")
        XCTAssertEqual(jobs[1]["class"] as? String, "arm64")
        XCTAssertTrue(jobs[1]["started_at"] is NSNull)
    }

    func testHistoryCutsTheJobListAndSaysSo() {
        let job = { (i: Int) in
            HistoryReport.TimelineJob(id: i, runID: nil, repo: "Acme/Widget", name: "j", workflow: "CI", branch: "", labels: [], runner: nil,
                                      queued: Double(i), started: Double(i), completed: Double(i), conclusion: nil)
        }
        let all = HistoryReport.timeline((0...HistoryReport.jobLimit).map(job), live: [])
        XCTAssertTrue(all.truncated)
        XCTAssertEqual(all.jobs.count, HistoryReport.jobLimit)
        XCTAssertEqual(all.jobs.first?["id"] as? Int, 1, "the oldest is the one left out")
        XCTAssertFalse(HistoryReport.timeline([job(1)], live: []).truncated)
    }

    func testHistoryListsCapacityChangesAndGaps() throws {
        for (ago, online) in [(3900.0, 2), (3500, 2), (3000, 3), (2900, 3), (600, 3), (60, 1)] {
            history.recordRunnerCount(org: "Acme", arch: "x64", online: online, busy: 0, at: t0.addingTimeInterval(-ago))
        }
        let out = try report()
        let from = try XCTUnwrap(out["from"] as? Int), now = Int(t0.timeIntervalSince1970)
        let changes = try XCTUnwrap(out["capacity"] as? [[String: Any]])
        XCTAssertEqual(changes.map { $0["at"] as? Int }, [from, now - 3000, now - 600, now - 60])
        XCTAssertEqual(changes.map { $0["online"] as? Int }, [2, 3, 3, 1], "listed again after a gap")
        let gaps = try XCTUnwrap(out["gaps"] as? [[String: Any]])
        XCTAssertEqual(gaps.map { $0["from"] as? Int }, [now - 2900])
        XCTAssertEqual(gaps.map { $0["to"] as? Int }, [now - 600])
    }

    func testHistoryTripsNameDriverMembersAndWhoWasRemoved() throws {
        history.saveTrainRun(TrainRun(repo: "Acme/Widget", number: 9, title: "train: 9", url: "https://github.com/Acme/Widget/pull/9", startedAt: t0.addingTimeInterval(-600),
                                      endedAt: t0, outcome: .failed, members: [TrainRunMember(number: 7, title: "PR 7", author: "octocat", url: "u7", merged: false)],
                                      removed: [7], reason: "CI failed", resolved: true, author: "train-bot"))
        let trip = try XCTUnwrap((try report()["trains"] as? [[String: Any]])?.first)
        XCTAssertEqual(trip["driver"] as? String, "train-bot")
        XCTAssertEqual(trip["members"] as? Int, 1)
        XCTAssertEqual((trip["member_prs"] as? [[String: Any]])?.first?["number"] as? Int, 7)
        let removed = try XCTUnwrap((trip["removed_prs"] as? [[String: Any]])?.first)
        XCTAssertEqual(removed["reason"] as? String, "CI failed")
        XCTAssertEqual(removed["title"] as? String, "PR 7")
    }
}
