import XCTest
@testable import WaitBoardCore

final class WaitFilesTests: XCTestCase {
    // MARK: files

    func testStateRoundTripAndFreshness() throws {
        let path = NSTemporaryDirectory() + "waitboard-state-\(UUID().uuidString).json"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let s = WaitState(updatedAt: t0, pollInterval: 15, pid: 42, runs: [waitRun(status: "completed", conclusion: "failure", failed: ["a"])], prs: [waitPR(.init(pass: 1))],
                          rate: .init(rest: .init(limit: 5000, remaining: 10, resetAt: t0), graphql: nil), waits: [.init(id: "x", status: "tracking")])
        try s.write(path: path)
        XCTAssertEqual(WaitState.read(path: path), s)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertFalse(text.lowercased().contains("token"))
        XCTAssertTrue(s.isFresh(now: t0.addingTimeInterval(170)))
        XCTAssertFalse(s.isFresh(now: t0.addingTimeInterval(190)))
        var slow = s; slow.pollInterval = 300
        XCTAssertTrue(slow.isFresh(now: t0.addingTimeInterval(350)), "a slow poll turn is not a stuck app")
        XCTAssertFalse(slow.isFresh(now: t0.addingTimeInterval(400)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()).filter { $0.contains((path as NSString).lastPathComponent) && $0.hasSuffix(".tmp") }, [], "no temp file left")
    }

    func testRequestStoreDropsExpiredAndKeepsTheRest() throws {
        let dir = NSTemporaryDirectory() + "waitboard-req-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = WaitRequestStore(directory: dir)
        let live = waitReq(.run, run: 1), dead = WaitRequest(kind: .run, repo: "a/b", run: 2, createdAt: t0.addingTimeInterval(-7200), expiresAt: t0.addingTimeInterval(-3600))
        try store.write(live); try store.write(dead)
        XCTAssertEqual(store.loadActive(now: t0).map(\.id), [live.id])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).count, 1, "the expired file is gone")
        store.remove(id: live.id)
        XCTAssertTrue(store.loadActive(now: t0).isEmpty)
    }
}
