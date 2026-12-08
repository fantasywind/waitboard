import XCTest
@testable import WaitBoardCore

final class EngineModeTests: XCTestCase {
    private func engine(_ transport: HTTPTransport = URLRouteTransport(), prefs: Prefs = Prefs(), source: WatchSource? = nil) -> (Engine, String) {
        let dir = NSTemporaryDirectory() + "wb-mode-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let e = Engine(client: GitHubClient(transport: transport, tokenSource: { "t" }), history: History(path: dir + "/h.sqlite"),
                       loader: SessionLoader(jobsDir: dir + "/jobs"), prefs: prefs, source: source)
        return (e, dir)
    }
    private var prefs: Prefs { var p = Prefs(); p.extraRepos = ["Acme/Widget"]; return p }

    func testStandaloneAndFollowerAndFence() {
        let t = URLRouteTransport()
        let (e, dir) = engine(t, prefs: prefs); defer { try? FileManager.default.removeItem(atPath: dir) }
        e.mode = .follower
        e.poll(now: t0); e.pollWaiters(now: t0)
        XCTAssertTrue(t.urls.isEmpty, "a follower never sends a request")
        e.mode = .holder
        e.fence = { false }
        e.poll(now: t0)
        XCTAssertTrue(t.urls.isEmpty, "a holder that lost the lease sends nothing")
        e.fence = { true }
        e.poll(now: t0)
        XCTAssertFalse(t.urls.isEmpty)
    }

    func testFenceLostInTheMiddleStopsTheRest() {
        let t = URLRouteTransport()
        let (e, dir) = engine(t, prefs: prefs); defer { try? FileManager.default.removeItem(atPath: dir) }
        e.mode = .holder
        var calls = 0
        e.fence = { calls += 1; return calls <= 2 }
        e.poll(now: t0)
        let count = t.urls.count
        e.fence = { true }
        let (full, dir2) = engine(t, prefs: prefs); defer { try? FileManager.default.removeItem(atPath: dir2) }
        full.mode = .holder
        let before = t.urls.count
        full.poll(now: t0)
        XCTAssertLessThan(count, t.urls.count - before, "the interrupted poll asked for less than a whole one")
    }

    func testExternalDemandKeepsTheBoardActive() {
        let (e, dir) = engine(); defer { try? FileManager.default.removeItem(atPath: dir) }
        XCTAssertFalse(e.active)
        e.externalDemand = true
        XCTAssertTrue(e.active)
        XCTAssertEqual(e.nextInterval(), TimeInterval(e.prefs.activePollSeconds))
    }

    func testViewRoundTripsAndAFollowerAppliesIt() throws {
        let (holder, d1) = engine(); defer { try? FileManager.default.removeItem(atPath: d1) }
        holder.snapshots[.pr(repoA, 1)] = snapshot(pr: 1, checks: [check("build", .run, start: 0)])
        holder.queue = QueueSnapshot(jobs: [makeJob(1, created: 0)], runners: [makeRunner(1, name: "r", busy: false)], runnerOrgsDenied: [], fetchedAt: t0)
        let view = holder.exportView(now: t0)
        let decoded = try JSONDecoder().decode(EngineView.self, from: JSONEncoder().encode(view))
        XCTAssertEqual(decoded, view)
        let (follower, d2) = engine(); defer { try? FileManager.default.removeItem(atPath: d2) }
        follower.mode = .follower
        follower.applyView(decoded, now: t0)
        XCTAssertEqual(follower.snapshots.count, 1)
        XCTAssertEqual(follower.queue.jobs.count, 1)
        XCTAssertTrue(follower.active)
        XCTAssertEqual(follower.waitState(now: t0).runs, view.waitState.runs)
    }

    /// L18: the account quota was at 5% when the old holder stopped; the new one starts with a long interval instead of 15 s.
    func testL18_SeededQuotaSlowsTheNewHolderDown() throws {
        let (old, d1) = engine(); defer { try? FileManager.default.removeItem(atPath: d1) }
        old.snapshots[.pr(repoA, 1)] = snapshot(pr: 1, checks: [check("build", .run, start: 0)])
        old.client.seedRates(rest: RateInfo(limit: 5000, remaining: 250, resetAt: t0.addingTimeInterval(1800)), graphql: nil)
        XCTAssertEqual(old.nextInterval(), 300)
        let state = try JSONDecoder().decode(EngineState.self, from: JSONEncoder().encode(old.exportState(now: t0)))
        let (new, d2) = engine(); defer { try? FileManager.default.removeItem(atPath: d2) }
        XCTAssertEqual(new.nextInterval(), 60, "without the seed it would start from a full quota")
        new.mode = .holder
        new.importState(state, now: t0)
        XCTAssertEqual(new.nextInterval(), 300)
    }

    func testStateKeepsThePacingAndWaiters() throws {
        let (old, d1) = engine(); defer { try? FileManager.default.removeItem(atPath: d1) }
        old.waiters = [WaitRequest(id: "w1", kind: .run, repo: "Acme/Widget", run: 5, createdAt: t0, expiresAt: t0.addingTimeInterval(600))]
        old.trainAskedAt["acme/widget"] = t0
        old.queueAskedAt[repoA] = t0
        old.knownJobs[7] = makeJob(7, created: 0)
        let state = try JSONDecoder().decode(EngineState.self, from: JSONEncoder().encode(old.exportState(now: t0)))
        let (new, d2) = engine(); defer { try? FileManager.default.removeItem(atPath: d2) }
        new.importState(state, now: t0)
        XCTAssertEqual(new.waiters.map(\.id), ["w1"])
        XCTAssertEqual(new.trainAskedAt["acme/widget"], t0)
        XCTAssertEqual(new.queueAskedAt[repoA], t0)
        XCTAssertNotNil(new.knownJobs[7])
    }

    func testFollowerShowsTheQuotaTheHolderSent() {
        let (holder, d1) = engine(); defer { try? FileManager.default.removeItem(atPath: d1) }
        let (follower, d2) = engine(); defer { try? FileManager.default.removeItem(atPath: d2) }
        XCTAssertNil(holder.board(now: t0).quota, "nothing before GitHub has answered")
        holder.client.seedRates(rest: RateInfo(limit: 5000, remaining: 4200, resetAt: t0), graphql: nil)
        var view = holder.exportView(now: t0)
        XCTAssertEqual(view.quota?.remaining, 4200)
        view.quota?.usedThisHour = 186
        follower.mode = .follower
        follower.applyView(view, now: t0)
        XCTAssertEqual(follower.board(now: t0).quota, QuotaInfo(limit: 5000, remaining: 4200, resetAt: t0, usedThisHour: 186))
        XCTAssertEqual(follower.exportView(now: t0).quota?.usedThisHour, 186)
    }
}

final class WatchSourceTests: XCTestCase {
    private func manifest(_ sessions: [Session], at: Date = t0) -> SessionManifest {
        SessionManifest(sessions: sessions, contexts: Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, GitContext(repo: repoA, branch: "feat", isWorktree: false)) }),
                        formatUnreadable: false, total: sessions.count, updatedAt: at)
    }

    func testManifestSourceDropsCwdUnionsAndIgnoresOldManifests() {
        let a = manifest([makeSession("a")]), b = manifest([makeSession("b"), makeSession("a", name: "older", updated: t0.addingTimeInterval(-100))])
        let old = manifest([makeSession("c")], at: t0.addingTimeInterval(-8 * 86400))
        let src = ManifestWatchSource(manifests: [a, b, old], now: { t0 })
        let load = src.load()
        XCTAssertEqual(load.sessions.map(\.id), ["a", "b"])
        XCTAssertEqual(load.sessions.first { $0.id == "a" }?.name, "Widget work", "the newer entry of a duplicated id wins")
        XCTAssertTrue(load.sessions.allSatisfy { $0.cwd.isEmpty }, "cwd never leaves the Mac")
        XCTAssertEqual(src.contexts(for: load.sessions).keys.sorted(), ["a", "b"])
    }

    func testUnionKeepsTheLocalSessionAndAddsTheOthers() {
        let dir = NSTemporaryDirectory() + "wb-ws-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let local = LocalWatchSource(loader: SessionLoader(jobsDir: dir))
        let union = UnionWatchSource(primary: local, secondary: ManifestWatchSource(manifests: [manifest([makeSession("x")])], now: { t0 }))
        XCTAssertEqual(union.load().sessions.map(\.id), ["x"])
        XCTAssertEqual(union.contexts(for: union.load().sessions)["x"]?.repo, repoA)
    }

    func testEngineUsesTheSourceItIsGiven() {
        let dir = NSTemporaryDirectory() + "wb-ws2-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let e = Engine(client: GitHubClient(transport: URLRouteTransport(), tokenSource: { "t" }), history: History(path: dir + "/h.sqlite"),
                       source: ManifestWatchSource(manifests: [manifest([makeSession("m", prs: [4])])], now: { t0 }))
        e.reloadSessions()
        XCTAssertEqual(e.contexts(for: e.tracked).count, 1)
        XCTAssertEqual(e.sessionSummary.total, 1)
    }
}
