import XCTest
@testable import WaitBoardCore

final class TrainStallTests: LocalizedTestCase {
    func stalled(_ d: TrainData, minutes: Int = 20) -> Bool { TrainLogic.isStalled(d, now: t0, minutes: minutes) }

    func testPassengersWithNoActivityForLongerThanTheThresholdStall() {
        XCTAssertTrue(stalled(data(passengers: [101], comment: 32 * 60, passengerAge: 40 * 60)))
        XCTAssertFalse(stalled(data(passengers: [101], comment: 5 * 60, passengerAge: 40 * 60)), "a train comment 5 minutes ago is activity")
        XCTAssertFalse(stalled(data(passengers: [101], passengerAge: 10 * 60)))
    }

    func testNobodyWaitingNeverStalls() {
        XCTAssertFalse(stalled(data(release: 5 * 3600)))
        XCTAssertFalse(stalled(data(train: true, passengers: [], ci: TrainCI(done: 4, total: 4, failed: 0), trainAge: 3 * 3600)), "deploying: not this alarm")
    }

    func testRunningCIIsNotAStallHoweverLongItTakes() {
        let slow = data(train: true, passengers: [101, 102], ci: TrainCI(done: 2, total: 9, failed: 0), trainAge: 2 * 3600, comment: 2 * 3600, passengerAge: 2 * 3600)
        XCTAssertFalse(stalled(slow))
    }

    func testGreenForLongerThanTheThresholdWithoutMergingStalls() {
        let finished = t0.addingTimeInterval(-25 * 60)
        let d = data(train: true, passengers: [101, 102], ci: TrainCI(done: 4, total: 4, failed: 0, finishedAt: finished), trainAge: 40 * 60, comment: 40 * 60, passengerAge: 40 * 60)
        XCTAssertTrue(stalled(d))
        XCTAssertFalse(stalled(d, minutes: 30), "the threshold is the setting")
        var fresh = d
        fresh.ci = TrainCI(done: 4, total: 4, failed: 0, finishedAt: t0.addingTimeInterval(-5 * 60))
        XCTAssertFalse(stalled(fresh), "CI went green 5 minutes ago: the integrator may simply not have ticked yet")
    }

    func testRedCINobodyJudgesStalls() {
        let d = data(train: true, passengers: [101, 102], ci: TrainCI(done: 4, total: 4, failed: 1, finishedAt: t0.addingTimeInterval(-30 * 60)), trainAge: 30 * 60, comment: 40 * 60, passengerAge: 40 * 60)
        XCTAssertTrue(stalled(d))
    }

    func testUnreadableRepoNeverStalls() {
        var d = data(passengers: [101], passengerAge: 5 * 3600)
        d.readable = false
        XCTAssertFalse(stalled(d))
    }

    func testLastActivityIsTheNewestSign() {
        let d = data(train: true, passengers: [101], ci: TrainCI(done: 1, total: 1, failed: 0, finishedAt: t0.addingTimeInterval(-120)), trainAge: 600, release: 7200, comment: 300, passengerAge: 900)
        XCTAssertEqual(TrainLogic.lastActivity(d), t0.addingTimeInterval(-120))
        XCTAssertNil(TrainLogic.lastActivity(TrainData(repo: "a/b", fetchedAt: t0)))
    }
}

final class TrainNotifyTests: LocalizedTestCase {
    func board(_ d: TrainData) -> BoardState {
        var b = BoardState(updatedAt: t0)
        b.trainStatus = TrainStatusBuilder.rows([d], now: t0, prefs: Prefs())
        return b
    }
    let stalledData = data(passengers: [101], comment: 32 * 60, passengerAge: 40 * 60)

    func testOneNoticePerStallAndANewOneAfterRecovery() {
        let engine = NotifyEngine(store: MemoryNotifiedStore())
        let prefs = Prefs()
        let first = engine.evaluate(board: board(stalledData), now: t0, prefs: prefs)
        XCTAssertEqual(first.map(\.kind), [.trainStalled])
        XCTAssertEqual(first[0].title, "合併列車停擺 · Widget")
        XCTAssertTrue(first[0].body.contains("整合器可能停了"))
        XCTAssertTrue(engine.evaluate(board: board(stalledData), now: t0.addingTimeInterval(60), prefs: prefs).isEmpty, "still stalled: no second notice")
        var moving = stalledData
        moving.lastComment = t0.addingTimeInterval(-30)
        XCTAssertTrue(engine.evaluate(board: board(moving), now: t0.addingTimeInterval(120), prefs: prefs).isEmpty)
        XCTAssertEqual(engine.evaluate(board: board(stalledData), now: t0.addingTimeInterval(180), prefs: prefs).map(\.kind), [.trainStalled], "recovered, then stalled again")
    }

    func testSwitchOffQuietHoursAndPauseAreHonoured() {
        var off = Prefs(); off.notifyTrainStall = false
        XCTAssertTrue(NotifyEngine(store: MemoryNotifiedStore()).evaluate(board: board(stalledData), now: t0, prefs: off).isEmpty)
        var quiet = Prefs(); quiet.quietStartMinute = 0; quiet.quietEndMinute = 1440
        XCTAssertTrue(NotifyEngine(store: MemoryNotifiedStore()).evaluate(board: board(stalledData), now: t0, prefs: quiet).isEmpty, "quiet hours let only failures through")
        var paused = Prefs(); paused.mutedUntil = t0.addingTimeInterval(3600)
        XCTAssertTrue(NotifyEngine(store: MemoryNotifiedStore()).evaluate(board: board(stalledData), now: t0, prefs: paused).isEmpty)
    }

    func testTwoReposAreAnnouncedSeparately() {
        var other = stalledData
        other.repo = "Acme/Gadget"
        var b = BoardState(updatedAt: t0)
        b.trainStatus = TrainStatusBuilder.rows([stalledData, other], now: t0, prefs: Prefs())
        XCTAssertEqual(NotifyEngine(store: MemoryNotifiedStore()).evaluate(board: b, now: t0, prefs: Prefs()).count, 2)
    }
}
