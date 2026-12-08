import XCTest
@testable import WaitBoardCore
@testable import WaitBoardHost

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

/// Branch names and prefixes come from a file in someone else's repo; they must not steer a token-carrying request elsewhere.
final class TrainUntrustedNameTests: LocalizedTestCase {
    let hostile = ["../../user", "a?x=1", "a#b", "has space", "a&b=c", "/abs", "trail/", "a//b", "..", String(repeating: "a", count: 101), "x\ny"]

    func testEncodersLeaveNothingThatCanChangeThePath() {
        for name in hostile {
            let c = URLSafety.component(name), b = URLSafety.branchPath(name)
            XCTAssertTrue(c.unicodeScalars.allSatisfy { "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~%".unicodeScalars.contains($0) }, "\(name) -> \(c)")
            XCTAssertFalse(b.contains("?") || b.contains("#") || b.contains("&") || b.contains(" "), "\(name) -> \(b)")
        }
        XCTAssertEqual(URLSafety.component("a?x=1"), "a%3Fx%3D1")
        XCTAssertEqual(URLSafety.component("a#b"), "a%23b")
        XCTAssertEqual(URLSafety.component("has space"), "has%20space")
        XCTAssertEqual(URLSafety.branchPath("feat/x y"), "feat/x%20y")
    }

    func testRequestPathsAreCheckedBeforeSending() {
        for bad in ["repos/a/b/branches/../../user", "repos/a/b/branches/a?x=1#f", "repos/a/b/x y", "repos//a", "repos/a/b/./c", "repos/a/b?q=a b"] {
            XCTAssertFalse(URLSafety.isSafeAPIPath(bad), bad)
        }
        XCTAssertTrue(URLSafety.isSafeAPIPath("repos/a/b/contents/.github/merge-train.json"))
        XCTAssertTrue(URLSafety.isSafeAPIPath("repos/a/b/pulls?state=open&base=main&per_page=100&page=1"))
        XCTAssertTrue(URLSafety.isSafeAPIPath(Backfill.listPath(repo: "a/b", since: t0)))
        let mock = MockTransport()
        let gh = GitHubClient(transport: mock, tokenSource: { "tok" })
        XCTAssertThrowsError(try gh.rest("repos/a/b/branches/../../user"))
        XCTAssertTrue(mock.requests.isEmpty, "nothing was sent")
    }

    func testConfigWithOddNamesIsInvalidAndNothingIsRequested() throws {
        for name in hostile {
            XCTAssertFalse(TrainConfig(repo: "a/b", base: name).isValid, "base \(name)")
            XCTAssertFalse(TrainConfig(repo: "a/b", deployBranch: name).isValid, "deploy \(name)")
        }
        XCTAssertFalse(TrainConfig(repo: "a/b", trainBranchPrefix: "../x").isValid)
        XCTAssertTrue(TrainConfig(repo: "a/b", base: "release/1.2", trainBranchPrefix: "train/", deployBranch: "deploy-prod").isValid)
        XCTAssertTrue(TrainConfig(repo: "a/b", deployBranch: nil).isValid)
        let mock = MockTransport()
        let gh = GitHubClient(transport: mock, tokenSource: { "tok" })
        let d = try TrainFetcher.fetch(client: gh, config: TrainConfig(repo: "a/b", deployBranch: "../../user"), previous: nil, now: t0).get()
        XCTAssertTrue(mock.requests.isEmpty)
        XCTAssertTrue(d.configInvalid && !d.readable)
        let row = TrainStatusBuilder.rows([d], now: t0, prefs: Prefs())[0]
        XCTAssertTrue(row.unreadable)
        XCTAssertEqual(row.text, ".github/merge-train.json 的列車設定無效")
    }

    func testAnEncodedBranchNeverEscapesItsSegment() throws {
        let mock = MockTransport()
        mock.replies = [HTTPReply(status: 200, headers: [:], body: Data("[]".utf8)), HTTPReply(status: 404, headers: [:], body: Data("{}".utf8)), HTTPReply(status: 200, headers: [:], body: Data("[]".utf8))]
        let gh = GitHubClient(transport: mock, tokenSource: { "tok" })
        // a legitimate but unusual name still works
        _ = try TrainFetcher.fetch(client: gh, config: TrainConfig(repo: "a/b", deployBranch: "rel_1.2/prod"), previous: nil, now: t0).get()
        XCTAssertEqual(mock.requests[1].url?.path, "/repos/a/b/branches/rel_1.2/prod")
    }
}
