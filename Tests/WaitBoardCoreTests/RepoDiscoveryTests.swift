import XCTest
@testable import WaitBoardCore

final class RepoDiscoveryTests: LocalizedTestCase {
    func testCandidatesSortedByPushAndArchivedDropped() {
        let json: [[String: Any]] = [
            ["full_name": "A/old", "pushed_at": "2026-01-01T00:00:00Z"],
            ["full_name": "A/new", "pushed_at": "2026-03-01T00:00:00Z"],
            ["full_name": "A/dead", "pushed_at": "2026-04-01T00:00:00Z", "archived": true],
            ["full_name": "A/never"],
        ]
        XCTAssertEqual(RepoDiscovery.parseCandidates(json).map(\.slug), ["A/new", "A/old", "A/never"])
        XCTAssertEqual(RepoDiscovery.parseCandidates("nope"), [])
    }

    func testFilterMatchesWordsAndSkipsListed() {
        let all = ["Acme/Widget", "Acme/Atlas", "Orbit/Gadget"].map { RepoCandidate(slug: $0, pushedAt: nil) }
        XCTAssertEqual(RepoDiscovery.filter(all, query: "acm atl", excluding: []).map(\.slug), ["Acme/Atlas"])
        XCTAssertEqual(RepoDiscovery.filter(all, query: "acme/", excluding: ["acme/widget"]).map(\.slug), ["Acme/Atlas"])
        XCTAssertEqual(RepoDiscovery.filter(all, query: "", excluding: []).count, 3)
    }

    func testPushedText() {
        let now = t0
        XCTAssertEqual(RepoDiscovery.pushedText(now.addingTimeInterval(-7300), now: now), "2 小時前")
        XCTAssertEqual(RepoDiscovery.pushedText(now.addingTimeInterval(-100_000), now: now), "昨天")
        XCTAssertEqual(RepoDiscovery.pushedText(now.addingTimeInterval(-3 * 86400 - 10), now: now), "3 天前")
        XCTAssertEqual(RepoDiscovery.pushedText(now.addingTimeInterval(-30), now: now), "1 分鐘前")
        XCTAssertEqual(RepoDiscovery.pushedText(nil), "—")
    }

    func testProbeReadsBranchPermissionAndConfig() {
        let mock = MockTransport()
        let file = #"{"content":"\#(Data(#"{"memberLabel":"queue"}"#.utf8).base64EncodedString())"}"#
        mock.replies = [HTTPReply(status: 200, headers: [:], body: Data(#"{"full_name":"Acme/Widget","default_branch":"trunk","permissions":{"push":true}}"#.utf8)),
                        HTTPReply(status: 200, headers: [:], body: Data(file.utf8))]
        let out = RepoDiscovery.probe(slug: "acme/widget", client: GitHubClient(transport: mock, tokenSource: { "t" }))
        guard case .ok(let info) = out else { return XCTFail("\(out)") }
        XCTAssertEqual(info.slug, "Acme/Widget")
        XCTAssertEqual(info.defaultBranch, "trunk")
        XCTAssertTrue(info.canPush)
        XCTAssertEqual(info.trainConfig?.memberLabel, "queue")
    }

    func testProbeWithoutConfigAndUnreadable() {
        let mock = MockTransport()
        mock.replies = [HTTPReply(status: 200, headers: [:], body: Data(#"{"default_branch":"main"}"#.utf8)), HTTPReply(status: 404, headers: [:], body: Data())]
        let gh = GitHubClient(transport: mock, tokenSource: { "t" })
        guard case .ok(let info) = RepoDiscovery.probe(slug: "Acme/Widget", client: gh) else { return XCTFail() }
        XCTAssertNil(info.trainConfig)
        XCTAssertFalse(info.canPush)
        mock.replies = [HTTPReply(status: 404, headers: [:], body: Data())]
        XCTAssertEqual(RepoDiscovery.probe(slug: "Acme/Nope", client: gh), .notFound)
        mock.replies = [HTTPReply(status: 403, headers: [:], body: Data())]
        XCTAssertEqual(RepoDiscovery.probe(slug: "Acme/Private", client: gh), .notFound)
        mock.replies = [HTTPReply(status: 500, headers: [:], body: Data())]
        XCTAssertEqual(RepoDiscovery.probe(slug: "Acme/X", client: gh), .failed(.http(500)))
    }

    func testWatchedListOrigins() {
        let e = WatchedRepoList.entries(watched: ["A/auto", "A/Hand"], extra: ["a/hand"])
        XCTAssertEqual(e.map(\.origin), [.auto, .manual])
    }

    func testAddAndRemoveWatchedRepo() {
        var p = Prefs()
        p.removedRepos = ["A/back"]
        p = WatchedRepoList.adding("a/back", to: p)
        XCTAssertEqual(p.extraRepos, ["a/back"])
        XCTAssertTrue(p.removedRepos.isEmpty)
        XCTAssertEqual(WatchedRepoList.adding("A/BACK", to: p).extraRepos.count, 1)
        p = WatchedRepoList.removing("A/back", from: p)
        XCTAssertTrue(p.extraRepos.isEmpty)
        XCTAssertEqual(p.removedRepos, ["A/back"])
        XCTAssertEqual(WatchedRepoList.removing("a/BACK", from: p).removedRepos.count, 1)
    }

    func testTrainListDetectedNotRemovable() {
        let manual = [TrainConfig(repo: "Acme/Widget"), TrainConfig(repo: "Acme/Both")]
        let e = TrainList.entries(detected: ["Orbit/Builder", "acme/both"], manual: manual)
        XCTAssertEqual(e.map(\.repo), ["Orbit/Builder", "Acme/Widget", "Acme/Both"])
        XCTAssertEqual(e.map(\.removable), [false, true, true])
        XCTAssertTrue(TrainList.isListed("ORBIT/builder", detected: ["Orbit/Builder"], manual: []))
        XCTAssertFalse(TrainList.isListed("A/b", detected: [], manual: manual))
    }

    func testTrainConfigNeedsAllFields() {
        XCTAssertNotNil(TrainList.config(repo: "A/b", member: "queue", failed: "bounced", prefix: "train:"))
        XCTAssertNil(TrainList.config(repo: "A/b", member: " ", failed: "x", prefix: "y"))
        XCTAssertNil(TrainList.config(repo: "nope", member: "a", failed: "b", prefix: "c"))
    }

    func testFailureTextExplainsReason() {
        let nf = RepoDiscovery.failureText(nil, slug: "A/b", account: "me")
        XCTAssertEqual(nf.title, "找不到或沒有權限：A/b")
        XCTAssertTrue(nf.detail.contains("gh 帳號 me"))
        XCTAssertTrue(RepoDiscovery.failureText(.notLoggedIn, slug: "A/b", account: "me").detail.contains("gh auth login"))
        XCTAssertTrue(RepoDiscovery.failureText(.http(502), slug: "A/b", account: "me").title.contains("502"))
    }
}
