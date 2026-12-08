import XCTest
@testable import WaitBoardCore

final class TrainDashboardTests: XCTestCase {
    /// UTC+8, so a train that leaves at 17:00 UTC is on the next day for the user
    let cal: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!; return c }()
    /// 2027-01-15 12:30 local
    var now: Date { cal.date(from: DateComponents(year: 2027, month: 1, day: 15, hour: 12, minute: 30))! }
    func local(_ day: Int, _ hour: Int, _ minute: Int = 0, month: Int = 1) -> Date { cal.date(from: DateComponents(year: 2027, month: month, day: day, hour: hour, minute: minute))! }

    func run(_ n: Int, at start: Date, minutes: Double? = 20, outcome: TrainOutcome = .landed, members: [Int] = [1], removed: [Int] = [], author: String? = "alice") -> TrainRun {
        TrainRun(repo: "acme/widget", number: n, title: "train", url: "u", startedAt: start, endedAt: minutes.map { start.addingTimeInterval($0 * 60) }, outcome: outcome,
                 members: members.map { TrainRunMember(number: $0, title: "PR \($0)", author: "dev", url: "u", merged: false) }, removed: removed, resolved: true, author: author)
    }

    // MARK: landed-only merge count and member state

    func testOnlyLandedTrainsCountTheirMembersAsMerged() {
        // the members of a failed train may be merged later on another train, whatever their own merged flag says
        var failed = run(1, at: local(15, 9), outcome: .failed, members: [1, 2, 3], removed: [2])
        failed.members[0].merged = true
        XCTAssertEqual(TrainDashStats.mergedPRs(failed), 0)
        XCTAssertEqual(TrainDashStats.mergedPRs(run(2, at: local(15, 9), members: [4, 5])), 2)
        XCTAssertEqual(TrainDashStats.mergedPRs(run(3, at: local(15, 9), outcome: .voided, members: [6])), 0)
        XCTAssertEqual(TrainDashStats.mergedPRs(run(4, at: local(15, 9), minutes: nil, outcome: .onTheRoad, members: [7])), 0)
        XCTAssertEqual(TrainDashStats.kpi([failed, run(2, at: local(15, 9), members: [4, 5])]).merged, 2)
    }

    func testMemberStateFollowsTheOutcomeOfTheTrain() {
        let landed = run(1, at: local(15, 9), members: [1, 2])
        XCTAssertEqual([1, 2].map { TrainDashStats.memberState(landed, number: $0) }, [.landed, .landed])
        let failed = run(2, at: local(15, 9), outcome: .failed, members: [1, 2], removed: [2])
        XCTAssertEqual([1, 2].map { TrainDashStats.memberState(failed, number: $0) }, [.requeue, .removed])
        let voided = run(3, at: local(15, 9), outcome: .voided, members: [1, 2])
        XCTAssertEqual(TrainDashStats.memberState(voided, number: 1), .requeue)
        let live = run(4, at: local(15, 9), minutes: nil, outcome: .onTheRoad, members: [1, 2])
        XCTAssertEqual(TrainDashStats.memberState(live, number: 2), .onBoard)
        // a landed train says landed even when a number is also in removed
        XCTAssertEqual(TrainDashStats.memberState(run(5, at: local(15, 9), members: [1], removed: [1]), number: 1), .landed)
    }

    // MARK: ranges and KPIs

    func testRangeStartIsLocalMidnightOrTheHourLastDay() {
        XCTAssertEqual(TrainDashStats.start(.month, now: now, calendar: cal), cal.date(from: DateComponents(year: 2026, month: 12, day: 17))!)
        XCTAssertEqual(TrainDashStats.start(.fortnight, now: now, calendar: cal), cal.date(from: DateComponents(year: 2027, month: 1, day: 2))!)
        XCTAssertEqual(TrainDashStats.start(.day, now: now, calendar: cal), cal.date(from: DateComponents(year: 2027, month: 1, day: 14, hour: 13))!)
    }

    func testKPIs() {
        let runs = [run(1, at: local(15, 8), minutes: 10, members: [1, 2]), run(2, at: local(15, 9), minutes: 30, outcome: .failed, members: [3], removed: [3]),
                    run(3, at: local(15, 10), minutes: 20, members: [4]), run(4, at: local(15, 11), minutes: nil, outcome: .onTheRoad, members: [5])]
        let k = TrainDashStats.kpi(runs)
        XCTAssertEqual([k.departures, k.finished, k.landedTrains, k.merged], [4, 3, 2, 3])
        XCTAssertEqual(k.landRate, 67)
        XCTAssertEqual(k.medianDuration, 20 * 60)
        XCTAssertNil(TrainDashStats.kpi([]).landRate)
        XCTAssertNil(TrainDashStats.kpi([runs[3]]).medianDuration)
    }

    func testDepartedHonoursTheLocalDayBoundary() {
        // 2027-01-02 00:30 local is inside the 14 day range; 01-01 23:30 is not
        let inside = run(1, at: local(2, 0, 30)), outside = run(2, at: local(1, 23, 30))
        XCTAssertEqual(TrainDashStats.departed([outside, inside], range: .fortnight, now: now, calendar: cal).map(\.number), [1])
        XCTAssertEqual(TrainDashStats.departed([outside, inside], range: .month, now: now, calendar: cal).map(\.number), [2, 1])
        // a train that left yesterday and is still out is drawn on the timeline but did not depart in the 24 hours
        let long = run(3, at: local(14, 11), minutes: 26 * 60)
        XCTAssertTrue(TrainDashStats.departed([long], range: .day, now: now, calendar: cal).isEmpty)
        XCTAssertEqual(TrainDashStats.overlapping([long], range: .day, now: now, calendar: cal).map(\.number), [3])
    }

    func testPerDayCountsFromActivation() {
        let activation = local(13, 9)
        // used since 01-13 00:00: 2.5 days
        XCTAssertEqual(TrainDashStats.perDay(5, range: .month, now: now, activation: activation, calendar: cal), 5 / (2 + 12.5 / 24), accuracy: 1e-9)
        XCTAssertEqual(TrainDashStats.perDay(3, range: .fortnight, now: now, activation: nil, calendar: cal), 3 / (13 + 12.5 / 24), accuracy: 1e-9)
    }

    // MARK: bins

    func testDailyBinsStackOutcomesAndCountMergedPRsFromLandedTrainsOnly() {
        let runs = [run(1, at: local(15, 8), members: [1, 2]), run(2, at: local(15, 9), minutes: 40, outcome: .failed, members: [3, 4], removed: [4]),
                    run(3, at: local(14, 23, 30), minutes: 10, members: [5], author: "bob")]
        let bins = TrainDashStats.bins(runs, range: .fortnight, now: now, activation: local(1, 10, month: 1), calendar: cal)
        XCTAssertEqual(bins.count, 14)
        let today = bins[13], yesterday = bins[12]
        XCTAssertEqual(today.start, cal.startOfDay(for: now))
        XCTAssertEqual(today.total, 2)
        XCTAssertEqual(today.counts, [.landed: 1, .failed: 1])
        XCTAssertEqual(today.merged, 2)
        XCTAssertEqual(today.medianDuration, 30 * 60)
        XCTAssertEqual(today.byDriver, [TrainDashDriverCount(name: "alice", count: 2)])
        XCTAssertEqual(yesterday.total, 1)
        XCTAssertEqual(yesterday.byDriver, [TrainDashDriverCount(name: "bob", count: 1)])
        XCTAssertEqual(bins.filter { $0.total > 0 }.count, 2)
    }

    func testHourlyBinsCoverTheLast24HoursAndGroupByLocalHour() {
        let runs = [run(1, at: local(15, 12, 5)), run(2, at: local(14, 13, 59), author: "bob"), run(3, at: local(14, 12, 0))]
        let bins = TrainDashStats.bins(runs, range: .day, now: now, activation: local(1, 0), calendar: cal)
        XCTAssertEqual(bins.count, 24)
        XCTAssertEqual(bins[0].start, local(14, 13))
        XCTAssertEqual(bins[23].start, local(15, 12))
        XCTAssertEqual(bins[23].total, 1)
        XCTAssertEqual(bins[0].total, 1, "13:59 yesterday is in the first hour; 12:00 yesterday is before the range")
        XCTAssertEqual(bins.map(\.total).reduce(0, +), 2)
    }

    func testBarsBeforeTheTrainWasInUseAreMarked() {
        // first train left on 01-13 at 09:00: the days up to 01-12 are before launch, 01-13 is not
        let activation = local(13, 9)
        let bins = TrainDashStats.bins([run(1, at: activation)], range: .fortnight, now: now, activation: activation, calendar: cal)
        XCTAssertEqual(bins.map(\.beforeLaunch), Array(repeating: true, count: 11) + [false, false, false])
        XCTAssertEqual(bins[11].start, cal.startOfDay(for: activation))
        // a repo with no train yet has nothing to mark
        XCTAssertEqual(TrainDashStats.bins([], range: .fortnight, now: now, activation: nil, calendar: cal).filter(\.beforeLaunch).count, 0)
        // 24 hours: the hours that ended before the launch day started are not before launch when the launch day is today
        XCTAssertEqual(TrainDashStats.bins([], range: .day, now: now, activation: local(15, 9), calendar: cal).filter(\.beforeLaunch).count, 11)
    }

    // MARK: accounts and heat map

    func testDriverTableComparesAccountsAndKeepsShares() {
        let runs = [run(1, at: local(15, 8), minutes: 10, members: [1, 2]), run(2, at: local(15, 9), minutes: 30, outcome: .failed, members: [3], author: "bob"),
                    run(3, at: local(15, 10), minutes: 20, members: [4]), run(4, at: local(15, 11), minutes: 20, members: [5], author: nil)]
        let table = TrainDashStats.driverTable(runs)
        XCTAssertEqual(table.map(\.name), ["alice", "", "bob"], "busiest first, ties by name; an unnamed account is its own row")
        XCTAssertEqual(table[0].kpi.departures, 2)
        XCTAssertEqual(table[0].kpi.merged, 3)
        XCTAssertEqual(table[0].kpi.landRate, 100)
        XCTAssertEqual(table[2].kpi.landRate, 0)
        XCTAssertEqual(table[0].share, 0.5, accuracy: 1e-9)
        XCTAssertEqual(TrainDashStats.filter(runs, driver: "bob").map(\.number), [2])
        XCTAssertEqual(TrainDashStats.filter(runs, driver: "").map(\.number), [4])
        XCTAssertEqual(TrainDashStats.filter(runs, driver: nil).count, 4)
    }

    func testHeatGridIsSevenLocalDaysByHour() {
        let runs = [run(1, at: local(15, 0, 10)), run(2, at: local(15, 12, 20)), run(3, at: local(15, 12, 5)), run(4, at: local(9, 23, 59)), run(5, at: local(8, 23, 59))]
        let rows = TrainDashStats.heat(runs, now: now, calendar: cal)
        XCTAssertEqual(rows.count, 7)
        XCTAssertEqual(rows.first?.day, cal.startOfDay(for: local(9, 0)))
        XCTAssertEqual(rows.last?.day, cal.startOfDay(for: now))
        XCTAssertEqual(rows.last?.counts[12], 2)
        XCTAssertEqual(rows.last?.counts[0], 1)
        XCTAssertEqual(rows.first?.counts[23], 1, "a train at 23:59 local is that day, not the next one in UTC")
        XCTAssertEqual(rows.flatMap(\.counts).reduce(0, +), 4, "01-08 is outside the 7 days")
        XCTAssertTrue(rows.allSatisfy { $0.counts.count == 24 })
    }

    // MARK: timeline and selection

    func testSegmentFractionsAndCurrentRun() {
        let from = local(15, 0), end = local(15, 12)
        let r = run(1, at: local(15, 3), minutes: 120)
        let s = TrainDashStats.segment(r, from: from, now: end)
        XCTAssertEqual(s.start, 0.25, accuracy: 1e-9)
        XCTAssertEqual(s.end, 5.0 / 12, accuracy: 1e-9)
        // a train out since before the range starts at 0; one still out ends at now
        let live = run(2, at: local(14, 22), minutes: nil, outcome: .onTheRoad)
        let ls = TrainDashStats.segment(live, from: from, now: end)
        XCTAssertEqual(ls.start, 0)
        XCTAssertEqual(ls.end, 1)

        let done = [run(1, at: local(15, 3)), run(2, at: local(15, 5), outcome: .failed)]
        XCTAssertEqual(TrainDashStats.currentRun(done)?.number, 2, "no train out: the last one that left")
        XCTAssertEqual(TrainDashStats.currentRun(done + [live])?.number, 2, "the one on the road wins")
        XCTAssertEqual(TrainDashStats.defaultSelection(done + [live])?.number, 2)
        XCTAssertEqual(TrainDashStats.currentRun([])?.number, nil)
    }
}
