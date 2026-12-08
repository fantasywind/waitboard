// Wire v1 fixtures (docs/engine/DESIGN.md 3.2, 8.2): what the Swift encoder writes for each payload type, and a check that Swift reads what the
// TypeScript engine writes (`packages/engine/test/wire/from-ts/`, produced by `wire.test.ts`). `DeviceManifest` lives in the relay target.
import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardRelay
@testable import WaitBoardActivity

final class EngineWireFixtureTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("packages/engine/test")

    private func fixtures() throws -> [String: Any] {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let repo = RepoRef(owner: "acme", name: "api")
        let request = WaitRequest(id: "w-1", kind: .sha, repo: "acme/api", run: nil, pr: nil, sha: String(repeating: "a", count: 40), workflow: "CI",
                                  createdAt: t, expiresAt: t.addingTimeInterval(3600))
        var prefs = DevicePrefs()
        prefs.quietStartMinute = 22 * 60; prefs.quietEndMinute = 7 * 60; prefs.mutedUntil = t.addingTimeInterval(600); prefs.timeZone = "Asia/Taipei"
        let session = Session(id: "s1", name: "fix login", phase: .working, cwd: "", children: [SessionChild(id: "12", href: "https://github.com/acme/api/pull/12", kind: "pr", title: "Fix")],
                              updatedAt: t, lastTerminalAt: nil, cliVersion: "2.1.0")
        let manifest = SessionManifest(sessions: [session], contexts: ["s1": GitContext(repo: repo, branch: "main", isWorktree: false)], formatUnreadable: false, total: 1, timeZone: "Asia/Taipei", updatedAt: t)
        let device = DeviceManifest(sessions: manifest, prefs: prefs, timeZone: "Asia/Taipei", publishedAt: t)
        var wait = WaitState(updatedAt: t, pollInterval: 15, pid: 4242, runs: [WaitState.Run(repo: "acme/api", id: 9, workflow: "CI", headSha: "abc1234def", branch: "feat", event: "push", pr: 12, status: "completed", conclusion: "failure", failedJobs: ["unit"], url: "https://github.com/acme/api/actions/runs/9", createdAt: t.addingTimeInterval(-250), updatedAt: t)], prs: [],
                             rate: WaitState.Rate(rest: WaitState.Quota(limit: 5000, remaining: 4000, resetAt: t.addingTimeInterval(1800)), graphql: nil), waits: [WaitState.Ack(id: "w-1", status: "tracking")])
        wait.source = WaitState.Source(mode: "relay", holder: "mac-1", holderKind: "mac", degraded: false)
        let entry = NoticeEntry(key: "acme/api#12", label: "PR 12", short: "#12", failed: true, failedNames: ["unit", "lint"], checkCount: 9, duration: 421.5, session: "fix login",
                                prURL: "https://github.com/acme/api/pull/12", runURL: nil, dedupeKey: "acme/api#12:abc1234:fail")
        var event = NoticeEvent(id: "e-1", kind: .ciFailed, rowKey: "acme/api#12", passCount: 7, failCount: 2)
        event.entries = [entry]; event.sessionKey = "s1"; event.dedupeKeys = [entry.dedupeKey]
        var stalled = NoticeEvent(id: "e-2", kind: .trainStalled, rowKey: "train:acme/api", passCount: 0, failCount: 0)
        stalled.trainName = "acme/api"; stalled.stallText = "No activity for 25 min"
        return ["waitRequest": try object(request), "manifest": try object(device), "wait": try object(wait), "event": try object(event), "event-train": try object(stalled)]
    }

    private func object<T: Encodable>(_ v: T) throws -> Any { try JSONSerialization.jsonObject(with: try WaitJSON.encoder.encode(v), options: [.fragmentsAllowed]) }

    func testSwiftEncodingMatchesTheFixturesAndReadsWhatTypeScriptWrites() throws {
        let dir = root.appendingPathComponent("wire/v1")
        let recording = ProcessInfo.processInfo.environment["WB_RECORD_GOLDEN"] == "1"
        for (name, value) in try fixtures() {
            let target = dir.appendingPathComponent("\(name).json")
            let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
            if recording {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try (String(decoding: data, as: UTF8.self) + "\n").write(to: target, atomically: true, encoding: .utf8)
            } else {
                let want = try JSONSerialization.jsonObject(with: Data(contentsOf: target), options: [.fragmentsAllowed])
                XCTAssertEqual(value as? NSDictionary, want as? NSDictionary, "\(name) changed")
            }
        }
        // the engine's view and handoff are the golden recordings
        for scenario in ["train-phases", "handoff"] {
            let g = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("golden/\(scenario).golden.json"))) as! [String: Any]
            let view = ((g["rounds"] as! [[String: Any]]).last!)["view"] as Any
            let d = WaitJSON.decoder
            let viewBack = try d.decode(EngineView.self, from: try JSONSerialization.data(withJSONObject: view))
            XCTAssertEqual(try object(viewBack) as? NSDictionary, view as? NSDictionary, "\(scenario) view round trip")
            let stateBack = try d.decode(EngineState.self, from: try JSONSerialization.data(withJSONObject: g["handoff"] as Any))
            XCTAssertEqual(try object(stateBack) as? NSDictionary, g["handoff"] as? NSDictionary, "\(scenario) handoff round trip")
        }
        // what the TypeScript engine writes must decode here
        let fromTS = root.appendingPathComponent("wire/from-ts")
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: fromTS.path).filter({ $0.hasSuffix(".json") && !$0.hasPrefix(".") }), !files.isEmpty else {
            return XCTFail("wire/from-ts is empty: run `WB_WRITE_WIRE=1 npx vitest run test/wire.test.ts`")
        }
        let d = WaitJSON.decoder
        for file in files.sorted() {
            let data = try Data(contentsOf: fromTS.appendingPathComponent(file))
            switch file.split(separator: ".")[0].split(separator: "-")[0] {
            case "view": _ = try d.decode(EngineView.self, from: data)
            case "handoff": _ = try d.decode(EngineState.self, from: data)
            case "event": _ = try d.decode(NoticeEvent.self, from: data)
            case "waitRequest": _ = try d.decode(WaitRequest.self, from: data)
            case "manifest": _ = try d.decode(DeviceManifest.self, from: data)
            case "wait": _ = try d.decode(WaitState.self, from: data)
            case "live":
                let state = try d.decode(LiveActivityState.self, from: data)
                XCTAssertEqual(state.type, "live"); XCTAssertEqual(state.v, 2); XCTAssertEqual(state.rows.map(\.phase), [.failed, .running, .queued]); XCTAssertEqual(state.rows[0].failedName, "lint")
                XCTAssertEqual(state.rows[1].train, true); XCTAssertEqual(state.rows[2].runner, "ARM64"); XCTAssertEqual(state.rows[2].queuedSince, Date(timeIntervalSince1970: 1_800_000_000 - 4 * 60)); XCTAssertEqual(state.waiting, 2)
                XCTAssertEqual(try object(state) as? NSDictionary, try JSONSerialization.jsonObject(with: data) as? NSDictionary, "the live state round trip")
            default: XCTFail("unknown fixture \(file)")
            }
        }
    }
}
