// The shadow runner against a real Swift engine over a scripted transport: equal rounds leave no differences, a planted one is counted.
#if canImport(JavaScriptCore)
import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardEngineJS

private final class RoutedTransport: HTTPTransport {
    var routes: [[String: Any]] = []
    private let lock = NSLock()
    func send(_ request: URLRequest) throws -> HTTPReply {
        let url = request.url?.absoluteString ?? ""
        let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
        lock.lock(); defer { lock.unlock() }
        guard let hit = routes.first(where: { r in url.contains(r["url"] as? String ?? "") && ((r["body"] as? String).map { body?.contains($0) ?? false } ?? true) }) else {
            return HTTPReply(status: 404, headers: [:], body: Data("{}".utf8))
        }
        let data = (hit["json"]).flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) } ?? Data()
        return HTTPReply(status: hit["status"] as? Int ?? 200, headers: (hit["headers"] as? [String: String]) ?? [:], body: data)
    }
}

final class ShadowRunnerTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("packages/engine/test/golden/scenarios")
    private var dir = ""

    override func setUp() {
        dir = NSTemporaryDirectory() + "wb-shadow-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        Paths.dataDirOverride = dir
    }

    override func tearDown() {
        Paths.dataDirOverride = nil
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func run(_ name: String, planted: Bool) async throws -> ShadowStats {
        let scenario = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(name + ".json"))) as? [String: Any])
        let rounds = scenario["rounds"] as! [[String: Any]]
        var current = try XCTUnwrap(Date.parseISO(rounds[0]["at"] as! String))
        let built: [(Session, GitContext)] = (scenario["sessions"] as! [[String: Any]]).map { s in
            let slug = s["repo"] as! String
            let sess = Session(id: s["id"] as! String, name: s["name"] as! String, phase: .working, cwd: "",
                               children: ((s["prs"] as? [Int]) ?? []).map { SessionChild(id: "\($0)", href: "https://github.com/\(slug)/pull/\($0)", kind: "pr", title: nil) },
                               updatedAt: Date.parseISO(s["updatedAt"] as! String)!, lastTerminalAt: nil, cliVersion: "2.1.0")
            return (sess, GitContext(repo: RepoRef(slug: slug)!, branch: s["branch"] as? String, isWorktree: false))
        }
        let manifest = SessionManifest(sessions: built.map(\.0), contexts: Dictionary(uniqueKeysWithValues: built.map { ($0.0.id, $0.1) }), formatUnreadable: false,
                                       total: built.count, timeZone: "UTC", updatedAt: current)
        let transport = RoutedTransport()
        let history = History(path: dir + "/h.sqlite")
        history.clock = { current }
        let usage = UsageMeter(history: history, now: current)
        usage.clock = { current }
        let prefs = Prefs.decodeTolerant(try JSONSerialization.data(withJSONObject: scenario["prefs"] ?? [:]))
        let engine = Engine(client: GitHubClient(transport: transport, tokenSource: { "t" }, usage: usage), history: history,
                            loader: SessionLoader(jobsDir: dir + "/jobs"), prefs: prefs, source: ManifestWatchSource(manifests: [manifest], now: { current }))
        engine.mode = .holder
        engine.fence = { true }
        engine.clock = { current }
        let shadow = ShadowRunner(client: engine.client, history: history)
        for round in rounds {
            current = try XCTUnwrap(Date.parseISO(round["at"] as! String))
            transport.routes = round["routes"] as? [[String: Any]] ?? []
            engine.waiters = try (round["waiters"] as? [Any]).map { try WaitJSON.decoder.decode([WaitRequest].self, from: JSONSerialization.data(withJSONObject: $0)) } ?? []
            let kind: ShadowRoundKind = round["do"] as? String == "waiters" ? .waiters : .board
            engine.reloadSessions()
            shadow.begin(kind, engine: engine, now: current)
            // a Swift engine that sees another moment than the one the shadow is told about: the planted difference
            let swiftNow = planted ? current.addingTimeInterval(3 * 3600) : current
            if kind == .board { engine.poll(now: swiftNow) } else { engine.pollWaiters(now: swiftNow) }
            shadow.end(kind, engine: engine, now: current)
            await shadow.waitUntilIdle()
        }
        return try XCTUnwrap(ShadowStats.load())
    }

    func testEqualEnginesLeaveNoDifferences() async throws {
        for name in ["cold-start-polling", "ci-failure", "etag-304"] {
            Paths.dataDirOverride = dir + "/" + name
            let s = try await run(name, planted: false)
            XCTAssertEqual(s.rounds, (try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(name + ".json"))) as! [String: Any])["rounds"].map { ($0 as! [Any]).count }, name)
            XCTAssertEqual(s.diffs, 0, "\(name): \((try? String(contentsOf: ShadowStats.diffLogURL, encoding: .utf8))?.prefix(1500) ?? "")")
            XCTAssertEqual(s.jsErrors, 0, name)
            XCTAssertGreaterThan(s.footprintNow, 0)
        }
    }

    func testAPlantedDifferenceIsCountedAndLogged() async throws {
        let s = try await run("cold-start-polling", planted: true)
        XCTAssertGreaterThan(s.roundsWithDiffs, 0)
        XCTAssertGreaterThan(s.diffs, 0)
        let log = try String(contentsOf: ShadowStats.diffLogURL, encoding: .utf8)
        XCTAssertTrue(log.contains("\"output\":\"view\""), String(log.prefix(500)))
        let tapes = try FileManager.default.contentsOfDirectory(atPath: Paths.logDir + "/shadow-tapes")
        XCTAssertFalse(tapes.isEmpty)
    }

    /// More than 20 targets split into chunks; sessions that differ only below the second must fall into the same chunks on both sides.
    func testSessionsThatDifferByMillisecondsFallIntoTheSameChunks() async throws {
        var current = Date(timeIntervalSince1970: 1_800_000_000.25)
        let sessions: [(Session, GitContext)] = (0..<30).map { i in
            let repo = RepoRef(slug: "Acme/Widget")!
            let s = Session(id: "s\(i)", name: "n\(i)", phase: .working, cwd: "",
                            children: [SessionChild(id: "\(100 + i)", href: "https://github.com/Acme/Widget/pull/\(100 + i)", kind: "pr", title: nil)],
                            updatedAt: Date(timeIntervalSince1970: 1_799_999_000 + Double((i * 7) % 30) / 100), lastTerminalAt: nil, cliVersion: "2.1.0")
            return (s, GitContext(repo: repo, branch: nil, isWorktree: false))
        }
        let manifest = SessionManifest(sessions: sessions.map(\.0), contexts: Dictionary(uniqueKeysWithValues: sessions.map { ($0.0.id, $0.1) }), formatUnreadable: false,
                                       total: sessions.count, timeZone: "UTC", updatedAt: current)
        let transport = RoutedTransport()
        transport.routes = [["url": "/graphql", "json": ["data": ["rateLimit": ["cost": 1, "remaining": 4000, "limit": 5000, "resetAt": "2027-01-15T10:00:00Z"]]]]]
        let history = History(path: dir + "/h.sqlite")
        let engine = Engine(client: GitHubClient(transport: transport, tokenSource: { "t" }), history: history, loader: SessionLoader(jobsDir: dir + "/jobs"),
                            prefs: Prefs(), source: ManifestWatchSource(manifests: [manifest], now: { current }))
        engine.mode = .holder
        engine.fence = { true }
        engine.clock = { current }
        let shadow = ShadowRunner(client: engine.client, history: history)
        engine.reloadSessions()
        shadow.begin(.board, engine: engine, now: current)
        engine.poll(now: current)
        shadow.end(.board, engine: engine, now: current)
        await shadow.waitUntilIdle()
        current = current.addingTimeInterval(15)
        let s = try XCTUnwrap(ShadowStats.load())
        XCTAssertEqual(s.rounds, 1)
        XCTAssertEqual(s.planDiffs, 0, "\((try? String(contentsOf: ShadowStats.diffLogURL, encoding: .utf8))?.prefix(800) ?? "")")
    }

    func testTheSwitchIsOffUnlessAskedFor() {
        XCTAssertFalse(ShadowRunner.isEnabled(environment: [:], defaults: UserDefaults(suiteName: "wb-shadow-test-\(UUID())")!))
        XCTAssertTrue(ShadowRunner.isEnabled(environment: ["WB_ENGINE": "shadow"], defaults: UserDefaults(suiteName: "wb-shadow-test-\(UUID())")!))
        XCTAssertFalse(ShadowRunner.isEnabled(environment: ["WB_ENGINE": "swift"], defaults: UserDefaults(suiteName: "wb-shadow-test-\(UUID())")!))
    }
}
#endif
