import XCTest
@testable import WaitBoardCore
import WaitBoardHost

final class RunnerContinuityTests: XCTestCase {
    private var directory = ""

    override func setUpWithError() throws {
        directory = NSTemporaryDirectory() + "wb-runners-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: directory) }

    private func engine(_ transport: HTTPTransport, name: String) -> Engine {
        Engine(client: GitHubClient(transport: transport, tokenSource: { "t" }), history: History(path: directory + "/\(name).sqlite"),
               loader: SessionLoader(jobsDir: directory + "/jobs"), prefs: Prefs())
    }

    private func transport(status: Int) -> RoutedTransport {
        let t = RoutedTransport()
        t.route = { _ in
            HTTPReply(status: status, headers: [:], body: Data(#"{"runners":[{"id":1,"name":"r1","status":"online","busy":true,"labels":[{"name":"self-hosted"},{"name":"X64"}]}]}"#.utf8))
        }
        return t
    }

    private func view(runners: [ActionRunner]) -> EngineView {
        let holder = engine(transport(status: 200), name: "holder-\(UUID().uuidString)")
        holder.queue = QueueSnapshot(jobs: [], runners: runners, runnerOrgsDenied: [], fetchedAt: t0)
        holder.knownArchs = ["Acme": []]
        return holder.exportView(now: t0)
    }

    func testAFollowerReadsTheRunnersItsViewLacksAndRecordsThem() {
        let follower = engine(transport(status: 200), name: "f")
        follower.mode = .follower
        follower.applyView(view(runners: []), now: t0)
        XCTAssertTrue(follower.readRunnersAsFollower(now: t0))
        XCTAssertEqual(follower.board(now: t0).runners.map(\.total), [1])
        XCTAssertFalse(follower.history.runnerCounts(org: "Acme", since: t0.addingTimeInterval(-60)).isEmpty)
        follower.applyView(view(runners: []), now: t0)
        XCTAssertEqual(follower.board(now: t0).runners.map(\.total), [1], "an empty view takes nothing away")
    }

    func testRunnersThatCannotBeReadKeepTheLastAnswerWithItsTimeAndReason() {
        let follower = engine(transport(status: 500), name: "f")
        follower.mode = .follower
        follower.applyView(view(runners: [makeRunner(1, name: "r1", busy: false)]), now: t0)
        follower.applyView(view(runners: []), now: t0.addingTimeInterval(60))
        follower.readRunnersAsFollower(now: t0.addingTimeInterval(60))
        let row = follower.board(now: t0.addingTimeInterval(60)).runners.first
        XCTAssertEqual(row?.total, 1)
        XCTAssertEqual(row?.problem, "GitHub could not be read")
        XCTAssertEqual(row?.asOf, t0)
    }

    func testAHandoffCannotWriteOffAnOrganizationThatHasRunners() {
        let mine = engine(transport(status: 200), name: "f")
        mine.history.recordRunnerCount(org: "Acme", arch: "x64", online: 1, busy: 0, at: t0)
        var state = engine(transport(status: 200), name: "h").exportState(now: t0)
        state.runnerOrgsGone = ["Acme", "someone"]
        mine.importState(state, now: t0)
        XCTAssertEqual(mine.runnerOrgsGone, ["someone"])
    }
}
