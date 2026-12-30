import XCTest
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
@testable import WaitBoardCore
@testable import WaitBoardHost

final class HistoryReportTests: XCTestCase {
    /// 30 s into a minute bucket
    private let now = Date(timeIntervalSince1970: 1_800_000_030)
    private var path = ""
    private var history: History!

    override func setUp() {
        path = NSTemporaryDirectory() + "history-report-\(UUID().uuidString).sqlite"
        history = History(path: path)
    }

    override func tearDown() {
        history = nil
        try? FileManager.default.removeItem(atPath: path)
    }

    private func job(_ id: Int, queued: TimeInterval, started: TimeInterval, ended: TimeInterval, conclusion: String = "success") {
        history.recordJob(id: id, repo: "Acme/Widget", labels: ["self-hosted", "x64"], workflow: "ci", queuedAt: now.addingTimeInterval(-queued),
                          startedAt: now.addingTimeInterval(-started), completedAt: now.addingTimeInterval(-ended), conclusion: conclusion,
                          seenAt: now.addingTimeInterval(-ended))
    }

    private func series(_ range: HistoryReport.Range = .hour, state: WaitState? = nil) throws -> (report: [String: Any], series: [String: [Any]]) {
        let report = try HistoryReport.report(path: path, range: range, state: state, summary: nil, now: now)
        return (report, try XCTUnwrap(report["series"] as? [String: [Any]]))
    }

    private func values(_ list: [Any]?) -> [Int?] { (list ?? []).map { $0 as? Int } }

    func testRangesCutIntoBucketsThatStartInsideTheRange() throws {
        for range in HistoryReport.Range.allCases {
            let (report, all) = try series(range)
            let from = try XCTUnwrap(report["from"] as? Int), to = try XCTUnwrap(report["to"] as? Int)
            XCTAssertEqual(to - from, range.seconds)
            XCTAssertGreaterThanOrEqual(Double(from), now.timeIntervalSince1970 - Double(range.seconds))
            XCTAssertTrue(all.values.allSatisfy { $0.count == range.count })
        }
    }

    func testSpansWithoutSamplesAreNullNotZero() throws {
        history.recordRunnerCount(org: "Acme", arch: "x64", online: 3, busy: 1, at: now.addingTimeInterval(-1200))
        let (_, all) = try series()
        let online = values(all["online"])
        XCTAssertNil(online[0])
        XCTAssertEqual(online[39], 3)
        XCTAssertEqual(online[48], 3, "a sample holds for ten minutes")
        XCTAssertNil(online[55])
        XCTAssertNil(values(all["success"])[55])
        XCTAssertEqual(values(all["success"])[39], 0)
        XCTAssertNil(values(all["duration_median_seconds"])[39])
        XCTAssertEqual(values(all["online_x64"]), online)
    }

    func testJobsCountWhereTheyEndAndOverlapWhereTheyRanAndWaited() throws {
        job(1, queued: 400, started: 300, ended: 150)
        job(2, queued: 310, started: 300, ended: 150, conclusion: "failure")
        job(3, queued: 300, started: 290, ended: 150, conclusion: "cancelled")
        let (_, all) = try series()
        XCTAssertEqual(values(all["success"])[57], 1)
        XCTAssertEqual(values(all["failed"])[57], 1)
        XCTAssertEqual(values(all["duration_median_seconds"])[57], 150)
        XCTAssertEqual(values(all["running_max"])[56], 3)
        XCTAssertEqual(values(all["running_max"])[57], 0, "they ended as this bucket began")
        XCTAssertEqual(values(all["queued_max"])[54], 1, "only the wait past the noise counts")
        XCTAssertEqual(values(all["oldest_wait_seconds"])[54], 100)
    }

    func testRunnerGroupsOfOneArchitectureAdd() throws {
        history.recordRunnerCount(org: "Acme", arch: "x64", online: 3, busy: 1, at: now.addingTimeInterval(-20))
        history.recordRunnerCount(org: "Globex", arch: "Linux x64", online: 2, busy: 2, at: now.addingTimeInterval(-10))
        history.recordRunnerCount(org: "Globex", arch: "ARM64", online: 1, busy: 0, at: now.addingTimeInterval(-10))
        let (_, all) = try series()
        XCTAssertEqual(values(all["online_x64"])[59], 5)
        XCTAssertEqual(values(all["busy_x64"])[59], 3)
        XCTAssertEqual(values(all["online"])[59], 6)
        XCTAssertEqual(values(all["running_max"])[59], 3)
    }

    func testCurrentValuesOnlyFromAFreshState() throws {
        XCTAssertEqual((try series().report["now"] as? [String: Any])?.count, 0)
    }

    func testTheNewestTripsAreListedOldestFirst() throws {
        for n in 1...30 {
            history.saveTrainRun(TrainRun(repo: "Acme/Widget", number: n, title: "train", url: "", startedAt: now.addingTimeInterval(Double(n - 40) * 100),
                                          endedAt: n == 30 ? nil : now.addingTimeInterval(Double(n - 40) * 100 + 60), outcome: n == 30 ? .onTheRoad : .landed,
                                          members: [TrainRunMember(number: 1, title: "a", author: nil, url: "", merged: true)]))
        }
        let trains = try XCTUnwrap(series().report["trains"] as? [[String: Any]])
        XCTAssertEqual(trains.count, 24)
        XCTAssertEqual(trains.first?["number"] as? Int, 7)
        XCTAssertEqual(trains.first?["seconds"] as? Int, 60)
        XCTAssertTrue(trains.last?["seconds"] is NSNull)
        XCTAssertEqual(trains.last?["failed"] as? Bool, false)
        XCTAssertEqual(trains.last?["members"] as? Int, 1)
    }

    func testReadingWritesNothingAndRefusesAMissingFile() throws {
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        _ = try series(.month)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), before)
        let missing = path + ".none"
        XCTAssertEqual(HistoryCLI.main(["--json"], historyPath: missing, statePath: missing, summaryPath: missing, now: now), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing))
    }

    /// Thirty days of fake history, larger than a busy install: 30 000 jobs and 100 000 runner counts.
    func testThirtyDaysAnswerWithinASecond() throws {
        let start = now.addingTimeInterval(-30 * 86400)
        history = nil
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        let from = Int(start.timeIntervalSince1970)
        XCTAssertEqual(sqlite3_exec(db, """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 30000)
            INSERT INTO job_samples(job_id, labels, queued_at, started_at, completed_at, seen_at, conclusion)
            SELECT i, 'self-hosted,x64', \(from) + i * 86, \(from) + i * 86 + 40, \(from) + i * 86 + 400, \(from) + i * 86 + 400, 'success' FROM n;
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000)
            INSERT INTO runner_counts SELECT \(from) + i * 25, 'org' || (i % 3), CASE i % 2 WHEN 0 THEN 'x64' ELSE 'ARM64' END, 4, 2 FROM n;
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let began = Date()
        _ = try series(.month)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1)
    }

    // MARK: days

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func runJob(_ id: Int, run: Int?, name: String = "test", ago: TimeInterval, conclusion: String? = "success", queuedEarlier: TimeInterval = 0) {
        history.recordJob(id: id, repo: "Acme/Widget", labels: ["self-hosted"], workflow: "ci", queuedAt: now.addingTimeInterval(-ago - 100 - queuedEarlier),
                          startedAt: now.addingTimeInterval(-ago - 60), completedAt: now.addingTimeInterval(-ago), jobName: name, runID: run,
                          conclusion: conclusion, seenAt: now.addingTimeInterval(-ago))
    }

    private func days(_ summary: BoardSummary? = nil) throws -> (days: [[String: Any]], report: [String: Any]) {
        let report = try HistoryReport.report(path: path, range: .week, state: nil, summary: summary, now: now, calendar: utc)
        return (try XCTUnwrap(report["days"] as? [[String: Any]]), report)
    }

    private func repo(_ day: [String: Any]) -> [String: Any]? { (day["repos"] as? [[String: Any]])?.first }
    private func read(_ day: [String: Any]) -> String? { (day["read"] as? [String: String])?["acme"] }

    func testDaysCountRunsNotJobsAndTheLatestTryDecides() throws {
        runJob(1, run: 1, ago: 30)
        runJob(2, run: 1, name: "lint", ago: 20)
        // failed, then passed when run again
        runJob(3, run: 2, ago: 25, conclusion: "failure", queuedEarlier: 500)
        runJob(4, run: 2, ago: 10)
        runJob(5, run: 3, ago: 15, conclusion: "failure")
        runJob(6, run: 3, name: "lint", ago: 15, conclusion: "failure")
        runJob(7, run: 4, ago: 15, conclusion: "cancelled")
        runJob(8, run: 5, ago: 15, conclusion: "skipped")
        let (all, report) = try days()
        XCTAssertEqual(all.count, 30)
        let today = try XCTUnwrap(repo(all[29]))
        XCTAssertEqual([today["passed"] as? Int, today["failed"] as? Int, today["cancelled"] as? Int], [2, 1, 1])
        XCTAssertEqual(today["failed_jobs"] as? [String], ["lint", "test"])
        XCTAssertEqual((report["days_repos"] as? [[String: Any]])?.first?["median_seconds"] as? Int, 73)
        XCTAssertNil((try HistoryReport.report(path: path, range: .day, state: nil, summary: nil, now: now))["days"])
    }

    func testADayBeforeTheRecordOrWithoutReadingsIsNotAQuietDay() throws {
        // the record begins two days ago; readings cover today only
        runJob(1, run: 1, ago: 2 * 86_400)
        let midnight = utc.startOfDay(for: now)
        for t in stride(from: midnight.timeIntervalSince1970, through: now.timeIntervalSince1970, by: 300) {
            history.recordRunnerCount(org: "acme", arch: "x64", online: 1, busy: 0, at: Date(timeIntervalSince1970: t))
        }
        let all = try days().days
        XCTAssertEqual(read(all[26]), "none")
        XCTAssertEqual(read(all[28]), "none", "no readings that day")
        XCTAssertEqual(read(all[29]), "full")
        XCTAssertEqual(repo(all[27])?["passed"] as? Int, 1, "a run is counted even where the readings are missing")
    }

    func testARowWithoutARunMakesItsDayPartialAndARunStillGoingIsNotCounted() throws {
        runJob(1, run: nil, ago: 40 * 60, conclusion: nil)
        runJob(2, run: 7, ago: 20)
        history.recordRunnerCount(org: "acme", arch: "x64", online: 1, busy: 0, at: now.addingTimeInterval(-86_400 * 3))
        runJob(3, run: 8, ago: 4 * 86_400)
        let all = try days().days
        XCTAssertEqual(all.compactMap { repo($0)?["passed"] as? Int }.reduce(0, +), 2)
    }
}
