import XCTest
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
@testable import WaitBoardCore
@testable import WaitBoardHost

final class UsageTests: XCTestCase {
    var path = ""

    override func setUp() {
        super.setUp()
        path = NSTemporaryDirectory() + "waitboard-usage-\(UUID().uuidString).sqlite"
    }
    override func tearDown() {
        try? FileManager.default.removeItem(atPath: path)
        super.tearDown()
    }

    func testMeterSurvivesARestart() {
        do {
            let m = UsageMeter(history: History(path: path), now: t0)
            m.recordREST(at: t0.addingTimeInterval(-600))
            m.recordREST(at: t0.addingTimeInterval(-300))
            m.recordGraphQL(points: 7, at: t0.addingTimeInterval(-100))
            XCTAssertEqual(m.hourly(now: t0).restCalls, 2)
        }
        let again = UsageMeter(history: History(path: path), now: t0.addingTimeInterval(60))
        let u = again.hourly(now: t0.addingTimeInterval(60))
        XCTAssertEqual(u.restCalls, 2, "a restart does not hand out a fresh hour")
        XCTAssertEqual(u.graphqlPoints, 7)
    }

    func testOnlyTheLastHourCountsButTwoHoursAreKept() {
        let h = History(path: path)
        h.recordUsage(kind: .rest, points: 1, at: t0.addingTimeInterval(-5400))   // 90 min ago
        h.recordUsage(kind: .rest, points: 1, at: t0.addingTimeInterval(-1800))
        h.recordUsage(kind: .rest, points: 1, at: t0.addingTimeInterval(-8000))   // beyond two hours
        let m = UsageMeter(history: h, now: t0)
        XCTAssertEqual(m.hourly(now: t0).restCalls, 1)
        XCTAssertEqual(h.usageEvents(since: t0.addingTimeInterval(-UsageMeter.retention)).count, 2)
        h.purge(olderThanDays: 7, now: t0)
        XCTAssertEqual(h.usageEvents(since: .distantPast).count, 2, "the two hour old row is purged")
    }

    /// Shadow mode seeds the JS engine's series from `seedRows`; without the usage rows its `usedThisHour` starts at zero while the Swift meter carries the spend.
    func testSeedRowsCarryTheUsageEvents() {
        let h = History(path: path)
        h.recordUsage(kind: .graphql, points: 5, category: "prGraphql", at: t0.addingTimeInterval(-60))
        h.recordUsage(kind: .rest, points: 0, category: "runs-list", at: t0.addingTimeInterval(-30))
        let rows = h.seedRows(since: t0.addingTimeInterval(-7200)).filter { $0.table == "usage" }
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.contains { $0.key == "prGraphql" && $0.data.contains("\"points\":5") && $0.data.contains("\"graphql\"") })
    }

    func testClearingHistoryKeepsUsage() {
        let h = History(path: path)
        h.recordUsage(kind: .graphql, points: 4, at: t0)
        h.clearAll()
        XCTAssertEqual(h.usageEvents(since: .distantPast).count, 1)
    }

    func testClientRecordsIntoTheStore() throws {
        let h = History(path: path)
        let mock = MockTransport()
        mock.replies = [HTTPReply(status: 200, headers: [:], body: Data(#"{"a":1}"#.utf8))]
        let gh = GitHubClient(transport: mock, tokenSource: { "t" }, usage: UsageMeter(history: h))
        _ = try gh.rest("repos/a/b")
        XCTAssertEqual(h.usageEvents(since: .distantPast).map(\.kind), [.rest])
    }

    func testSpendIsSplitByCategoryAndA304IsNotCharged() throws {
        let h = History(path: path)
        let mock = MockTransport()
        let json = Data(#"{"a":1}"#.utf8)
        mock.replies = [HTTPReply(status: 200, headers: ["etag": "\"x\""], body: json), HTTPReply(status: 304, headers: [:], body: Data()),
                        HTTPReply(status: 200, headers: [:], body: json)]
        let meter = UsageMeter(history: h)
        let gh = GitHubClient(transport: mock, tokenSource: { "t" }, usage: meter)
        _ = try gh.rest("repos/a/b/actions/runs", category: .runsList)
        let again = try gh.rest("repos/a/b/actions/runs", category: .runsList)
        _ = try gh.rest("repos/a/b/actions/runs/1/jobs", category: .jobs)
        XCTAssertTrue(again.notModified)
        XCTAssertEqual(meter.hourly().restCalls, 2, "the 304 does not count toward the 650 limit")
        let rows = h.usageByCategory(from: .distantPast, to: .distantFuture)
        XCTAssertEqual(rows.first { $0.category == "runs-list" }.map { [$0.rest, $0.cached] }, [1, 1])
        XCTAssertEqual(rows.first { $0.category == "jobs" }.map { [$0.rest, $0.cached] }, [1, 0])
    }

    func testTheTransportKeepsNoUrlCacheSoA304ReachesTheClient() {
        let c = URLSessionTransport.session.configuration
        XCTAssertNil(c.urlCache, "a URLCache turns GitHub's 304 into a cached 200 and every free request would be counted")
        XCTAssertEqual(c.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testCachedRowsDoNotComeBackAsSpendAfterARestart() {
        let h = History(path: path)
        h.recordUsage(kind: .rest, points: 0, category: "runs-list", at: t0)
        h.recordUsage(kind: .rest, points: 1, category: "runs-list", at: t0)
        XCTAssertEqual(UsageMeter(history: h, now: t0.addingTimeInterval(10)).hourly(now: t0.addingTimeInterval(10)).restCalls, 1)
    }

    func testOldRowsWithoutACategoryReadAsOther() throws {
        let db = path
        do { // a 0.4.0 database
            var h: OpaquePointer?
            XCTAssertEqual(sqlite3_open(db, &h), SQLITE_OK)
            sqlite3_exec(h, "CREATE TABLE usage_events(ts REAL, kind TEXT, points INTEGER); INSERT INTO usage_events VALUES(\(t0.timeIntervalSince1970), 'rest', 1);", nil, nil, nil)
            sqlite3_close(h)
        }
        let h = History(path: db)
        XCTAssertEqual(h.usageByCategory(from: .distantPast, to: .distantFuture).map(\.category), ["other"])
    }

    func testReportShowsPerHourScaling() {
        let rows = [History.CategoryUsage(category: "runs-list", rest: 30, cached: 100, graphqlPoints: 0, graphqlCalls: 0)]
        let text = UsageReport.render(rows, minutes: 15)
        XCTAssertTrue(text.contains("runs-list"), text)
        XCTAssertTrue(text.contains("120"), "30 in 15 minutes is 120 an hour: \(text)")
        XCTAssertTrue(text.hasPrefix("last 15 min"))
    }

    func testHourlyLogLineListsCategories() {
        let rows = [History.CategoryUsage(category: "runs-list", rest: 80, cached: 5, graphqlPoints: 0, graphqlCalls: 0),
                    History.CategoryUsage(category: "pr-graphql", rest: 0, cached: 0, graphqlPoints: 12, graphqlCalls: 3),
                    History.CategoryUsage(category: "jobs", rest: 0, cached: 9, graphqlPoints: 0, graphqlCalls: 0)]
        let line = UsageLog.line(hourStart: t0, rest: 80, graphql: 12, restRate: nil, graphqlRate: nil, categories: rows, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(line.hasSuffix(" by=runs-list:80,pr-graphql:12"), line)
    }
}
