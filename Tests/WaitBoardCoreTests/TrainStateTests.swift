import XCTest
@testable import WaitBoardCore

final class TrainStateTests: LocalizedTestCase {
    func testStateFileCarriesTrainsAndOlderFilesStillDecode() throws {
        let dir = NSTemporaryDirectory() + "wb-train-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let rows = Demo.trainStatus(now: t0)
        let trains = rows.map { WaitState.Train($0, data: nil) }
        try WaitState(updatedAt: t0, pollInterval: 15, trains: trains).write(path: dir + "/state.json")
        let back = try XCTUnwrap(WaitState.read(path: dir + "/state.json"))
        XCTAssertEqual(back.trains, trains)
        XCTAssertEqual(back.trains.map(\.stalled), [true, false, false])
        XCTAssertEqual(back.trains[1].phase, "ci")
        XCTAssertEqual([back.trains[1].ciDone, back.trains[1].ciTotal], [6, 9])
        let old = #"{"version":1,"updatedAt":"2027-01-15T08:00:00Z","pollInterval":15,"runs":[],"prs":[],"rate":{},"waits":[]}"#
        try Data(old.utf8).write(to: URL(fileURLWithPath: dir + "/old.json"))
        XCTAssertEqual(WaitState.read(path: dir + "/old.json")?.trains, [])
    }

    func testTrainCommandPrintsAndFiltersWithoutTheNetwork() throws {
        let dir = NSTemporaryDirectory() + "wb-train-cli-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let rows = Demo.trainStatus(now: t0)
        try WaitState(updatedAt: t0, pollInterval: 15, trains: rows.map { WaitState.Train($0, data: nil) }).write(path: dir + "/state.json")
        let text = TrainCLI.describe(WaitState.Train(rows[0], data: nil), now: t0)
        XCTAssertTrue(text.contains("acme/gadget: waiting  STALLED"), text)
        XCTAssertTrue(text.contains("driver: train-bot") && text.contains("waiting: 2"), text)
        XCTAssertEqual(TrainCLI.main(["--repo", "acme/widget"], statePath: dir + "/state.json", now: t0), 0)
        XCTAssertEqual(TrainCLI.main(["--repo", "nobody/none"], statePath: dir + "/state.json", now: t0), 1)
        XCTAssertEqual(TrainCLI.main([], statePath: dir + "/missing.json", now: t0), 1)
        XCTAssertEqual(TrainCLI.main(["--bogus"], statePath: dir + "/state.json", now: t0), WaitExit.usage)
    }
}
