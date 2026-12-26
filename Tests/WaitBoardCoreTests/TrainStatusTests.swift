import XCTest
@testable import WaitBoardCore

/// Stages and the stall rule follow plugins/merge-train/.../kit/train.mjs.
final class TrainPhaseTests: LocalizedTestCase {
    func testIdleWithoutPassengersOrTrain() {
        XCTAssertEqual(TrainLogic.phase(data(), now: t0), .idle)
        XCTAssertEqual(TrainLogic.phase(data(release: 4 * 3600), now: t0), .idle)
    }

    func testJustReleasedOnlyWhenNobodyWaits() {
        XCTAssertEqual(TrainLogic.phase(data(release: 300), now: t0), .released)
        XCTAssertEqual(TrainLogic.phase(data(release: TrainLogic.releasedWindow + 1), now: t0), .idle)
        XCTAssertEqual(TrainLogic.phase(data(passengers: [103], release: 300), now: t0), .waiting)
    }

    func testWaitingToAssembleHasPassengersButNoTrainPR() {
        XCTAssertEqual(TrainLogic.phase(data(passengers: [101, 102]), now: t0), .waiting)
    }

    func testRunningCIShowsProgress() {
        XCTAssertEqual(TrainLogic.phase(data(train: true, passengers: [101, 102], ci: TrainCI(done: 6, total: 9, failed: 0)), now: t0), .ci(done: 6, total: 9))
        XCTAssertEqual(TrainLogic.phase(data(train: true, passengers: [101, 102], ci: nil), now: t0), .ci(done: 0, total: 0), "checks not registered yet")
    }

    func testRedCIWinsOverPendingChecks() {
        XCTAssertEqual(TrainLogic.phase(data(train: true, passengers: [101, 102], ci: TrainCI(done: 5, total: 9, failed: 1)), now: t0), .failed)
    }

    func testGreenCIMergesMembersOneByOneThenDeploys() {
        let green = TrainCI(done: 4, total: 4, failed: 0, finishedAt: t0.addingTimeInterval(-60))
        XCTAssertEqual(TrainLogic.phase(data(train: true, passengers: [101, 102], ci: green), now: t0), .merging(landed: 0, total: 2))
        XCTAssertEqual(TrainLogic.phase(data(train: true, passengers: [102], ci: green), now: t0), .merging(landed: 1, total: 2))
        XCTAssertEqual(TrainLogic.phase(data(train: true, passengers: [], ci: green), now: t0), .deploying, "every member merged, the train PR closes after the deploy")
    }

    func testMemberSentBackIsNotCountedAsMerged() {
        let green = TrainCI(done: 4, total: 4, failed: 0)
        XCTAssertEqual(TrainLogic.phase(data(train: true, passengers: [102], removed: [101], ci: green), now: t0), .merging(landed: 0, total: 2))
    }
}

final class TrainRowTests: LocalizedTestCase {
    func testRunningRowReadsLikeTheSpec() {
        let rows = TrainStatusBuilder.rows([runningDemo()], now: t0, prefs: Prefs())
        XCTAssertEqual(rows[0].text, "train-bot 開車中 · 列車 #120 · 跑 CI 6/9 · 3 支在等 · 1 支被退件 · 上次發版 \(TrainText.clock(t0.addingTimeInterval(-3 * 3600), now: t0))")
        XCTAssertEqual(rows[0].tone, .run)
        XCTAssertFalse(rows[0].stalled)
    }

    private func runningDemo() -> TrainData {
        var d = data(train: true, passengers: [102, 125, 126], removed: [101], ci: TrainCI(done: 6, total: 9, failed: 0), release: 3 * 3600, comment: 120)
        d.driver = "train-bot"; d.releaseIsDeploy = true
        d.repo = "acme/widget"
        return d
    }

    func testStalledRowSaysSoWithAgeAndDriver() {
        var d = data(passengers: [101], comment: 32 * 60, passengerAge: 40 * 60)
        d.driver = "train-bot"
        let row = TrainStatusBuilder.rows([d], now: t0, prefs: Prefs())[0]
        XCTAssertEqual(row.text, "整合器可能停了 · 最後活動 32 分鐘前 · 司機 train-bot")
        XCTAssertEqual(row.tone, .warn)
        XCTAssertTrue(row.stalled)
        var short = Prefs(); short.trainStallMinutes = 60
        XCTAssertFalse(TrainStatusBuilder.rows([d], now: t0, prefs: short)[0].stalled)
    }

    func testUnreadableRepoIsAGreyLineNotAnError() {
        var d = TrainData(repo: "initech/portal", fetchedAt: t0)
        d.readable = false
        let row = TrainStatusBuilder.rows([d], now: t0, prefs: Prefs())[0]
        XCTAssertTrue(row.unreadable)
        XCTAssertEqual(row.tone, .neutral)
        XCTAssertEqual(row.text, "無法讀取這個 repo 的合併列車（沒有權限）")
    }

    func testMembersShowWhichAreMerged() {
        let d = data(train: true, members: [101, 102], passengers: [102], ci: TrainCI(done: 3, total: 3, failed: 0))
        let row = TrainStatusBuilder.rows([d], now: t0, prefs: Prefs())[0]
        XCTAssertEqual(row.members.map(\.merged), [true, false])
        XCTAssertEqual(row.phase, .merging(landed: 1, total: 2))
    }

    func testLinesCarryTheAuthorAndOlderDataReadsAsNone() throws {
        var d = data(train: true, members: [101, 102], passengers: [102], removed: [103], ci: TrainCI(done: 3, total: 3, failed: 0))
        d.passengers[0].author = "alice"
        let row = TrainStatusBuilder.rows([d], now: t0, prefs: Prefs())[0]
        XCTAssertEqual(row.waiting.map(\.author), ["alice"])
        XCTAssertEqual(row.members.map(\.author), [nil, "alice"], "a merged member is no longer listed, so its author is unknown")
        XCTAssertEqual(row.removed.map(\.author), [nil])
        // a snapshot written before authors were recorded decodes, and unknown keys are ignored
        let old = #"{"number":7,"title":"t","url":"u","updatedAt":"2027-01-15T07:55:00Z","future":1}"#
        let iso = JSONDecoder()
        iso.dateDecodingStrategy = .iso8601
        XCTAssertNil(try iso.decode(TrainPassenger.self, from: Data(old.utf8)).author)
        let new = String(decoding: try JSONEncoder().encode(d.passengers[0]), as: UTF8.self)
        XCTAssertEqual(try JSONDecoder().decode(TrainPassenger.self, from: Data(new.utf8)).author, "alice")
    }

    func testNoDeployBranchSaysLastMerge() {
        var d = data(release: 3600)
        d.releaseIsDeploy = false
        XCTAssertTrue(TrainStatusBuilder.rows([d], now: t0, prefs: Prefs())[0].text.contains("上次合併"))
        d.releaseIsDeploy = true
        XCTAssertTrue(TrainStatusBuilder.rows([d], now: t0, prefs: Prefs())[0].text.contains("上次發版"))
    }

    func testDemoHasARunningAStalledAndAnUnreadableTrain() {
        let rows = Demo.trainStatus(now: t0)
        XCTAssertEqual(rows.map(\.stalled), [true, false, false], "sorted by repo: gadget, widget, portal")
        XCTAssertEqual(rows.map(\.unreadable), [false, false, true])
        XCTAssertEqual(rows[1].phase, .ci(done: 6, total: 9))
    }
}

final class TrainEnglishTests: LocalizedTestCase {
    override class var language: String { "en" }

    func testEnglishLines() {
        let rows = Demo.trainStatus(now: t0)
        XCTAssertTrue(rows[1].text.hasPrefix("train-bot driving · Train #120 · CI 6/9 · 3 waiting · 1 removed · Last release "), rows[1].text)
        XCTAssertEqual(rows[0].text, "Integrator may have stopped · Last activity 50 min ago · Driver train-bot")
        XCTAssertEqual(rows[2].text, "Can't read this repo's merge train (no access)")
    }
}

/// The GitHub side, with canned answers in the order TrainFetcher asks.
final class TrainFetchTests: LocalizedTestCase {
    func reply(_ status: Int, _ json: String) -> HTTPReply { HTTPReply(status: status, headers: [:], body: Data(json.utf8)) }
    let config = TrainConfig(repo: "Acme/Widget")

    func pull(_ n: Int, title: String, ref: String, repo: String = "Acme/Widget", labels: [String] = [], user: String = "dev", body: String = "", updated: String = "2027-01-15T07:50:00Z") -> String {
        let l = labels.map { #"{"name":"\#($0)"}"# }.joined(separator: ",")
        let b = body.replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\"", with: "\\\"")
        return #"{"number":\#(n),"title":"\#(title)","html_url":"https://github.com/Acme/Widget/pull/\#(n)","user":{"login":"\#(user)"},"updated_at":"\#(updated)","labels":[\#(l)],"body":"\#(b)","head":{"ref":"\#(ref)","sha":"sha\#(n)","repo":{"full_name":"\#(repo)"}}}"#
    }

    func fetch(_ replies: [HTTPReply], previous: TrainData? = nil, config: TrainConfig? = nil, integrators: Set<String> = []) -> (TrainData?, [String]) {
        let mock = MockTransport()
        mock.replies = replies
        let gh = GitHubClient(transport: mock, tokenSource: { "tok" })
        let out = try? TrainFetcher.fetch(client: gh, config: config ?? self.config, previous: previous, now: t0, integrators: integrators).get()
        return (out, mock.requests.map { $0.url?.absoluteString.replacingOccurrences(of: "https://api.github.com/", with: "") ?? "" })
    }

    func testReadsTrainPassengersCIReleaseAndDriver() throws {
        let meta = "Merge train\n- #101\n\n<!-- merge-train-meta\n{\"base\":\"main\",\"members\":[{\"number\":101,\"sha\":\"a\"},{\"number\":102,\"sha\":\"b\"}]}\n-->"
        let pulls = "[" + [
            pull(120, title: "train: #101 #102", ref: "train/20270115", labels: [], user: "bot", body: meta),
            pull(101, title: "feat: a", ref: "feat-a", labels: ["merge-train"]),
            pull(102, title: "feat: b", ref: "feat-b", labels: ["merge-train", "other"]),
            pull(103, title: "fix: c", ref: "fix-c", labels: ["train-failed"]),
            pull(104, title: "docs: d", ref: "docs-d"),
            pull(105, title: "train: lookalike", ref: "train/evil", repo: "mallory/Widget", user: "mallory"),
        ].joined(separator: ",") + "]"
        let checks = #"{"check_runs":[{"status":"completed","conclusion":"success","completed_at":"2027-01-15T07:40:00Z"},{"status":"in_progress","conclusion":null},{"status":"completed","conclusion":"skipped","completed_at":"2027-01-15T07:41:00Z"}]}"#
        let comments = #"[{"body":"ok thanks","created_at":"2027-01-15T07:59:00Z","user":{"login":"human"}},{"body":"🚂 Boarded merge train #120","created_at":"2027-01-15T07:30:00Z","user":{"login":"bot"}}]"#
        let branch = #"{"commit":{"commit":{"committer":{"date":"2027-01-14T14:20:00Z"}}}}"#
        let (d, urls) = fetch([reply(200, pulls), reply(200, checks), reply(200, comments), reply(200, branch)])
        let data = try XCTUnwrap(d)
        XCTAssertEqual(data.train?.number, 120)
        XCTAssertEqual(data.train?.members, [101, 102])
        XCTAssertEqual(data.driver, "bot")
        XCTAssertEqual(data.passengers.map(\.number), [101, 102])
        XCTAssertEqual(data.removed.map(\.number), [103])
        XCTAssertEqual(data.passengers.map(\.author), ["dev", "dev"], "the author is the PR's user.login")
        XCTAssertEqual(data.removed.map(\.author), ["dev"])
        XCTAssertEqual(data.ci, TrainCI(done: 2, total: 3, failed: 0, finishedAt: nil))
        XCTAssertEqual(data.lastComment, Date.parseISO("2027-01-15T07:30:00Z"), "the newest comment that starts with the train emoji")
        XCTAssertEqual(data.lastRelease, Date.parseISO("2027-01-14T14:20:00Z"))
        XCTAssertTrue(data.releaseIsDeploy)
        XCTAssertEqual(urls[0], "repos/Acme/Widget/pulls?state=open&base=main&per_page=100&page=1")
        XCTAssertEqual(urls[1], "repos/Acme/Widget/commits/sha120/check-runs?per_page=100")
        XCTAssertEqual(urls[3], "repos/Acme/Widget/branches/staging")
        XCTAssertEqual(urls.count, 4)
    }

    private func commented(by user: String, previous: TrainData? = nil, integrators: Set<String> = []) throws -> TrainData {
        let comments = #"[{"body":"🚂 Boarded merge train #1","created_at":"2027-01-15T07:59:00Z","user":{"login":"\#(user)"}}]"#
        let branch = #"{"commit":{"commit":{"committer":{"date":"2027-01-14T14:20:00Z"}}}}"#
        let (d, _) = fetch([reply(200, "[" + pull(101, title: "a", ref: "a", labels: ["merge-train"]) + "]"), reply(200, comments), reply(200, branch)],
                           previous: previous, integrators: integrators)
        return try XCTUnwrap(d)
    }

    func testAStrangersTrainCommentNamesNoDriverAndIsNoActivity() throws {
        var before = TrainData(repo: "Acme/Widget", fetchedAt: t0)
        before.commentAuthor = "mallory"
        before.driver = "mallory"
        let data = try commented(by: "mallory", previous: before)
        XCTAssertNil(data.driver)
        XCTAssertNil(data.commentAuthor)
        XCTAssertNil(data.lastComment)
        XCTAssertEqual(TrainLogic.lastActivity(data), Date.parseISO("2027-01-15T07:50:00Z"), "the waiting PR and the release still count")
    }

    func testAnIntegratorsCommentNamesTheDriver() throws {
        let data = try commented(by: "Train-Bot", integrators: ["train-bot"])
        XCTAssertEqual(data.driver, "Train-Bot")
        XCTAssertEqual(data.lastComment, Date.parseISO("2027-01-15T07:59:00Z"))
    }

    func testTheAuthorOfTheTrainThatJustClosedStaysTheDriver() throws {
        var before = TrainData(repo: "Acme/Widget", fetchedAt: t0)
        before.train = TrainPRInfo(number: 9, title: "train: 9", url: "u", author: "train-bot", headSha: "s", updatedAt: nil, members: [])
        let data = try commented(by: "train-bot", previous: before)
        XCTAssertEqual(data.driver, "train-bot")
        XCTAssertEqual(data.lastComment, Date.parseISO("2027-01-15T07:59:00Z"))
    }

    func testNoDeployBranchUsesTheLatestClosedTrainPR() throws {
        let closed = "[" + [pull(110, title: "fix", ref: "fix"), pull(118, title: "train: #90", ref: "train/1", user: "bot").replacingOccurrences(of: #""updated_at""#, with: #""closed_at":"2027-01-15T06:00:00Z","updated_at""#)].joined(separator: ",") + "]"
        let noDeploy = TrainConfig(repo: "Acme/Widget", deployBranch: nil)
        let (d, urls) = fetch([reply(200, "[" + pull(101, title: "a", ref: "a", labels: ["merge-train"]) + "]"), reply(200, "[]"), reply(200, closed)], config: noDeploy)
        let data = try XCTUnwrap(d)
        XCTAssertEqual(data.lastRelease, Date.parseISO("2027-01-15T06:00:00Z"))
        XCTAssertFalse(data.releaseIsDeploy)
        XCTAssertEqual(data.driver, "bot", "without a train PR the driver is the author of the last train")
        XCTAssertTrue(urls[2].contains("state=closed"))
    }

    func testAMissingDeployBranchFallsBackToClosedTrains() throws {
        let (d, urls) = fetch([reply(200, "[]"), reply(404, "{}"), reply(200, "[]")])
        XCTAssertNotNil(d)
        XCTAssertEqual(urls.count, 3)
        XCTAssertTrue(urls[1].contains("branches/staging") && urls[2].contains("state=closed"))
    }

    func testNoAccessIsAnUnreadableRowNotAnError() throws {
        let (d, _) = fetch([reply(404, "{}")])
        XCTAssertEqual(d?.readable, false)
        XCTAssertEqual(fetch([reply(403, "{}")]).0?.readable, false)
    }

    func testOtherFailuresKeepWhatWasKnown() {
        XCTAssertNil(fetch([reply(500, "{}")]).0, "a server error is a failure for the engine to ignore, not a row")
    }

    func testIdleRepoAsksOnlyForPullsAndDeployBranch() {
        let (_, urls) = fetch([reply(200, "[]"), reply(200, #"{"commit":{"commit":{"committer":{"date":"2027-01-14T14:20:00Z"}}}}"#)])
        XCTAssertEqual(urls.count, 2, "no train and nobody waiting: no check or comment lookups")
    }

    func testPollingPace() {
        XCTAssertTrue(TrainFetcher.due(nil, asked: nil, now: t0))
        let quiet = data()
        XCTAssertFalse(TrainFetcher.due(quiet, asked: t0.addingTimeInterval(-60), now: t0), "nothing going on: every 5 minutes")
        XCTAssertTrue(TrainFetcher.due(quiet, asked: t0.addingTimeInterval(-300), now: t0))
        let busy = data(passengers: [101])
        XCTAssertTrue(TrainFetcher.due(busy, asked: t0.addingTimeInterval(-60), now: t0), "someone waits: every minute")
        XCTAssertFalse(TrainFetcher.due(busy, asked: t0.addingTimeInterval(-30), now: t0))
    }

    func testConfigReadsBaseBranchPrefixAndDeploy() throws {
        let c = try XCTUnwrap(TrainConfig.parse(Data(#"{"base":"develop","trainBranchPrefix":"tr/","deploy":{"branch":"prod"}}"#.utf8), repo: "a/b"))
        XCTAssertEqual([c.base, c.trainBranchPrefix, c.deployBranch ?? ""], ["develop", "tr/", "prod"])
        XCTAssertNil(try XCTUnwrap(TrainConfig.parse(Data(#"{"deploy":null}"#.utf8), repo: "a/b")).deployBranch)
        XCTAssertEqual(try XCTUnwrap(TrainConfig.parse(Data("{}".utf8), repo: "a/b")).deployBranch, "staging")
        let old = try JSONDecoder().decode(TrainConfig.self, from: Data(#"{"repo":"a/b","memberLabel":"x","failedLabel":"y","trainTitlePrefix":"t:"}"#.utf8))
        XCTAssertEqual([old.base, old.trainBranchPrefix, old.deployBranch ?? ""], ["main", "train/", "staging"], "hand-added repos saved by 0.4 still load")
    }
}
