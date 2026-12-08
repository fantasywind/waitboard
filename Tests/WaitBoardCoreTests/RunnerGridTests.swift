import XCTest
@testable import WaitBoardCore

final class RunnerGridTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testDemoOrganizationsKeepTheirOrder() {
        let orgs = RunnerGrid.orgs(Demo.board(now: now))
        XCTAssertEqual(orgs.map(\.org), ["Acme", "Globex", "Initech"])
    }

    func testCellsAreGroupedByArchitectureAndSortedBusyFirst() {
        let acme = RunnerGrid.orgs(Demo.board(now: now))[0]
        XCTAssertEqual(acme.lanes.map(\.arch), ["x64", "ARM64"])
        XCTAssertEqual(acme.lanes[0].cells.map(\.state), [.busy, .busy, .busy])
        XCTAssertEqual(acme.lanes[0].cells.first?.job?.repo, "web-app")
        // idle before offline inside the lane
        XCTAssertEqual(acme.lanes[1].cells.map(\.name), ["spare-linux", "spare-macos"])
        XCTAssertEqual(acme.lanes[1].cells.map(\.state), [.idle, .offline])
        XCTAssertEqual(acme.lanes[1].online, 1)
        XCTAssertEqual(acme.lanes[1].offline, 1)
        XCTAssertEqual(acme.busy, 3)
        XCTAssertEqual(acme.online, 4)
    }

    func testQueueAttentionOnlyPastTheThreshold() {
        let orgs = RunnerGrid.orgs(Demo.board(now: now))
        XCTAssertEqual(orgs[0].queued, 7)
        XCTAssertTrue(orgs[0].queueNeedsAttention)
        XCTAssertEqual(orgs[1].queued, 0)
        XCTAssertFalse(orgs[1].queueNeedsAttention)
    }

    func testRefusedRunnerListFallsBackToEstimatedCells() {
        let initech = RunnerGrid.orgs(Demo.board(now: now))[2]
        XCTAssertTrue(initech.accessDenied)
        XCTAssertTrue(initech.isEstimated)
        XCTAssertTrue(initech.lanes.allSatisfy { $0.cells.allSatisfy { $0.state.isEstimated && $0.name.isEmpty } })
        XCTAssertEqual(initech.lanes.reduce(0) { $0 + $1.cells.count }, (Demo.board(now: now).runnerHistory["Initech"]?.estimatedNow ?? []).reduce(0) { $0 + $1.total })
    }

    func testBusyCountMatchesTheGroupRow() {
        let board = Demo.board(now: now)
        let globex = RunnerGrid.orgs(board)[1]
        XCTAssertEqual(globex.lanes.count, 1)
        XCTAssertEqual(globex.lanes[0].cells.count, 5)
        XCTAssertEqual(globex.lanes[0].busy, 1)
        XCTAssertEqual(globex.lanes[0].cells.first?.state, .busy)
    }

    func testHiddenArchitectureIsNotListed() {
        var board = Demo.board(now: now)
        board.runners.removeAll { $0.id == "r2" }
        let acme = RunnerGrid.orgs(board)[0]
        XCTAssertEqual(acme.lanes.map(\.arch), ["x64"])
    }

    func testEmptyBoardHasNoCards() {
        XCTAssertTrue(RunnerGrid.orgs(BoardState(updatedAt: now)).isEmpty)
    }

    func testSlotOfRepoFallsBackToTheGreySlot() {
        XCTAssertEqual(RunnerGrid.slot(of: "x", in: nil), Gantt.paletteSize)
    }
}
