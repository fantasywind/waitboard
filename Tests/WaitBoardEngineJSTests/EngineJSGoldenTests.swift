// The JavaScriptCore bridge, end to end: the committed bundle replays the golden scenarios (docs/engine/DESIGN.md 8.3, 8.4) and must
// produce what the Swift engine recorded. The TypeScript replay (`golden.test.ts`) checks the same files under Node.
#if canImport(JavaScriptCore)
import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardEngineJS

/// Routes of one round answered as the scripted transport of the recorder does: first url (and body) substring match wins, else 404.
final class RouteTable {
    var routes: [[String: Any]] = []
    var lines: [String] = []
    private let lock = NSLock()

    func handle(_ req: EngineJSRequest) -> EngineJSOutcome {
        var line = req.method + " " + (req.url.range(of: "://").flatMap { r in req.url[r.upperBound...].firstIndex(of: "/").map { String(req.url[$0...]) } } ?? req.url)
        if let body = req.body, let q = ((try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any])?["query"] as? String { line += "\n" + q }
        if req.headers["If-None-Match"] != nil { line += " [if-none-match]" }
        lock.lock(); defer { lock.unlock() }
        lines.append(line)
        guard let hit = routes.first(where: { r in
            req.url.contains(r["url"] as? String ?? "") && ((r["body"] as? String).map { req.body?.contains($0) ?? false } ?? true)
        }) else { return .response(EngineJSResponse(status: 404, body: "{}")) }
        let json = (hit["json"]).flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let headers = Dictionary(uniqueKeysWithValues: ((hit["headers"] as? [String: String]) ?? [:]).map { ($0.key.lowercased(), $0.value) })
        return .response(EngineJSResponse(status: hit["status"] as? Int ?? 200, headers: headers, body: json))
    }
}

final class EngineJSGoldenTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("packages/engine/test/golden")

    private func object(_ url: URL) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]) }

    private func manifest(_ scenario: [String: Any], now: Date) throws -> [String: Any] {
        let built: [(Session, GitContext)] = try (scenario["sessions"] as! [[String: Any]]).map { s in
            let slug = s["repo"] as! String
            let prs = (s["prs"] as? [Int]) ?? []
            let sess = Session(id: s["id"] as! String, name: s["name"] as! String, phase: SessionPhase(rawValue: s["phase"] as! String) ?? .other, cwd: "",
                               children: prs.map { SessionChild(id: "\($0)", href: "https://github.com/\(slug)/pull/\($0)", kind: "pr", title: nil) },
                               updatedAt: try XCTUnwrap(Date.parseISO(s["updatedAt"] as! String)), lastTerminalAt: nil, cliVersion: "2.1.0")
            return (sess, GitContext(repo: try XCTUnwrap(RepoRef(slug: slug)), branch: s["branch"] as? String, isWorktree: false))
        }
        let m = SessionManifest(sessions: built.map(\.0), contexts: Dictionary(uniqueKeysWithValues: built.map { ($0.0.id, $0.1) }), formatUnreadable: false,
                                total: built.count, timeZone: "UTC", updatedAt: now)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: WaitJSON.encoder.encode(m)) as? [String: Any])
    }

    private func start(_ table: RouteTable, now: Double) async throws -> EngineJS {
        let js = try EngineJS(http: { req, done in done(table.handle(req)) })
        _ = try await js.call("create", ["githubAPI": "https://api.github.com", "mode": "holder", "nowMs": now, "timeZone": "UTC"])
        return js
    }

    func testTheBundleReplaysEveryGoldenScenario() async throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("scenarios").path).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted()
        XCTAssertGreaterThanOrEqual(files.count, 10)
        for file in files {
            let scenario = try object(root.appendingPathComponent("scenarios/" + file))
            let name = scenario["name"] as! String
            let golden = try object(root.appendingPathComponent(name + ".golden.json"))
            let rounds = scenario["rounds"] as! [[String: Any]]
            let want = golden["rounds"] as! [[String: Any]]
            let first = try XCTUnwrap(Date.parseISO(rounds[0]["at"] as! String))
            let table = RouteTable()
            var js = try await start(table, now: first.timeIntervalSince1970 * 1000)
            for (i, round) in rounds.enumerated() {
                let at = try XCTUnwrap(Date.parseISO(round["at"] as! String))
                let nowMs = at.timeIntervalSince1970 * 1000
                if round["handoffBefore"] as? Bool == true {
                    var state = try await js.call("export")["state"] as! [String: Any]
                    for k in ["etagCache", "notify", "notifiedKeys"] { state[k] = nil }
                    js = try await start(table, now: nowMs)
                    _ = try await js.call("importState", ["state": state, "etags": []])
                }
                table.routes = round["routes"] as? [[String: Any]] ?? []
                table.lines = []
                _ = try await js.call("configure", ["prefs": scenario["prefs"] ?? [:], "manifest": try manifest(scenario, now: first), "waiters": round["waiters"] ?? []])
                let r = try await js.call("poll", ["scope": round["do"] as? String == "waiters" ? "waitersOnly" : "board", "nowMs": nowMs])
                let w = want[i]
                let swift = RoundOutputs(requests: w["requests"] as! [String], view: w["view"] as! [String: Any], events: w["events"] as! [Any], nextInterval: w["nextInterval"] as! Double)
                let got = RoundOutputs(requests: table.lines, view: r["view"] as! [String: Any], events: r["events"] as! [Any], nextInterval: r["nextInterval"] as! Double)
                let diffs = ShadowComparator.compare(swift: swift, js: got)
                XCTAssertTrue(diffs.isEmpty, "\(name) round \(i): \(diffs.prefix(6))")
                let usage = r["usage"] as! [String: Any]
                let wantUsage = w["usage"] as! [String: Any]
                XCTAssertEqual(usage["graphqlPointsHour"] as? Int, wantUsage["graphqlPointsHour"] as? Int, "\(name) round \(i) graphql points")
                XCTAssertEqual(usage["restCallsHour"] as? Int, wantUsage["restCallsHour"] as? Int, "\(name) round \(i) rest calls")
            }
        }
    }
}
#endif
