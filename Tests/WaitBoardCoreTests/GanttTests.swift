#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import XCTest
@testable import WaitBoardCore

private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

private func gjob(_ id: Int, repo: String = "Acme/web", start: Double, end: Double?, queued: Double? = nil, arch: String = "X64",
                  conclusion: String? = "success", runner: String = "r1") -> GanttJob {
    GanttJob(id: id, repo: repo, labels: ["self-hosted", "Linux", arch], workflow: "CI", jobName: "test", branch: "main", runner: runner, conclusion: end == nil ? nil : conclusion,
             queuedAt: at(queued ?? start), startedAt: at(start), completedAt: end.map(at))
}

private func tempHistory() -> (History, String) {
    let path = NSTemporaryDirectory() + "wb-\(UUID().uuidString).sqlite"
    return (History(path: path), path)
}

final class GanttLaneTests: XCTestCase {
    func testLanesEqualConcurrentJobs() {
        // a: 0-10, b: 5-15 (overlaps a), c: 10-20 (a is over, lane 0 is free again), d: 16-18 (b is over, lane 1)
        let spans = [(at(0), at(10)), (at(5), at(15)), (at(10), at(20)), (at(16), at(18))]
        XCTAssertEqual(Gantt.assignLanes(spans), [0, 1, 0, 1])
    }

    func testInputOrderDoesNotMatter() {
        let spans = [(at(10), at(20)), (at(0), at(10)), (at(5), at(15))]
        XCTAssertEqual(Gantt.assignLanes(spans), [0, 0, 1])
    }

    func testBackToBackJobsShareALane() {
        XCTAssertEqual(Gantt.assignLanes([(at(0), at(5)), (at(5), at(9))]), [0, 0])
    }

    func testNoJobsNoLanes() { XCTAssertEqual(Gantt.assignLanes([]), []) }
}

final class GanttCapacityTests: XCTestCase {
    private func samples() -> [RunnerCountSample] {
        [RunnerCountSample(ts: at(0), arch: "x64", online: 2, busy: 0), RunnerCountSample(ts: at(5), arch: "x64", online: 2, busy: 1),
         RunnerCountSample(ts: at(10), arch: "x64", online: 4, busy: 3), RunnerCountSample(ts: at(15), arch: "ARM64", online: 1, busy: 0)]
    }

    func testStepsHoldUntilTheNextReading() {
        let s = CapacitySeries(arch: "x64", samples: samples())
        XCTAssertNil(s.value(at: at(-1)), "before the first reading")
        XCTAssertEqual(s.value(at: at(0)), 2)
        XCTAssertEqual(s.value(at: at(9.9)), 2)
        XCTAssertEqual(s.value(at: at(10)), 4)
        XCTAssertEqual(s.value(at: at(12)), 4, "the architectures do not mix")
    }

    func testNoValueWhenReadingsStopped() {
        let s = CapacitySeries(arch: "x64", samples: samples())
        XCTAssertEqual(s.value(at: at(10 + 10)), 4, "exactly the threshold still counts")
        XCTAssertNil(s.value(at: at(10 + 10.1)))
    }

    func testGapsAreSpansWithoutReadings() {
        let readings = [at(0), at(2), at(4), at(60), at(62)]
        let gaps = Gantt.gaps(samples: readings, from: at(0), to: at(62))
        XCTAssertEqual(gaps, [DateInterval(start: at(4), end: at(60))])
    }

    func testGapsAtTheEdgesOfTheWindow() {
        let readings = [at(30), at(32), at(34)]
        XCTAssertEqual(Gantt.gaps(samples: readings, from: at(0), to: at(60)),
                       [DateInterval(start: at(0), end: at(30)), DateInterval(start: at(34), end: at(60))])
    }

    func testReadingBeforeTheWindowCoversItsStart() {
        let readings = [at(-5), at(3), at(6)]
        XCTAssertEqual(Gantt.gaps(samples: readings, from: at(0), to: at(8)), [])
    }

    func testNoReadingsAtAllIsOneGap() {
        XCTAssertEqual(Gantt.gaps(samples: [], from: at(0), to: at(60)), [DateInterval(start: at(0), end: at(60))])
    }

    func testShortPausesAreNotGaps() {
        XCTAssertEqual(Gantt.gaps(samples: [at(0), at(9), at(18)], from: at(0), to: at(18)), [])
    }

    func testRecordingOnlyWhenSomethingChanged() {
        let prev = (at: at(0), online: 2, busy: 1)
        XCTAssertFalse(Gantt.shouldRecord(previous: prev, online: 2, busy: 1, now: at(1)))
        XCTAssertTrue(Gantt.shouldRecord(previous: prev, online: 3, busy: 1, now: at(1)))
        XCTAssertTrue(Gantt.shouldRecord(previous: prev, online: 2, busy: 0, now: at(1)))
        XCTAssertTrue(Gantt.shouldRecord(previous: prev, online: 2, busy: 1, now: at(2)), "a heartbeat keeps readings from looking like a gap")
        XCTAssertTrue(Gantt.shouldRecord(previous: nil, online: 0, busy: 0, now: at(0)))
    }
}

final class GanttBuildTests: LocalizedTestCase {
    private let now = at(600)

    private func history(_ jobs: [GanttJob], counts: [RunnerCountSample]? = nil, hidden: Set<String> = []) -> RunnerHistory {
        let c = counts ?? stride(from: -130.0, through: 600, by: 5).map { RunnerCountSample(ts: at($0), arch: "x64", online: $0 < 300 ? 2 : 3, busy: 1) }
        return RunnerHistory(org: "Acme", jobs: jobs, counts: c, hiddenArchs: hidden, now: now)
    }

    func testGroupsByArchitectureWithLanesAndCapacity() {
        let jobs = [gjob(1, start: 400, end: 420), gjob(2, start: 410, end: 430), gjob(3, start: 500, end: 510, arch: "ARM64")]
        let counts = [RunnerCountSample(ts: at(595), arch: "x64", online: 3, busy: 0), RunnerCountSample(ts: at(595), arch: "ARM64", online: 1, busy: 0)]
        let chart = Gantt.build(history(jobs, counts: counts + stride(from: -130.0, through: 590, by: 5).flatMap {
            [RunnerCountSample(ts: at($0), arch: "x64", online: 3, busy: 0), RunnerCountSample(ts: at($0), arch: "ARM64", online: 1, busy: 0)] }), hours: 12)
        XCTAssertEqual(chart.groups.map(\.arch), ["x64", "ARM64"])
        XCTAssertEqual(chart.groups[0].segs.map(\.lane), [0, 1])
        XCTAssertEqual(chart.groups[0].lanes, 3, "the capacity decides the height when it is larger than the lanes used")
        XCTAssertEqual(chart.groups[1].lanes, 1)
        XCTAssertEqual(chart.groups[0].minCapacity, 3)
        XCTAssertEqual(chart.rangeLine, "Runner 台數：x64 3 台 · ARM64 1 台")
    }

    func testWindowClipsJobsAndRunningJobsReachNow() {
        let jobs = [gjob(1, start: -300, end: 5), gjob(2, start: 590, end: nil), gjob(3, start: 700, end: 710)]
        let chart = Gantt.build(history(jobs), hours: 12)
        let segs = chart.groups[0].segs
        XCTAssertEqual(segs.count, 2, "a job that started after now is not drawn")
        XCTAssertEqual(segs[0].start, chart.from, "clipped to the start of the window")
        XCTAssertEqual(segs[1].end, now, "running jobs extend to now")
    }

    func testRepoColoursFollowOccupiedTimeAndTheRestIsOther() {
        var jobs: [GanttJob] = []
        for i in 0..<8 { jobs.append(gjob(100 + i, repo: "Acme/repo\(i)", start: Double(i) * 30, end: Double(i) * 30 + Double(60 - i * 5))) }
        let chart = Gantt.build(history(jobs), hours: 12)
        XCTAssertEqual(chart.legend.map(\.name), ["repo0", "repo1", "repo2", "repo3", "repo4", "repo5", "其他"])
        XCTAssertEqual(chart.legend.map(\.slot), [0, 1, 2, 3, 4, 5, 6])
        XCTAssertEqual(chart.legend.last?.seconds, (60 - 30 + 60 - 35) * 60.0, "repo6 and repo7 together")
        XCTAssertEqual(Set(chart.groups[0].segs.map(\.slot)), Set(0...6))
    }

    func testNoOtherEntryWithSixRepos() {
        let jobs = (0..<6).map { gjob($0, repo: "Acme/r\($0)", start: Double($0) * 10, end: Double($0) * 10 + 5) }
        XCTAssertFalse(Gantt.build(history(jobs), hours: 12).legend.contains { $0.slot == Gantt.paletteSize })
    }

    func testQueueCountsJobsWaitingForARunner() {
        // waited from minute 300 to 330; a 5 second wait is noise
        let jobs = [gjob(1, start: 330, end: 340, queued: 300), gjob(2, start: 300.1, end: 301, queued: 300)]
        let g = Gantt.build(history(jobs), hours: 12).groups[0]
        let from = now.addingTimeInterval(-12 * 3600)
        let step = { (m: Double) in Int(at(m).timeIntervalSince(from) / Gantt.step) }
        XCTAssertEqual(g.queue[step(315)], 1)
        XCTAssertEqual(g.queue[step(345)], 0)
        XCTAssertEqual(g.queue.reduce(0, +), g.queue[step(300)...step(329)].reduce(0, +))
    }

    func testQueuedJobsStillWaitingCountUntilNow() {
        let waiting = GanttJob(id: 9, repo: "Acme/web", labels: ["self-hosted", "X64"], workflow: "CI", jobName: "e2e", branch: "main", runner: "",
                               conclusion: nil, queuedAt: at(570), startedAt: nil, completedAt: nil)
        let g = Gantt.build(history([waiting]), hours: 12).groups[0]
        XCTAssertEqual(g.queue.last, 1)
        XCTAssertTrue(g.segs.isEmpty)
    }

    func testHiddenArchitecturesAreLeftOut() {
        let jobs = [gjob(1, start: 400, end: 420), gjob(2, start: 400, end: 420, arch: "ARM64")]
        let counts = [RunnerCountSample(ts: at(595), arch: "x64", online: 2, busy: 0), RunnerCountSample(ts: at(595), arch: "ARM64", online: 2, busy: 0)]
        XCTAssertEqual(Gantt.build(history(jobs, counts: counts, hidden: ["ARM64"]), hours: 12).groups.map(\.arch), ["x64"])
    }

    func testGapsAreReportedForTheWindow() {
        let counts = stride(from: -130.0, through: 200, by: 5).map { RunnerCountSample(ts: at($0), arch: "x64", online: 2, busy: 0) }
        let chart = Gantt.build(history([], counts: counts + [RunnerCountSample(ts: at(600), arch: "x64", online: 2, busy: 0)]), hours: 12)
        XCTAssertEqual(chart.gaps, [DateInterval(start: at(200), end: at(600))])
    }

    func testTooltipWords() {
        let j = gjob(1, start: 100, end: 112, queued: 97, conclusion: "failure", runner: "acme-x64-1")
        let chart = Gantt.build(history([j]), hours: 12)
        let tip = Gantt.tip(chart.groups[0].segs[0], in: chart.groups[0], now: now)
        XCTAssertEqual(tip.repo, "web")
        XCTAssertEqual(tip.conclusion, "失敗")
        XCTAssertEqual(tip.workflow, "CI / test")
        XCTAssertEqual(tip.branch, "main")
        XCTAssertTrue(tip.times.hasSuffix("12 分 · 等待 3 分"), tip.times)
        XCTAssertEqual(tip.runner, "acme-x64-1 · 當時 2 台")
    }

    func testUtilizationIsBusyOverAvailableAndNilWithoutData() {
        let counts = stride(from: 0.0, through: 1440, by: 2).filter { $0 < 600 || $0 > 900 }.map { RunnerCountSample(ts: at($0 - 840), arch: "x64", online: 2, busy: 0) }
        // two jobs running side by side for the whole of one 15 minute step: both runners busy
        let jobs = [gjob(1, start: -300, end: -285), gjob(2, start: -300, end: -285, runner: "r2")]
        let util = Gantt.utilization(jobs: jobs, counts: counts, now: now, hours: 24)
        XCTAssertEqual(util.count, 96)
        let from = now.addingTimeInterval(-24 * 3600)
        let busyStep = Int(at(-300).timeIntervalSince(from) / Gantt.step)
        XCTAssertEqual(util[busyStep] ?? -1, 1, accuracy: 0.001)
        XCTAssertEqual(util[busyStep - 3] ?? -1, 0, accuracy: 0.001)
        XCTAssertNil(util[Int(at(-170).timeIntervalSince(from) / Gantt.step)], "no reading there")
    }

    func testUtilizationNeverExceedsOne() {
        let counts = [RunnerCountSample(ts: at(0), arch: "x64", online: 1, busy: 1), RunnerCountSample(ts: at(590), arch: "x64", online: 1, busy: 1)]
        let jobs = (0..<3).map { gjob($0, start: 100, end: 200, runner: "r\($0)") }
        let util = Gantt.utilization(jobs: jobs, counts: counts, now: at(595), hours: 12)
        XCTAssertTrue(util.compactMap { $0 }.allSatisfy { $0 <= 1 })
    }
}

final class BackfillBudgetTests: XCTestCase {
    func testAtMostTwentyRequestsAPoll() {
        XCTAssertEqual(Backfill.budget(usedThisHour: 0), 20)
        XCTAssertEqual(Backfill.budget(usedThisHour: 100), 20)
    }

    func testShrinksAsTheHourFillsAndStopsAtTheCeiling() {
        XCTAssertEqual(Backfill.hourlyCeiling, 400)
        XCTAssertEqual(Backfill.budget(usedThisHour: 300), 20)
        XCTAssertEqual(Backfill.budget(usedThisHour: 360), 10)
        XCTAssertEqual(Backfill.budget(usedThisHour: 396), 1)
        XCTAssertEqual(Backfill.budget(usedThisHour: 399), 0)
        XCTAssertEqual(Backfill.budget(usedThisHour: 400), 0)
        XCTAssertEqual(Backfill.budget(usedThisHour: 900), 0)
        XCTAssertLessThan(Backfill.hourlyCeiling, 650, "stays under the usage at which polling slows down")
    }

    func testTakeSplitsPendingWork() {
        let (now, later) = Backfill.take(Array(1...50), budget: 20)
        XCTAssertEqual(now.count, 20)
        XCTAssertEqual(later.count, 30)
        XCTAssertEqual(Backfill.take([1, 2], budget: 0).now, [])
        XCTAssertEqual(Backfill.take([1, 2], budget: 9).later, [])
    }

    func testOnlyRunsOverlappingAnUnwatchedSpanAreFetched() {
        let windows = [DateInterval(start: at(100), end: at(200))]
        XCTAssertTrue(Backfill.overlaps(start: at(150), end: at(160), windows: windows))
        XCTAssertTrue(Backfill.overlaps(start: at(50), end: at(110), windows: windows), "started before, ended inside")
        XCTAssertFalse(Backfill.overlaps(start: at(10), end: at(90), windows: windows))
        XCTAssertFalse(Backfill.overlaps(start: at(210), end: at(220), windows: windows))
    }

    func testListPathEncodesTheFilter() {
        let p = Backfill.listPath(repo: "Acme/web", since: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(p, "repos/Acme/web/actions/runs?status=completed&per_page=100&created=%3E%3D1970-01-01T00:00:00Z")
        XCTAssertNotNil(URL(string: "https://api.github.com/" + p))
    }
}

final class HistoryMigrationTests: XCTestCase {
    func testFreshDatabaseHasEveryColumnAndTable() {
        let (h, path) = tempHistory()
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertTrue(["runner_name", "job_name", "run_id", "head_branch", "conclusion"].allSatisfy(h.columns(of: "job_samples").contains))
        XCTAssertEqual(h.columns(of: "runner_counts"), ["ts", "org", "arch", "online", "busy"])
    }

    func testOldDatabaseKeepsItsRowsAndGainsTheColumns() {
        let path = NSTemporaryDirectory() + "wb-old-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        sqlite3_exec(db, """
            CREATE TABLE job_samples(job_id INTEGER PRIMARY KEY, repo TEXT, labels TEXT, workflow TEXT, queued_at REAL, started_at REAL, completed_at REAL, seen_at REAL);
            INSERT INTO job_samples VALUES(7, 'Acme/web', 'self-hosted,x64', 'CI', 1800000000, 1800000060, 1800000600, 1800000600);
            """, nil, nil, nil)
        sqlite3_close(db)

        let h = History(path: path)
        XCTAssertTrue(h.columns(of: "job_samples").contains("conclusion"))
        let rows = h.ganttJobs(org: "Acme", since: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(rows.map(\.id), [7])
        XCTAssertEqual(rows[0].jobName, "", "old rows have no job name")
        XCTAssertEqual(h.medianJob(labels: ["self-hosted", "x64"], days: 100_000, now: Date(timeIntervalSince1970: 1_800_001_000)).samples, 1)
        // opening it a second time must not try to add the columns again
        XCTAssertEqual(History(path: path).columns(of: "job_samples").filter { $0 == "runner_name" }.count, 1)
    }

    func testJobsAndCountsRoundTrip() {
        let (h, path) = tempHistory()
        defer { try? FileManager.default.removeItem(atPath: path) }
        h.recordJob(id: 1, repo: "Acme/web", labels: ["self-hosted", "Linux", "X64"], workflow: "CI", queuedAt: at(0), startedAt: at(2), completedAt: at(9),
                    runnerName: "acme-1", jobName: "test", runID: 55, headBranch: "main", conclusion: "failure")
        h.recordJob(id: 2, repo: "Other/web", labels: ["self-hosted", "X64"], workflow: "CI", queuedAt: at(0), startedAt: at(2), completedAt: at(9), runnerName: "o-1")
        h.recordJob(id: 3, repo: "Acme/hosted", labels: ["ubuntu-latest"], workflow: "CI", queuedAt: at(0), startedAt: at(2), completedAt: at(9), runnerName: "GitHub Actions 4")
        h.recordJob(id: 4, repo: "Acme/api", labels: ["self-hosted", "X64"], workflow: "CI", queuedAt: at(0), startedAt: at(2), completedAt: at(9), runnerName: "GitHub Actions 5")
        let jobs = h.ganttJobs(org: "acme", since: at(-10))
        XCTAssertEqual(jobs.map(\.id), [1], "only this organization's self-hosted runners")
        XCTAssertEqual(jobs[0].conclusion, "failure")
        XCTAssertEqual(jobs[0].runner, "acme-1")
        XCTAssertEqual(jobs[0].branch, "main")
        XCTAssertEqual(jobs[0].arch, "x64")
        XCTAssertTrue(h.ganttJobs(org: "Acme", since: at(10)).isEmpty)

        h.recordRunnerCount(org: "Acme", arch: "x64", online: 3, busy: 1, at: at(1))
        h.recordRunnerCount(org: "Other", arch: "x64", online: 9, busy: 9, at: at(1))
        XCTAssertEqual(h.runnerCounts(org: "acme", since: at(0)), [RunnerCountSample(ts: at(1), arch: "x64", online: 3, busy: 1)])
    }

    func testBackfilledRunsAreRememberedAndPurged() {
        let (h, path) = tempHistory()
        defer { try? FileManager.default.removeItem(atPath: path) }
        h.markBackfilled(runID: 5, repo: "Acme/web", createdAt: Date())
        h.markBackfilled(runID: 6, repo: "Acme/web", createdAt: Date().addingTimeInterval(-40 * 86400))
        XCTAssertEqual(h.backfilledRuns(among: [5, 6, 7]), [5, 6])
        h.recordRunnerCount(org: "Acme", arch: "x64", online: 1, busy: 0, at: Date().addingTimeInterval(-40 * 86400))
        h.purge(olderThanDays: 30)
        XCTAssertEqual(h.backfilledRuns(among: [5, 6, 7]), [5])
        XCTAssertTrue(h.runnerCounts(org: "Acme", since: .distantPast).isEmpty)
        h.recordRunnerCount(org: "Acme", arch: "x64", online: 1, busy: 0)
        h.clearAll()
        XCTAssertTrue(h.runnerCounts(org: "Acme", since: .distantPast).isEmpty)
        XCTAssertTrue(h.backfilledRuns(among: [5]).isEmpty)
    }
}

final class CompletedJobParsingTests: XCTestCase {
    private let payload: [String: Any] = ["jobs": [
        ["id": 1, "status": "completed", "conclusion": "failure", "name": "test", "labels": ["self-hosted", "X64"], "created_at": "2026-12-03T10:00:00Z",
         "started_at": "2026-12-03T10:02:00Z", "completed_at": "2026-12-03T10:09:00Z", "runner_name": "acme-1", "runner_id": 42],
        ["id": 2, "status": "queued", "name": "build", "labels": ["self-hosted"], "created_at": "2026-12-03T10:00:00Z"],
    ]]

    func testQueueParsingStillSkipsFinishedJobs() {
        XCTAssertEqual(ActionsParser.jobs(payload, repo: repoA, run: ["id": 9]).map(\.id), [2])
    }

    func testFinishedJobsKeepTheirRunnerAndConclusion() {
        let jobs = ActionsParser.jobs(payload, repo: repoA, run: ["id": 9, "head_branch": "main"], includeCompleted: true)
        XCTAssertEqual(jobs.map(\.id), [1, 2])
        XCTAssertEqual(jobs[0].conclusion, "failure")
        XCTAssertEqual(jobs[0].runnerID, 42)
        XCTAssertEqual(jobs[0].runnerName, "acme-1")
        XCTAssertNotNil(jobs[0].completedAt)
        XCTAssertNil(jobs[1].completedAt)
    }
}

final class GanttEstimatedCapacityTests: LocalizedTestCase {
    private func hist(_ jobs: [GanttJob], counts: [RunnerCountSample] = [], estimated: Bool, now: Date = at(120)) -> RunnerHistory {
        RunnerHistory(org: "Acme", jobs: jobs, counts: counts, now: now, capacityEstimated: estimated)
    }

    func testDistinctRunnerNamesWinWhenJobsRunOneAfterAnother() {
        let jobs = [gjob(1, start: 0, end: 10, runner: "a"), gjob(2, start: 10, end: 20, runner: "b"), gjob(3, start: 20, end: 30, runner: "c")]
        XCTAssertEqual(Gantt.estimateWindowCapacity(jobs: jobs, from: at(0), to: at(60), now: at(60)), 3)
    }

    func testPeakConcurrencyWinsWhenNamesAreFewer() {
        let jobs = [gjob(1, start: 0, end: 30, runner: "a"), gjob(2, start: 5, end: 30, runner: "a"), gjob(3, start: 10, end: 30, runner: "b")]
        XCTAssertEqual(Gantt.estimateWindowCapacity(jobs: jobs, from: at(0), to: at(60), now: at(60)), 3)
    }

    func testBackToBackJobsAreNotConcurrent() {
        let jobs = [gjob(1, start: 0, end: 10, runner: "a"), gjob(2, start: 10, end: 20, runner: "a")]
        XCTAssertEqual(Gantt.estimateWindowCapacity(jobs: jobs, from: at(0), to: at(60), now: at(60)), 1)
    }

    func testHostedRunnersAndWaitingJobsAreNotCounted() {
        let hosted = gjob(1, start: 0, end: 10, runner: "GitHub Actions 7")
        let waiting = GanttJob(id: 2, repo: "Acme/web", labels: ["self-hosted", "X64"], workflow: "CI", jobName: "t", branch: "main", runner: "", conclusion: nil,
                               queuedAt: at(0), startedAt: nil, completedAt: nil)
        let github = GanttJob(id: 3, repo: "Acme/web", labels: ["ubuntu-latest"], workflow: "CI", jobName: "t", branch: "main", runner: "x", conclusion: "success",
                              queuedAt: at(0), startedAt: at(0), completedAt: at(5))
        XCTAssertNil(Gantt.estimateWindowCapacity(jobs: [hosted, waiting, github], from: at(0), to: at(60), now: at(60)))
        XCTAssertEqual(Gantt.estimateWindowCapacity(jobs: [hosted, gjob(4, start: 0, end: 10, runner: "mine")], from: at(0), to: at(60), now: at(60)), 1)
    }

    func testJobsOutsideTheWindowDoNotCount() {
        XCTAssertNil(Gantt.estimateWindowCapacity(jobs: [gjob(1, start: 0, end: 10)], from: at(20), to: at(80), now: at(80)))
    }

    func testNoJobsMeansNoCapacityAtAll() {
        let chart = Gantt.build(hist([], estimated: true), hours: 12)
        XCTAssertTrue(chart.groups.isEmpty)
        XCTAssertTrue(Gantt.estimatedNow(jobs: [], now: at(120)).isEmpty)
        XCTAssertTrue(hist([], estimated: true).util.allSatisfy { $0 == nil })
    }

    func testEstimatedChartMarksItselfAndSaysSo() {
        let jobs = [gjob(1, start: 70, end: 100, runner: "a"), gjob(2, start: 75, end: 100, runner: "b")]
        let chart = Gantt.build(hist(jobs, estimated: true), hours: 12)
        XCTAssertEqual(chart.groups.count, 1)
        XCTAssertTrue(chart.groups[0].estimated)
        XCTAssertEqual(chart.groups[0].maxCapacity, 2)
        XCTAssertTrue(chart.rangeLine.contains("推估"), chart.rangeLine)
        XCTAssertNil(chart.groups[0].capacity.first!, "no job in the hour before the first step")
    }

    func testRunnerListWinsOverTheEstimate() {
        // the runner list is readable: 4 runners recorded, only 2 names ever seen
        let jobs = [gjob(1, start: 70, end: 100, runner: "a"), gjob(2, start: 75, end: 100, runner: "b")]
        let counts = [RunnerCountSample(ts: at(60), arch: "X64", online: 4, busy: 0), RunnerCountSample(ts: at(115), arch: "X64", online: 4, busy: 0)]
        let h = hist(jobs, counts: counts, estimated: false)
        let chart = Gantt.build(h, hours: 12)
        XCTAssertFalse(chart.groups[0].estimated)
        XCTAssertEqual(chart.groups[0].maxCapacity, 4)
        XCTAssertFalse(chart.rangeLine.contains("推估"))
        XCTAssertTrue(h.estimatedNow.isEmpty)
    }

    func testEstimatedNowCountsRunningJobsAsBusy() {
        let jobs = [gjob(1, start: 70, end: 100, runner: "a"), gjob(2, start: 90, end: nil, runner: "b"), gjob(3, start: 95, end: nil, runner: "c")]
        let now = Gantt.estimatedNow(jobs: jobs, now: at(120))
        XCTAssertEqual(now, [EstimatedCapacity(arch: "x64", total: 3, busy: 2)])
    }

    func testUtilizationUsesTheEstimatedCapacity() {
        // two runners seen (names a, b), one of them busy for the last hour
        let jobs = [gjob(1, start: 60, end: 100, runner: "a"), gjob(2, start: 60, end: 70, runner: "b"), gjob(3, start: 100, end: nil, runner: "b")]
        let util = hist(jobs, estimated: true).util
        let last = util.last!   // 105-120: a is over, b runs the whole step against a capacity of 2
        XCTAssertEqual(last!, 0.5, accuracy: 0.001)
    }
}
