import XCTest
@testable import WaitBoardCore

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
}
