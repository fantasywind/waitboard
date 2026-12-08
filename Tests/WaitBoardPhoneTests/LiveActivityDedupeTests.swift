import XCTest
@testable import WaitBoardPhone
import WaitBoardActivity
import WaitBoardCore

final class LiveActivityDedupeTests: XCTestCase {
    private func state(start: TimeInterval, update: TimeInterval) -> LiveActivityState {
        LiveActivityState(rows: [LiveRow(rowId: "a", repo: "api", ref: "#1", phase: .running, done: 1, total: 2)], waiting: 1, fastestEtaAt: nil,
                          startedAt: Date(timeIntervalSince1970: start), updatedAt: Date(timeIntervalSince1970: update))
    }
    private typealias C = LiveActivityDedupe.Candidate<Int>

    func testKeepsTheNewestStartOfTheCard() {
        XCTAssertEqual(LiveActivityDedupe.losers([C(id: 1, state: state(start: 100, update: 500)), C(id: 2, state: state(start: 200, update: 210))]), [1])
    }
    func testTiesGoToTheLaterUpdate() {
        XCTAssertEqual(LiveActivityDedupe.losers([C(id: 1, state: state(start: 100, update: 300)), C(id: 2, state: state(start: 100, update: 200))]), [2])
    }
    func testAnUnreadableCardIsEndedOnceAReadableOneIsKept() {
        XCTAssertEqual(LiveActivityDedupe.losers([C(id: 1, state: state(start: 1, update: 1)), C(id: 3, state: nil)]), [3])
        XCTAssertEqual(Set(LiveActivityDedupe.losers([C(id: 3, state: nil), C(id: 1, state: state(start: 1, update: 1)), C(id: 4, state: nil), C(id: 2, state: state(start: 5, update: 1))])), [1, 3, 4])
    }
    func testNothingIsEndedWhileNoCardCanBeRead() {
        XCTAssertEqual(LiveActivityDedupe.losers([C(id: 1, state: nil), C(id: 2, state: nil)]), [], "no key yet: the cards are not lost")
        XCTAssertEqual(LiveActivityDedupe.losers([C(id: 1, state: nil)]), [])
    }
    func testThreeCopiesLeaveOne() {
        let l = LiveActivityDedupe.losers([C(id: 1, state: state(start: 1, update: 1)), C(id: 2, state: state(start: 3, update: 1)), C(id: 3, state: state(start: 2, update: 1))])
        XCTAssertEqual(Set(l), [1, 3])
    }
}
