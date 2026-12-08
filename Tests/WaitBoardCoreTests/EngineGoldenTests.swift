// Golden recorder and guard for the engine (docs/engine/DESIGN.md 8.2).
//
// The scenarios are `packages/engine/test/golden/scenarios/*.json` (written from scenarios.ts). Each one is run through the Swift `Engine`
// over a scripted transport. With `WB_RECORD_GOLDEN=1` the outputs are written to `packages/engine/test/golden/<name>.golden.json`; without it
// the same run is compared with the committed file, so a change in Swift behaviour shows up here before it reaches the TypeScript engine.
// The TypeScript engine replays the same scenarios (`golden.test.ts`) and must produce the same outputs.
import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import WaitBoardCore

/// Answers from the routes of the current round: the first whose `url` is in the request url (and `body` in the request body) wins.
final class ScriptedTransport: HTTPTransport {
    struct Route { let url: String; let body: String?; let reply: HTTPReply }
    private let lock = NSLock()
    private var routes: [Route] = []
    private var log: [String] = []

    func begin(_ routes: [Route]) { lock.lock(); self.routes = routes; log = []; lock.unlock() }
    func take() -> [String] { lock.lock(); defer { lock.unlock() }; return log }

    func send(_ request: URLRequest) throws -> HTTPReply {
        let url = request.url?.absoluteString ?? ""
        let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
        var line = "\(request.httpMethod ?? "GET") \((request.url?.path ?? "") + (request.url?.query.map { "?" + $0 } ?? ""))"
        if let body, let q = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any], let text = q["query"] as? String { line += "\n" + text }
        if request.value(forHTTPHeaderField: "If-None-Match") != nil { line += " [if-none-match]" }
        lock.lock(); defer { lock.unlock() }
        log.append(line)
        let hit = routes.first { url.contains($0.url) && ($0.body.map { body?.contains($0) ?? false } ?? true) }
        return hit?.reply ?? HTTPReply(status: 404, headers: [:], body: Data("{}".utf8))
    }
}

final class EngineGoldenTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("packages/engine/test/golden")

    private func object(_ data: Data) throws -> Any { try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }

    private func parseDate(_ s: String) throws -> Date { try XCTUnwrap(Date.parseISO(s), s) }

    private func encoded<T: Encodable>(_ v: T) throws -> Any { try object(try WaitJSON.encoder.encode(v)) }

    /// Swift writes dictionaries and sets in an order that changes from run to run: the set-like arrays are sorted so the file is stable
    /// (the TypeScript replay sorts them again by their keys, so only the content is compared).
    private func sorted(_ v: Any?) -> [Any] {
        ((v as? [Any]) ?? []).sorted { String(decoding: (try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .fragmentsAllowed])) ?? Data(), as: UTF8.self)
            < String(decoding: (try? JSONSerialization.data(withJSONObject: $1, options: [.sortedKeys, .fragmentsAllowed])) ?? Data(), as: UTF8.self) }
    }

    private func stableView(_ view: Any) -> Any {
        var v = view as! [String: Any]
        for k in ["snapshots", "closedPRs", "trainSnapshots", "trainData", "discoveredTrains"] { v[k] = sorted(v[k]) }
        var wait = (v["waitState"] as? [String: Any]) ?? [:]
        wait["pid"] = nil   // the process id of whoever recorded
        v["waitState"] = wait
        v["runnerHistories"] = ((v["runnerHistories"] as? [[String: Any]]) ?? []).map { h in
            var h = h; h["hiddenArchs"] = ((h["hiddenArchs"] as? [String]) ?? []).sorted(); return h
        }.sorted { ($0["org"] as? String ?? "") < ($1["org"] as? String ?? "") }
        return v
    }

    private func stableState(_ state: Any) -> Any {
        var s = state as! [String: Any]
        s["view"] = stableView(s["view"] as Any)
        for k in ["knownJobs", "deadRepos", "runnerOrgsGone"] { s[k] = sorted(s[k]) }
        var t = (s["tracker"] as? [String: Any]) ?? [:]
        t["runs"] = sorted(t["runs"]); t["prSnapshots"] = sorted(t["prSnapshots"])
        s["tracker"] = t
        return s
    }

    private func routes(_ list: [[String: Any]]) throws -> [ScriptedTransport.Route] {
        try list.map { r in
            let status = (r["status"] as? Int) ?? 200
            let headers = (r["headers"] as? [String: String]) ?? [:]
            let body: Data = try (r["json"]).map { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) } ?? Data()
            return ScriptedTransport.Route(url: r["url"] as? String ?? "", body: r["body"] as? String, reply: HTTPReply(status: status, headers: headers, body: body))
        }
    }

    private func session(_ s: [String: Any], at: Date) throws -> (Session, GitContext) {
        let repoSlug = s["repo"] as! String
        let repo = try XCTUnwrap(RepoRef(slug: repoSlug))
        let prs = (s["prs"] as? [Int]) ?? []
        let sess = Session(id: s["id"] as! String, name: s["name"] as! String, phase: SessionPhase(rawValue: s["phase"] as! String) ?? .other, cwd: "",
                           children: prs.map { SessionChild(id: "\($0)", href: "https://github.com/\(repoSlug)/pull/\($0)", kind: "pr", title: nil) },
                           updatedAt: try parseDate(s["updatedAt"] as! String), lastTerminalAt: nil, cliVersion: "2.1.0")
        return (sess, GitContext(repo: repo, branch: s["branch"] as? String, isWorktree: false))
    }

    private struct Rig {
        let engine: Engine
        let transport: ScriptedTransport
        let path: String
        let notify: NotifyEngine
    }

    private func rig(prefs: Prefs, manifest: SessionManifest, transport: ScriptedTransport, clock: @escaping () -> Date) -> Rig {
        let dir = NSTemporaryDirectory() + "wb-golden-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let history = History(path: dir + "/h.sqlite")
        history.clock = clock
        let usage = UsageMeter(history: history, now: clock())
        usage.clock = clock
        let engine = Engine(client: GitHubClient(transport: transport, tokenSource: { "t" }, usage: usage), history: history,
                            loader: SessionLoader(jobsDir: dir + "/jobs"), prefs: prefs, source: ManifestWatchSource(manifests: [manifest], now: clock))
        engine.mode = .holder
        engine.fence = { true }
        engine.clock = clock
        return Rig(engine: engine, transport: transport, path: dir, notify: NotifyEngine(store: history))
    }

    private func run(_ scenario: [String: Any]) throws -> [String: Any] {
        var current = Date(timeIntervalSince1970: 0)
        let clock = { current }
        let prefsJSON = try JSONSerialization.data(withJSONObject: scenario["prefs"] ?? [:])
        let prefs = Prefs.decodeTolerant(prefsJSON)
        var open = prefs
        open.notifyCIFailed = true; open.notifyCIDone = true; open.notifyRunnerQueue = true; open.notifyTrainStall = true; open.ciScope = .all
        let rounds = scenario["rounds"] as! [[String: Any]]
        current = try parseDate(rounds[0]["at"] as! String)
        let built = try (scenario["sessions"] as! [[String: Any]]).map { try session($0, at: current) }
        let manifest = SessionManifest(sessions: built.map(\.0), contexts: Dictionary(uniqueKeysWithValues: built.map { ($0.0.id, $0.1) }),
                                       formatUnreadable: false, total: built.count, timeZone: "UTC", updatedAt: current)
        let transport = ScriptedTransport()
        var r = rig(prefs: prefs, manifest: manifest, transport: transport, clock: clock)
        defer { try? FileManager.default.removeItem(atPath: r.path) }
        var out: [[String: Any]] = []
        for round in rounds {
            current = try parseDate(round["at"] as! String)
            if round["handoffBefore"] as? Bool == true {
                let state = r.engine.exportState(now: current)
                try? FileManager.default.removeItem(atPath: r.path)
                r = rig(prefs: prefs, manifest: manifest, transport: transport, clock: clock)
                r.engine.importState(state, now: current)
            }
            let waiters = try (round["waiters"] as? [Any]).map { try WaitJSON.decoder.decode([WaitRequest].self, from: try JSONSerialization.data(withJSONObject: $0)) } ?? []
            r.engine.waiters = waiters
            transport.begin(try routes(round["routes"] as? [[String: Any]] ?? []))
            var events: [Any] = []
            if round["do"] as? String == "waiters" {
                r.engine.pollWaiters(now: current)
            } else {
                r.engine.reloadSessions()
                r.engine.poll(now: current)
                events = try r.notify.events(board: r.engine.board(now: current), now: current, prefs: open).map { try encoded($0) }
            }
            let usage = r.engine.client.usage.hourly(now: current)
            let view = stableView(try encoded(r.engine.exportView(now: current)))
            out.append(["at": round["at"] as! String, "requests": transport.take().sorted(), "view": view, "events": events,
                        "usage": ["graphqlPointsHour": usage.graphqlPoints, "restCallsHour": usage.restCalls],
                        "nextInterval": r.engine.nextInterval()])
        }
        return ["scenario": scenario["name"] as! String, "rounds": out, "handoff": stableState(try encoded(r.engine.exportState(now: current)))]
    }

    func testScenariosMatchTheGoldenFiles() throws {
        let recording = ProcessInfo.processInfo.environment["WB_RECORD_GOLDEN"] == "1"
        let dir = root.appendingPathComponent("scenarios")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted()
        XCTAssertGreaterThanOrEqual(names.count, 10)
        for file in names {
            let scenario = try XCTUnwrap(try object(try Data(contentsOf: dir.appendingPathComponent(file))) as? [String: Any])
            let got = try run(scenario)
            let target = root.appendingPathComponent((scenario["name"] as! String) + ".golden.json")
            let data = try JSONSerialization.data(withJSONObject: got, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
            if recording {
                try (String(decoding: data, as: UTF8.self) + "\n").write(to: target, atomically: true, encoding: .utf8)
            } else {
                let want = try XCTUnwrap(try? object(try Data(contentsOf: target)), "\(target.lastPathComponent) is missing: run with WB_RECORD_GOLDEN=1")
                XCTAssertEqual(got as NSDictionary, want as? NSDictionary, "\(scenario["name"] ?? "") differs from its golden file")
            }
        }
    }
}
