import Foundation
import XCTest
@testable import WaitBoardCore

final class WatchFilterTests: XCTestCase {
    func testOnlyJobDirectoriesAndStateFilesCanChangeTheSessions() {
        for path in ["abc", "abc/", "abc/state.json"] { XCTAssertTrue(SessionLoader.reads(path), path) }
        for path in ["abc/timeline.jsonl", "abc/state.json.tmp", "abc/tmp/state.json", "abc/tmp/out.log"] { XCTAssertFalse(SessionLoader.reads(path), path) }
    }

    func testReloadSaysWhetherAnythingChanged() throws {
        let jobs = NSTemporaryDirectory() + "wb-reload-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: jobs) }
        try FileManager.default.createDirectory(atPath: jobs + "/a", withIntermediateDirectories: true)
        try #"{"state":"working","name":"one"}"#.write(toFile: jobs + "/a/state.json", atomically: true, encoding: .utf8)
        let engine = Engine(client: GitHubClient(transport: MockTransport(), tokenSource: { "t" }, usage: UsageMeter(history: History(path: jobs + "/h.sqlite"))),
                            history: History(path: jobs + "/h.sqlite"), loader: SessionLoader(jobsDir: jobs))
        XCTAssertTrue(engine.reloadSessions())
        XCTAssertFalse(engine.reloadSessions())
        // same size, rewritten
        try #"{"state":"working","name":"two"}"#.write(toFile: jobs + "/a/state.json", atomically: true, encoding: .utf8)
        XCTAssertTrue(engine.reloadSessions())
        XCTAssertEqual(engine.loadedSessions().sessions.map(\.name), ["two"])
    }

    func testMemoComputesAgainOnlyWhenTheStampChanges() {
        let memo = Memo<String, Int>(limit: 2)
        var runs = 0
        func ask(_ key: String, _ stamp: String) -> Int { memo.value(for: key, stamp: stamp) { runs += 1; return runs } }
        XCTAssertEqual([ask("a", "x"), ask("a", "x"), ask("a", "y"), ask("a", "y")], [1, 1, 2, 2])
    }
}
