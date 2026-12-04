import XCTest
@testable import WaitBoardCore

final class UsageLogTests: XCTestCase {
    var path = ""

    override func setUp() {
        super.setUp()
        path = NSTemporaryDirectory() + "waitboard-usage-\(UUID().uuidString).sqlite"
    }
    override func tearDown() {
        try? FileManager.default.removeItem(atPath: path)
        super.tearDown()
    }

    func testLineFormat() {
        let utc = TimeZone(identifier: "UTC")!
        let line = UsageLog.line(hourStart: t0, rest: 123, graphql: 45,
                                 restRate: RateInfo(limit: 5000, remaining: 4210, resetAt: nil), graphqlRate: nil, timeZone: utc)
        XCTAssertTrue(line.hasSuffix(" rest=123 graphql=45 account_rest=4210/5000 account_graphql=n/a"), line)
        XCTAssertTrue(line.hasPrefix("2027-01-15T08:00:00Z"), line)
    }

    func testLoggerWritesOncePerHourForTheHourThatEnded() {
        let h = History(path: path)
        let hourStart = Date(timeIntervalSince1970: 1_800_003_600)   // a whole hour
        h.recordUsage(kind: .rest, points: 1, at: hourStart.addingTimeInterval(60))
        h.recordUsage(kind: .rest, points: 1, at: hourStart.addingTimeInterval(120))
        h.recordUsage(kind: .graphql, points: 9, at: hourStart.addingTimeInterval(500))
        h.recordUsage(kind: .rest, points: 1, at: hourStart.addingTimeInterval(3700))   // next hour: not counted
        var written: [String] = []
        let logger = HourlyUsageLogger(history: h, start: hourStart.addingTimeInterval(30), timeZone: TimeZone(identifier: "UTC")!,
                                       rates: { (RateInfo(limit: 5000, remaining: 3000, resetAt: nil), RateInfo(limit: 5000, remaining: 4000, resetAt: nil)) },
                                       write: { written.append($0) })
        XCTAssertNil(logger.tick(now: hourStart.addingTimeInterval(1800)), "mid hour: nothing")
        XCTAssertNotNil(logger.tick(now: hourStart.addingTimeInterval(3601)))
        XCTAssertNil(logger.tick(now: hourStart.addingTimeInterval(3660)), "once per hour")
        XCTAssertEqual(written.count, 1)
        XCTAssertTrue(written[0].contains(" rest=2 graphql=9 account_rest=3000/5000 account_graphql=4000/5000"), written[0])
    }

    func testAppendCreatesTheFile() {
        let p = NSTemporaryDirectory() + "waitboard-log-\(UUID().uuidString)/usage.log"
        UsageLog.append("one", to: p)
        UsageLog.append("two", to: p)
        XCTAssertEqual(try? String(contentsOfFile: p, encoding: .utf8), "one\ntwo\n")
        try? FileManager.default.removeItem(atPath: (p as NSString).deletingLastPathComponent)
    }
}
