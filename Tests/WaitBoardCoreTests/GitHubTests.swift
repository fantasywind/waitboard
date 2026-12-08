import XCTest
@testable import WaitBoardCore

final class GitHubTests: LocalizedTestCase {
    func reply(_ status: Int, _ json: String, headers: [String: String] = [:]) -> HTTPReply {
        HTTPReply(status: status, headers: headers, body: Data(json.utf8))
    }

    func testETagReturnsCachedBodyOn304AndIsNotCounted() throws {
        let mock = MockTransport()
        mock.replies = [reply(200, #"{"a":1}"#, headers: ["etag": "W/\"1\""]), reply(304, "")]
        let gh = GitHubClient(transport: mock, tokenSource: { "tok" })
        let first = try gh.rest("repos/a/b/actions/runs")
        XCTAssertFalse(first.notModified)
        let second = try gh.rest("repos/a/b/actions/runs")
        XCTAssertTrue(second.notModified)
        XCTAssertEqual((second.json as? [String: Int])?["a"], 1)
        XCTAssertEqual(mock.requests[1].value(forHTTPHeaderField: "If-None-Match"), "W/\"1\"")
        XCTAssertEqual(gh.usage.hourly().restCalls, 1, "a 304 does not count against quota")
    }

    func testGraphQLRecordsCostAndRateHeaders() throws {
        let mock = MockTransport()
        mock.replies = [reply(200, #"{"data":{"rateLimit":{"cost":3,"remaining":4990}}}"#,
                              headers: ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "4990", "x-ratelimit-resource": "graphql", "x-ratelimit-reset": "1800003600"])]
        let gh = GitHubClient(transport: mock, tokenSource: { "tok" })
        _ = try gh.graphql("query { x }")
        XCTAssertEqual(gh.usage.hourly().graphqlPoints, 3)
        XCTAssertEqual(gh.graphqlRate?.remaining, 4990)
        XCTAssertEqual(gh.rateFraction ?? 0, 0.998, accuracy: 0.001)
    }

    func testTapeNumbersAnswersInTheOrderTheQuotaWasTaken() throws {
        let mock = MockTransport()
        let h = { (n: Int) in ["x-ratelimit-limit": "5000", "x-ratelimit-remaining": "\(n)", "x-ratelimit-reset": "1800003600"] }
        mock.replies = [reply(200, "{}", headers: h(4990)), reply(404, "{}", headers: h(4989)), reply(200, #"{"data":{}}"#, headers: h(4988).merging(["x-ratelimit-resource": "graphql"]) { $1 })]
        let gh = GitHubClient(transport: mock, tokenSource: { "tok" })
        var tape: [TapeEntry] = []
        gh.tape = { tape.append($0) }
        _ = try gh.rest("repos/a/b/x")
        _ = try? gh.rest("repos/a/b/y")
        _ = try gh.graphql("query { x }")
        XCTAssertEqual(tape.map(\.seq), [1, 2, 3])
        XCTAssertEqual(gh.restRate?.remaining, 4989)
    }

    func testNoTokenMeansNotLoggedIn() {
        let gh = GitHubClient(transport: MockTransport(), tokenSource: { nil })
        XCTAssertThrowsError(try gh.graphql("query { x }")) { XCTAssertEqual($0 as? GitHubFailure, .notLoggedIn) }
    }

    func testUnauthorizedRefreshesTokenOnce() throws {
        let mock = MockTransport()
        mock.replies = [reply(401, "{}"), reply(200, #"{"data":{}}"#)]
        var calls = 0
        let gh = GitHubClient(transport: mock, tokenSource: { calls += 1; return "tok\(calls)" })
        _ = try gh.graphql("query { x }")
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(mock.requests[1].value(forHTTPHeaderField: "Authorization"), "bearer tok2")
    }

    func testRateLimitedAndForbidden() {
        let mock = MockTransport()
        mock.replies = [reply(403, "{}", headers: ["x-ratelimit-remaining": "0", "x-ratelimit-reset": "1800003600"]), reply(403, "{}")]
        let gh = GitHubClient(transport: mock, tokenSource: { "t" })
        XCTAssertThrowsError(try gh.rest("a")) {
            XCTAssertEqual($0 as? GitHubFailure, .rateLimited(resetAt: Date(timeIntervalSince1970: 1_800_003_600)))
        }
        XCTAssertThrowsError(try gh.rest("b")) { XCTAssertEqual($0 as? GitHubFailure, .forbidden) }
    }

    // MARK: polling policy

    func testPollIntervals() {
        XCTAssertEqual(PollPolicy.interval(active: true, rateFraction: 0.9, usedThisHour: 0), 15)
        XCTAssertEqual(PollPolicy.interval(active: false, rateFraction: 0.9, usedThisHour: 0), 60)
        XCTAssertEqual(PollPolicy.interval(active: true, rateFraction: 0.10, usedThisHour: 0), 300, "10% left slows everything to 5 minutes")
        XCTAssertEqual(PollPolicy.interval(active: true, rateFraction: 0.5, usedThisHour: 700), 300, "own budget of 700/hour exceeded")
        XCTAssertEqual(PollPolicy.interval(active: true, rateFraction: nil, usedThisHour: 0, activeSeconds: 30, idleSeconds: 120), 30)
    }

    func testHourlyBudgetStaysUnderTarget() {
        // spec: GraphQL every 15 s while active = 240/h; REST per repo 60 s with 304s free; fully active worst case with 3 repos
        let graphql = 3600 / 15
        let rest = 3 * (3600 / 60) * 2
        XCTAssertLessThan(graphql + rest, 700)
    }

    // MARK: check query

    func testBuildQueryEscapesAndAliases() {
        let q = CheckQuery.build([.pr(repoA, 5), .branch(repoA, "feat/\"x\"")])
        XCTAssertTrue(q.contains("t0: repository(owner: \"Acme\", name: \"Widget\") { pullRequest(number: 5)"))
        XCTAssertTrue(q.contains("t1:"))
        XCTAssertTrue(q.contains("refs/heads/feat/\\\"x\\\""))
        XCTAssertTrue(q.contains("rateLimit"))
    }

    func testParseSnapshot() throws {
        let json = """
        {"t0":{"pullRequest":{"title":"T","url":"https://github.com/Acme/Widget/pull/5","state":"OPEN","isDraft":false,"headRefName":"feat",
          "labels":{"nodes":[{"name":"merge-train"}]},
          "comments":{"nodes":[{"body":"🚂 hi","createdAt":"2026-12-02T10:00:00Z"}]},
          "commits":{"nodes":[{"commit":{"oid":"abc","messageHeadline":"m","committedDate":"2026-12-02T09:00:00Z",
            "statusCheckRollup":{"state":"PENDING","contexts":{"nodes":[
              {"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-02T09:01:00Z","completedAt":"2026-12-02T09:04:08Z","detailsUrl":"u","checkSuite":{"workflowRun":{"url":"r","workflow":{"name":"CI"}}}},
              {"__typename":"CheckRun","name":"test","status":"QUEUED","conclusion":null,"startedAt":null,"completedAt":null},
              {"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"TIMED_OUT"},
              {"__typename":"StatusContext","context":"ext","state":"PENDING"}]}}}}]}}},
         "t1":{"ref":null}}
        """
        let data = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        let out = CheckQuery.parse(data, targets: [.pr(repoA, 5), .branch(repoA, "gone")], now: t0)
        XCTAssertEqual(out.count, 1, "a deleted branch yields no snapshot")
        let s = try XCTUnwrap(out[.pr(repoA, 5)])
        XCTAssertEqual(s.labels, ["merge-train"])
        XCTAssertEqual(s.comments.first?.body, "🚂 hi")
        XCTAssertEqual(s.checks.map(\.status), [.pass, .queue, .fail, .run])
        XCTAssertEqual(s.checks[0].duration, 188)
        XCTAssertEqual(s.checks[0].workflow, "CI")
        XCTAssertEqual(s.failed.map(\.name), ["e2e"])
        XCTAssertEqual(s.unfinished.count, 2)
    }

    func testConclusionMapping() {
        XCTAssertEqual(CheckQuery.mapRun(status: "COMPLETED", conclusion: "SKIPPED"), .pass)
        XCTAssertEqual(CheckQuery.mapRun(status: "COMPLETED", conclusion: "CANCELLED"), .cancelled)
        XCTAssertEqual(CheckQuery.mapRun(status: "COMPLETED", conclusion: "FAILURE"), .fail)
        XCTAssertEqual(CheckQuery.mapRun(status: "WAITING", conclusion: nil), .queue)
        XCTAssertEqual(CheckQuery.mapRun(status: "IN_PROGRESS", conclusion: nil), .run)
    }
}
