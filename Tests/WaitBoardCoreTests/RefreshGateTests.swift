import XCTest
@testable import WaitBoardCore

final class RefreshGateTests: XCTestCase {
    func testBackgroundPollsStayHidden() {
        let gate = RefreshGate()
        XCTAssertFalse(gate.take())
        XCTAssertFalse(gate.take())
    }

    func testArmedPollIsShownOnceThenHidden() {
        let gate = RefreshGate()
        gate.arm()
        XCTAssertTrue(gate.take())
        XCTAssertFalse(gate.take())
    }

    func testArmingTwiceStillShowsOnePoll() {
        let gate = RefreshGate()
        gate.arm()
        gate.arm()
        XCTAssertTrue(gate.take())
        XCTAssertFalse(gate.take())
    }

    func testQuickPollIsHeldForMinimumTime() {
        XCTAssertEqual(RefreshGate.remainingVisible(elapsed: 0.2), 0.4, accuracy: 0.0001)
        XCTAssertEqual(RefreshGate.remainingVisible(elapsed: 3), 0)
    }

    func testSpinnerHasAnUpperBound() {
        XCTAssertEqual(RefreshGate.maximumVisible, 8)
        XCTAssertGreaterThan(RefreshGate.maximumVisible, RefreshGate.minimumVisible)
    }
}
