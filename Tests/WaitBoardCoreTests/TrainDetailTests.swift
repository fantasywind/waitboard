import XCTest
@testable import WaitBoardCore
@testable import WaitBoardHost

final class TrainDetailTests: XCTestCase {
    private func run(_ n: Int, removed: [Int] = [], reason: String? = nil, members: [Int] = [], ago: TimeInterval, seconds: TimeInterval) -> TrainRun {
        TrainRun(repo: "Acme/Widget", number: n, title: "train", url: "", startedAt: t0.addingTimeInterval(-ago), endedAt: t0.addingTimeInterval(seconds - ago),
                 outcome: removed.isEmpty ? .landed : .failed,
                 members: members.map { TrainRunMember(number: $0, title: "Logged \($0)", author: "ann", url: "", merged: true) }, removed: removed, reason: reason)
    }

    private func make(_ d: TrainData, runs: [TrainRun] = [], previous: BoardSummary? = nil, now: Date = t0) -> TrainDetail {
        TrainDetail.make(d, config: TrainConfig(repo: "Acme/Widget"), runs: runs, cached: { _ in nil }, previous: previous, now: now)
    }

    private func summary(_ detail: TrainDetail, at: Date) -> BoardSummary { BoardSummary(updatedAt: at, details: [detail]) }

    func testWaitingSinceIsOnlyClaimedForWhatWasSeenArriving() {
        let first = make(data(passengers: [101]))
        XCTAssertNil(first.waitingPRs[0].waitingSince, "already there at the first look")
        let second = make(data(passengers: [101, 102]), previous: summary(first, at: t0), now: t0.addingTimeInterval(60))
        XCTAssertNil(second.waitingPRs[0].waitingSince)
        XCTAssertEqual(second.waitingPRs[1].waitingSince, t0.addingTimeInterval(60))
        let third = make(data(passengers: [102, 103]), previous: summary(second, at: t0.addingTimeInterval(60)), now: t0.addingTimeInterval(7200))
        XCTAssertEqual(third.waitingPRs[0].waitingSince, t0.addingTimeInterval(60), "kept across a gap")
        XCTAssertNil(third.waitingPRs[1].waitingSince, "joined while nobody looked")
    }

    func testRemovedPRsCarryTheReasonOfTheNewestTrainThatSentThemBack() {
        let detail = make(data(removed: [101]), runs: [run(1, removed: [101], reason: "old", ago: 7200, seconds: 60),
                                                       run(2, removed: [101], reason: "lint failed", ago: 3600, seconds: 60)])
        XCTAssertEqual(detail.removedPRs[0].reason, "lint failed")
    }

    func testMembersTakeTitlesFromTheLogAndTripsRunOldestFirst() {
        let detail = make(data(train: true, members: [101, 102], passengers: [102], ci: TrainCI(done: 1, total: 3, failed: 0)),
                          runs: [run(120, members: [101], ago: 100, seconds: 50), run(119, ago: 9000, seconds: 600)])
        XCTAssertEqual(detail.members.map(\.title), ["Logged 101", "PR 102"])
        XCTAssertEqual(detail.members.map(\.merged), [true, false])
        XCTAssertEqual(detail.checks, TrainDetail.Checks(done: 1, total: 3, failed: 0))
        XCTAssertEqual(detail.recentTrips.map(\.number), [119, 120])
        XCTAssertEqual(detail.deployBranch, "staging")
    }

    func testJSONAddsTheDetailKeysWithoutTouchingTheOldOnes() throws {
        let detail = make(data(passengers: [101]))
        let train = WaitState.Train(repo: "Acme/Widget", phase: "waiting")
        let text = TrainCLI.jsonText([train], estimates: [:], details: ["acme/widget": detail])
        let row = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])?.first)
        XCTAssertEqual(row["repo"] as? String, "Acme/Widget")
        XCTAssertEqual(row["waiting"] as? Int, 0)
        XCTAssertEqual((row["waitingPRs"] as? [[String: Any]])?.first?["number"] as? Int, 101)
        let bare = TrainCLI.jsonText([train], estimates: [:])
        XCTAssertFalse(bare.contains("waitingPRs"))
    }
}
