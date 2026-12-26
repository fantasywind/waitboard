import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import WaitBoardCore
@testable import WaitBoardHost

/// A fake GitHub keyed by method and path; nothing here reaches the network.
private final class FakeActions: HTTPTransport {
    var routes: [String: HTTPReply] = [:]
    private(set) var requests: [URLRequest] = []
    func on(_ key: String, _ status: Int, _ body: String = "{}", headers: [String: String] = [:]) {
        routes[key] = HTTPReply(status: status, headers: headers, body: Data(body.utf8))
    }
    func send(_ request: URLRequest) throws -> HTTPReply {
        requests.append(request)
        let url = request.url!
        let key = "\(request.httpMethod ?? "GET") \(url.host == "api.github.com" ? url.path : url.absoluteString)"
        return routes[key] ?? HTTPReply(status: 404, headers: [:], body: Data(#"{"message":"Not Found"}"#.utf8))
    }
    var posts: [String] { requests.filter { $0.httpMethod == "POST" }.map { $0.url!.path } }
}

final class RunActionsTests: XCTestCase {
    private let base = "/repos/Acme/Widget/actions"
    private let sha = "abc1234def5678abc1234def5678abc1234def56"
    private var fake = FakeActions()
    private var dir = ""
    private var output: [String] = []
    private var errors: [String] = []
    private var woke = 0

    override func setUp() {
        super.setUp()
        fake = FakeActions(); output = []; errors = []; woke = 0
        dir = NSTemporaryDirectory() + "wb-run-" + UUID().uuidString
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir); super.tearDown() }

    private func run(_ command: String, _ args: [String]) -> Int32 {
        let fake = self.fake
        return RunCLI.main(command, args, client: { GitHubClient(transport: fake, tokenSource: { "test-token" }) }, gitRepo: { nil },
                           summaryPath: dir + "/board-summary.json", directory: dir + "/run-requests", notify: { self.woke += 1 },
                           out: { self.output.append($0) }, err: { self.errors.append($0) })
    }

    private func givenRun(status: String = "completed", conclusion: String? = "failure") {
        fake.on("GET \(base)/runs/9", 200, runJSON(9, sha: sha, status: status, conclusion: conclusion))
    }

    private func json() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(output.last).utf8)) as? [String: Any])
    }

    private func code() throws -> String? { (try json()["error"] as? [String: Any])?["code"] as? String }

    func testRerunDefaultsToTheFailedJobsAndMarksTheRowSeen() throws {
        givenRun()
        fake.on("POST \(base)/runs/9/rerun-failed-jobs", 201)
        let summary = BoardSummary(updatedAt: t0, failures: [
            .init(key: "Acme/Widget#7:\(sha)", title: "a", detail: "d"), .init(key: "Acme/Widget#8:other", title: "b", detail: "d"),
            .init(key: "Acme/Other#7:\(sha)", title: "c", detail: "d")])
        try summary.write(path: dir + "/board-summary.json")
        XCTAssertEqual(run("rerun", ["9", "--repo", "Acme/Widget", "--json"]), 0)
        XCTAssertEqual(fake.posts, ["\(base)/runs/9/rerun-failed-jobs"])
        XCTAssertEqual(try json()["mode"] as? String, "failed")
        XCTAssertEqual(try json()["acknowledged"] as? [String], ["Acme/Widget#7:\(sha)"])
        XCTAssertEqual(woke, 1)
        XCTAssertEqual(RunCLI.pending(directory: dir + "/run-requests"),
                       [RunChangedRequest(repo: "Acme/Widget", runID: 9, failureKeys: ["Acme/Widget#7:\(sha)"])])
    }

    func testRerunAllAndOneJob() {
        givenRun()
        fake.on("POST \(base)/runs/9/rerun", 201)
        fake.on("GET \(base)/jobs/55", 200, #"{"id":55,"run_id":9}"#)
        fake.on("POST \(base)/jobs/55/rerun", 201)
        XCTAssertEqual(run("rerun", ["9", "--repo", "Acme/Widget", "--all"]), 0)
        XCTAssertEqual(run("rerun", ["9", "--repo", "Acme/Widget", "--job", "55"]), 0)
        XCTAssertEqual(fake.posts, ["\(base)/runs/9/rerun", "\(base)/jobs/55/rerun"])
    }

    func testAJobOfAnotherRunIsNotRerun() throws {
        givenRun()
        fake.on("GET \(base)/jobs/55", 200, #"{"id":55,"run_id":10}"#)
        XCTAssertEqual(run("rerun", ["9", "--repo", "Acme/Widget", "--job", "55", "--json"]), 1)
        XCTAssertEqual(try code(), "not_found")
        XCTAssertEqual(fake.posts, [])
    }

    func testStateIsCheckedBeforeAnythingIsPosted() throws {
        givenRun(status: "in_progress", conclusion: nil)
        XCTAssertEqual(run("rerun", ["9", "--repo", "Acme/Widget", "--json"]), 1)
        XCTAssertEqual(try code(), "already_running")
        givenRun(conclusion: "success")
        XCTAssertEqual(run("rerun", ["9", "--repo", "Acme/Widget", "--json"]), 1)
        XCTAssertEqual(try code(), "no_failed_jobs")
        XCTAssertEqual(run("cancel", ["9", "--repo", "Acme/Widget", "--json"]), 1)
        XCTAssertEqual(try code(), "not_running")
        XCTAssertEqual(fake.posts, [])
        XCTAssertEqual(woke, 0)
    }

    func testRefusalsHaveFixedCodes() throws {
        givenRun()
        let cases: [(Int, String, String)] = [
            (403, "Resource not accessible by personal access token", "permission_denied"), (403, "Must have admin rights to Repository.", "permission_denied"),
            (403, "This workflow is already running", "already_running"), (403, "API rate limit exceeded", "rate_limited"),
            (403, "Unable to re-run this workflow run because it was created over a month ago", "run_expired"),
            (422, "Validation Failed", "not_rerunnable"), (500, "boom", "api_error")]
        for (status, message, expected) in cases {
            fake.on("POST \(base)/runs/9/rerun-failed-jobs", status, "{\"message\":\"\(message)\"}")
            XCTAssertEqual(run("rerun", ["9", "--repo", "Acme/Widget", "--json"]), 1)
            XCTAssertEqual(try code(), expected, message)
        }
        XCTAssertEqual(run("rerun", ["10", "--repo", "Acme/Widget", "--json"]), 1)
        XCTAssertEqual(try code(), "not_found")
    }

    func testCancel() throws {
        givenRun(status: "in_progress", conclusion: nil)
        fake.on("POST \(base)/runs/9/cancel", 202)
        XCTAssertEqual(run("cancel", ["9", "--repo", "Acme/Widget", "--json"]), 0)
        XCTAssertEqual(fake.posts, ["\(base)/runs/9/cancel"])
        XCTAssertEqual(try json()["acknowledged"] as? [String], [])
        XCTAssertEqual(woke, 1)
    }

    func testDryRunAndUsageMakeNoRequest() throws {
        XCTAssertEqual(run("rerun", ["9", "--repo", "Acme/Widget", "--dry-run"]), 0)
        XCTAssertEqual(output, ["GET /repos/Acme/Widget/actions/runs/9", "POST /repos/Acme/Widget/actions/runs/9/rerun-failed-jobs"])
        XCTAssertEqual(run("rerun", ["9", "--repo", "Acme/Widget", "--all", "--job", "1"]), 2)
        XCTAssertEqual(run("cancel", ["9", "--repo", "Acme/Widget", "--all"]), 2)
        XCTAssertEqual(run("failure", ["nine", "--repo", "Acme/Widget", "--json"]), 2)
        XCTAssertEqual(try code(), "usage")
        XCTAssertEqual(run("rerun", ["9"]), 2)
        XCTAssertEqual(fake.requests.count, 0)
    }

    func testFailureSummaryFollowsTheLogRedirectWithoutTheToken() throws {
        givenRun()
        fake.on("GET \(base)/runs/9/jobs", 200, #"""
        {"total_count":2,"jobs":[{"id":1,"name":"lint","conclusion":"success"},
         {"id":2,"name":"test","conclusion":"failure","html_url":"https://github.com/Acme/Widget/actions/runs/9/job/2",
          "steps":[{"number":1,"name":"setup","conclusion":"success"},{"number":2,"name":"unit","conclusion":"failure"}]}]}
        """#)
        fake.on("GET \(base)/jobs/2/logs", 302, "", headers: ["location": "https://logs.example.test/2?sig=abc"])
        let log = (1...100).map { "2026-01-05T08:00:00.1234567Z \u{1B}[31mline \($0)\u{1B}[0m" }.joined(separator: "\r\n")
            + "\r\n2026-01-05T08:00:01Z ##[error]Process completed with exit code 1.\r\n" + (1...30).map { "cleanup \($0)" }.joined(separator: "\n")
        fake.on("GET https://logs.example.test/2?sig=abc", 200, log)
        XCTAssertEqual(run("failure", ["9", "--repo", "Acme/Widget", "--json"]), 0)
        let jobs = try XCTUnwrap(json()["jobs"] as? [[String: Any]])
        XCTAssertEqual(jobs.map { $0["name"] as? String }, ["test"])
        XCTAssertEqual((jobs[0]["failedSteps"] as? [[String: Any]])?.map { $0["name"] as? String }, ["unit"])
        let lines = try XCTUnwrap(jobs[0]["log"] as? [String])
        XCTAssertEqual(lines.count, 60)
        XCTAssertEqual(lines.first, "line 44")
        XCTAssertEqual(lines.suffix(3), ["##[error]Process completed with exit code 1.", "cleanup 1", "cleanup 2"])
        XCTAssertNil(fake.requests.last?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(fake.posts, [])
    }

    func testAnExpiredLogStillGivesTheSteps() throws {
        givenRun()
        fake.on("GET \(base)/runs/9/jobs", 200, #"{"total_count":1,"jobs":[{"id":2,"name":"test","conclusion":"failure"}]}"#)
        fake.on("GET \(base)/jobs/2/logs", 410)
        XCTAssertEqual(run("failure", ["9", "--repo", "Acme/Widget", "--json"]), 0)
        let jobs = try XCTUnwrap(json()["jobs"] as? [[String: Any]])
        XCTAssertEqual(jobs[0]["logError"] as? String, "log_unavailable")
        XCTAssertTrue(jobs[0]["log"] is NSNull)
    }

    func testSecretsAreRedacted() {
        let secrets = ["ghp_abcdefghijklmnopqrstuvwxyz0123456789", "github_pat_11ABCDEFG0abcdefghij_klmnop", "AKIAABCDEFGHIJKLMNOP",
                       "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.c2lnbmF0dXJlLXZhbHVl", "hunter2hunter2"]
        let lines = ["token is \(secrets[0])", "use \(secrets[1])", "aws \(secrets[2])", "jwt \(secrets[3])", "DB_PASSWORD=\(secrets[4])",
                     "\"api_key\": \"\(secrets[4])\"", "postgres://admin:\(secrets[4])@db.local/x", "Authorization: Bearer abc123def456ghi789",
                     "curl --token \(secrets[4])"]
        for l in lines {
            let out = LogExcerpt.line(l)
            XCTAssertTrue(out.contains("[redacted]"), out)
            XCTAssertFalse((secrets + ["abc123def456ghi789"]).contains { out.contains($0) }, out)
        }
        XCTAssertEqual(LogExcerpt.line("Expected 3 tokens but the token count was 4"), "Expected 3 tokens but the token count was 4")
        XCTAssertEqual(LogExcerpt.tail("-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA\nabc\n-----END RSA PRIVATE KEY-----\nok", limit: 3),
                       ["[redacted]", "[redacted]", "ok"])
    }

    func testAnAuthorizationHeaderIsRedactedWhateverItsValue() {
        let cases = ["Authorization: Bearer abc": "Authorization: Bearer [redacted]",
                     "authorization: basic hunter": "authorization: basic [redacted]",
                     "-H 'Authorization: token abcdefghijklmnop' https://api.github.com": "-H 'Authorization: token [redacted]",
                     "{\"Authorization\": \"x1\"}": "{\"Authorization\": \"[redacted]\"}",
                     "{\\\"Authorization\\\":\\\"Bearer xy\\\"}": "{\\\"Authorization\\\":\\\"Bearer [redacted]\\\"}",
                     "'Authorization' => 'ab'": "'Authorization' => '[redacted]'",
                     "Proxy-Authorization=Digest username=\"a\"": "Proxy-Authorization=[redacted]",
                     "Authorization: ApiKey abc def": "Authorization: [redacted]",
                     "AUTHORIZATION: basic ***": "AUTHORIZATION: basic ***"]
        for (line, expected) in cases { XCTAssertEqual(LogExcerpt.line(line), expected, line) }
        // without the header name a short word after `token` or `basic` is ordinary text
        for plain in ["the token expired yesterday", "a basic understanding", "bearer abc"] { XCTAssertEqual(LogExcerpt.line(plain), plain) }
    }

    func testNoPartOfAnAuthorizationValueSurvivesItsQuotes() {
        let lines = [
            #"Authorization: Token token="s3cr""#,
            #"Authorization: ApiKey api_key="s3cr""#,
            #"Authorization: Digest username="alice", realm="r3alm", nonce="n0nce", uri="/x", response="s3cr""#,
            #"curl -H "Authorization: Token token=\"s3cr\"" https://api.github.com"#,
            #"curl -H 'Authorization: Token token="s3cr"' https://api.github.com"#,
            #"{"Authorization": "Token token=\"s3cr\"", "Accept": "json"}"#,
            #"{\"Authorization\":\"Token token=\\\"s3cr\\\"\"}"#,
            #"'Authorization' => 'Digest response="s3cr"'"#,
            #"headers["Authorization"] = "s3cr""#,
            #"Authorization: "Token token=\"s3cr\""#,
            #"Authorization: "Token token="s3cr"#,
            #"Authorization: 'unclosed s3cr"#,
            #"Authorization: "a" then Authorization: Token k="s3cr""#,
        ]
        for line in lines {
            let out = LogExcerpt.line(line)
            XCTAssertTrue(out.contains("[redacted]"), out)
            for secret in ["s3cr", "alice", "r3alm", "n0nce"] { XCTAssertFalse(out.contains(secret), "\(line) -> \(out)") }
        }
        // a quoted value ends at its own quote: what follows is kept
        XCTAssertEqual(LogExcerpt.line(#"{"Authorization": "Token token=\"s3cr\"", "Accept": "json"}"#), #"{"Authorization": "Token [redacted]", "Accept": "json"}"#)
        XCTAssertEqual(LogExcerpt.tail("Authorization: Digest nonce=\"s3cr\nnext line \"kept\"\n\"Authorization\": \"s3cr\nand this one", limit: 4),
                       ["Authorization: [redacted]", "next line \"kept\"", "\"Authorization\": \"[redacted]", "and this one"])
    }

    func testTerminalTextDropsEscapesAndControlsAndKeepsOneLine() {
        let cases = ["a\u{1B}[31mred\u{1B}[0m": "ared", "a\u{9B}2Jb": "ab", "a\u{1B}]0;title\u{07}b": "ab", "a\u{1B}]8;;https://x\u{1B}\\b": "ab",
                     "a\u{9D}0;t\u{9C}b": "ab", "a\u{1B}]unterminated": "aunterminated", "a\u{1B}cb": "ab", "a\r\nb\nc\rd\te\u{85}f\u{2028}g": "a b c d e f g",
                     "a\u{00}\u{08}\u{7F}\u{80}\u{9F}b": "ab", "中文 é · ok": "中文 é · ok"]
        for (raw, expected) in cases { XCTAssertEqual(TerminalText.clean(raw), expected, raw.debugDescription) }
    }

    func testTextFromGitHubIsCleanedForTheTerminalOnly() throws {
        let evil = "x\u{1B}]0;owned\u{07}\ny\u{9B}2J"
        var run = waitRun(9, status: "completed", conclusion: evil)
        run.workflow = evil; run.branch = evil; run.url = evil
        let job = FailureSummary.Job(id: 1, name: evil, conclusion: evil, url: evil, failedSteps: [.init(number: 1, name: evil, conclusion: evil)], log: [evil], logError: nil)
        let summary = FailureSummary(run: run, attempt: 1, jobs: [job], omittedJobs: 0)
        let text = RunCLI.describe(summary, repo: "Acme/Widget")
        XCTAssertFalse(text.unicodeScalars.contains { $0 != "\n" && ($0.value < 0x20 || (0x7F...0x9F).contains($0.value)) }, text.debugDescription)
        XCTAssertFalse(text.contains("owned"))
        XCTAssertTrue(text.contains("== job x y [1] x y"), text)
        XCTAssertEqual(RunCLI.failureJSON(summary, repo: "Acme/Widget")["workflow"] as? String, evil, "JSON keeps the content")
    }

    func testAForgottenRunLeavesStateJson() {
        let tracker = RunTracker()
        tracker.runs[9] = waitRun(9, status: "completed", conclusion: "failure")
        tracker.failedJobs[9] = ["test"]
        tracker.listedAt["acme/widget"] = t0
        tracker.forget(run: 9, repo: "Acme/Widget")
        XCTAssertTrue(tracker.runEntries(now: t0).isEmpty)
        XCTAssertNil(tracker.listedAt["acme/widget"])
        XCTAssertNil(tracker.failedJobs[9])
    }

    func testAnAnsweredFailureCountsAsNewAgainOnceTheRowRecovered() {
        let engine = Engine(client: GitHubClient(transport: fake, tokenSource: { "t" }), history: History(path: dir + "/h.sqlite"))
        let key = "Acme/Widget#7:abc1234def"
        engine.runChanged(RunChangedRequest(repo: "Acme/Widget", runID: 9, failureKeys: [key]))
        engine.snapshots[.pr(repoA, 7)] = snapshot(pr: 7, checks: [check("test", .fail)])
        engine.releaseRerunKeys()
        XCTAssertEqual(engine.seenFailures, [key])
        engine.snapshots[.pr(repoA, 7)] = snapshot(pr: 7, checks: [check("test", .run)])
        engine.releaseRerunKeys()
        XCTAssertEqual(engine.seenFailures, [])
    }
}
