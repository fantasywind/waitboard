import XCTest
@testable import WaitBoardCore

/// A clock the tests move by hand.
final class ManualClock {
    private(set) var now: TimeInterval = 0
    private var jobs: [(id: Int, at: TimeInterval, work: () -> Void)] = []
    private var next = 0

    var schedule: HoverSchedule {
        { [unowned self] delay, work in
            self.next += 1
            let id = self.next
            self.jobs.append((id, self.now + delay, work))
            return { [weak self] in self?.jobs.removeAll { $0.id == id } }
        }
    }

    func advance(_ seconds: TimeInterval) {
        let target = now + seconds
        while let due = jobs.filter({ $0.at <= target }).min(by: { $0.at < $1.at }) {
            jobs.removeAll { $0.id == due.id }
            now = due.at
            due.work()
        }
        now = target
    }
}

final class HoverTests: LocalizedTestCase {
    var clock = ManualClock()
    var events: [String?] = []
    lazy var hover = HoverIntent<String>(schedule: clock.schedule) { [unowned self] in self.events.append($0) }

    func testOpensAfterTheDelayOnly() {
        hover.row("a", inside: true)
        clock.advance(0.29)
        XCTAssertNil(hover.shown)
        clock.advance(0.02)
        XCTAssertEqual(hover.shown, "a")
        XCTAssertEqual(events, ["a"])
    }

    func testPassingOverARowOpensNothing() {
        hover.row("a", inside: true)
        clock.advance(0.1)
        hover.row("a", inside: false)
        clock.advance(1)
        XCTAssertNil(hover.shown)
        XCTAssertTrue(events.isEmpty)
    }

    func testMovingToAnotherRowSwitchesAtOnce() {
        hover.row("a", inside: true); clock.advance(0.4)
        hover.row("a", inside: false)
        hover.row("b", inside: true)
        XCTAssertEqual(hover.shown, "b", "no second delay while a pop-up is open")
        clock.advance(1)
        XCTAssertEqual(events, ["a", "b"], "the pending close was cancelled by entering b")
    }

    func testClosesAfterLeavingRowAndPopup() {
        hover.row("a", inside: true); clock.advance(0.4)
        hover.row("a", inside: false)
        clock.advance(0.29)
        XCTAssertEqual(hover.shown, "a", "grace period")
        clock.advance(0.02)
        XCTAssertNil(hover.shown)
        XCTAssertEqual(events, ["a", nil])
    }

    func testReachingThePopupInsideTheGraceKeepsItOpen() {
        hover.row("a", inside: true); clock.advance(0.4)
        hover.row("a", inside: false)
        clock.advance(0.2)
        hover.popup(inside: true)
        clock.advance(5)
        XCTAssertEqual(hover.shown, "a", "the pointer is in the pop-up")
        hover.popup(inside: false)
        clock.advance(0.31)
        XCTAssertNil(hover.shown)
    }

    func testReturningToTheRowCancelsTheClose() {
        hover.row("a", inside: true); clock.advance(0.4)
        hover.row("a", inside: false)
        clock.advance(0.2)
        hover.row("a", inside: true)
        clock.advance(5)
        XCTAssertEqual(hover.shown, "a")
        XCTAssertEqual(events, ["a"], "re-entering the open row opens nothing new")
    }

    func testResetClosesAndForgets() {
        hover.row("a", inside: true); clock.advance(0.4)
        hover.reset()
        XCTAssertNil(hover.shown)
        hover.row("b", inside: true)
        clock.advance(0.2)
        XCTAssertNil(hover.shown, "after a reset the open delay applies again")
    }

    func testAdoptedPopupClosesOnceThePointerHasTouchedAndLeft() {
        hover.adopt("a")
        clock.advance(5)
        XCTAssertEqual(hover.shown, "a", "nothing to close it until the pointer is involved")
        hover.row("x", inside: true); hover.row("x", inside: false)
        clock.advance(0.31)
        XCTAssertNil(hover.shown)
    }
}
