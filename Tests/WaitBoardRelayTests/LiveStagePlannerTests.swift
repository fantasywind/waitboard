import XCTest
@testable import WaitBoardCore
@testable import WaitBoardActivity

// TypeScript: packages/engine/test/live.test.ts. Both read packages/engine/test/live/scenarios.json.
final class LiveStagePlannerTests: XCTestCase {
    private struct File: Decodable {
        struct Row: Decodable { var id: String; var title: String; var tone: String; var notifyOn: Bool; var checks: [[String]]; var prURL: String?; var etaSeconds: Double?; var runnerLabel: String?; var waitedSeconds: Double? }
        struct Train: Decodable { var id: String; var position: String }
        struct Result: Decodable { var key: String; var outcome: String; var failedNames: [String] }
        struct ExpectRow: Decodable {
            var rowId, repo, ref, phase: String; var done, total, failedCount: Int; var train: Bool
            var etaAt, finishedAt: Int64?; var failedName, runner, url: String?; var queuedSince: Int64?
        }
        struct State: Decodable { var rows: [ExpectRow]; var waiting: Int; var fastestEtaAt: Int64?; var startedAt, updatedAt: Int64 }
        struct Expect: Decodable { var stage: String; var liveId: String; var state: State }
        struct Step: Decodable { var at: Int64; var ci: [Row]; var train: [Train]; var results: [Result]; var expect: Expect?; var handoffBefore: Bool?; var targets: [String]?; var deliveries: [Delivery]? }
        struct Delivery: Decodable, Equatable { var target: String; var stage: String }
        struct Scenario: Decodable { var name: String; var unknownHandoff: Bool?; var hosts: [String]?; var steps: [Step] }
        var base: Int64
        var scenarios: [Scenario]
    }

    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("packages/engine/test/live/scenarios.json")
    private func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    private func tone(_ s: String) -> Tone { switch s { case "run": return .run; case "queue": return .queue; case "fail": return .fail; case "pass": return .pass; default: return .neutral } }
    private func status(_ s: String) -> CheckStatus { switch s { case "pass": return .pass; case "fail": return .fail; case "run": return .run; case "queue": return .queue; default: return .cancelled } }

    private func row(_ r: File.Row) -> CIRow {
        let checks = r.checks.map { CheckRow(name: $0[0], status: status($0[1]), timeText: "", url: nil) }
        var x = CIRow(id: r.id, sha: "abcdef0123", title: r.title, subtitle: "", elapsedText: "", statusText: "", rowStatus: "", tone: tone(r.tone), segments: checks.map(\.status),
                      sessionText: "", checks: checks, etaText: nil, prURL: r.prURL, runURL: nil, stale: false, notifyOn: r.notifyOn, failureKey: nil, elapsedSort: 0)
        x.etaSeconds = r.etaSeconds; x.runnerLabel = r.runnerLabel; x.waitedSeconds = r.waitedSeconds
        return x
    }

    private func trainRow(_ t: File.Train) -> TrainRow {
        TrainRow(id: t.id, title: "", posText: t.position == "boarded" ? Copy.trainBoarded : Copy.trainRemoved, text: "", tone: .run, url: nil)
    }

    func testScenariosAgreeWithTheTypeScriptPlanner() throws {
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: root))
        XCTAssertFalse(file.scenarios.isEmpty)
        for sc in file.scenarios {
            var planner = LiveStagePlanner(hosts: Set(sc.hosts ?? []))
            if sc.unknownHandoff == true { planner.restore(handoff: nil) }
            for s in sc.steps {
                if s.handoffBefore == true {
                    // the next holder gets what the handoff carries, through the wire codec
                    let wire = try WaitJSON.encoder.encode(try XCTUnwrap(planner.handoff))
                    planner = LiveStagePlanner(hosts: Set(sc.hosts ?? []))
                    planner.restore(handoff: try WaitJSON.decoder.decode(LiveHandoff.self, from: wire))
                }
                let now = date(file.base + s.at)
                var board = BoardState(updatedAt: now)
                board.ci = s.ci.map(row)
                board.train = s.train.map(trainRow)
                board.results = s.results.map { CIResult(key: $0.key, sha: "", outcome: $0.outcome == "failed" ? .failed : .passed, failedNames: $0.failedNames, checkCount: 0, finishedAt: nil, startedAt: nil, sessionKey: "", sessionNames: [], label: "", prURL: nil, runURL: nil) }
                let got = planner.plan(board: board, now: now)
                if let targets = s.targets {
                    let sent = planner.deliveries(step: got, targets: targets).map { File.Delivery(target: $0.target, stage: $0.step.stage.rawValue) }
                    XCTAssertEqual(sent, s.deliveries ?? [], "\(sc.name) at +\(s.at) ms: deliveries")
                }
                guard let want = s.expect else { XCTAssertNil(got, "\(sc.name) at +\(s.at) ms"); continue }
                guard let got else { XCTFail("\(sc.name) at +\(s.at) ms: nothing planned"); continue }
                XCTAssertEqual(got.stage.rawValue, want.stage, sc.name)
                XCTAssertEqual(got.liveId, want.liveId, sc.name)
                let w = want.state, g = got.state
                XCTAssertEqual(g.type, "live"); XCTAssertEqual(g.v, 2)
                XCTAssertEqual(g.rows.count, w.rows.count, "\(sc.name) at +\(s.at) ms")
                for (x, y) in zip(g.rows, w.rows) {
                    XCTAssertEqual(x.rowId, y.rowId, sc.name); XCTAssertEqual(x.repo, y.repo, sc.name); XCTAssertEqual(x.ref, y.ref, sc.name)
                    XCTAssertEqual(x.phase.rawValue, y.phase, "\(sc.name) \(y.rowId)"); XCTAssertEqual(x.done, y.done, "\(sc.name) \(y.rowId)"); XCTAssertEqual(x.total, y.total, sc.name)
                    XCTAssertEqual(x.etaAt, y.etaAt.map(date), "\(sc.name) \(y.rowId)"); XCTAssertEqual(x.finishedAt, y.finishedAt.map(date), "\(sc.name) \(y.rowId)")
                    XCTAssertEqual(x.failedName, y.failedName, sc.name); XCTAssertEqual(x.failedCount, y.failedCount, sc.name)
                    XCTAssertEqual(x.runner, y.runner, sc.name); XCTAssertEqual(x.queuedSince, y.queuedSince.map(date), sc.name)
                    XCTAssertEqual(x.train, y.train, "\(sc.name) \(y.rowId)"); XCTAssertEqual(x.url, y.url, sc.name)
                }
                XCTAssertEqual(g.waiting, w.waiting, sc.name); XCTAssertEqual(g.fastestEtaAt, w.fastestEtaAt.map(date), sc.name)
                XCTAssertEqual(g.startedAt, date(w.startedAt), sc.name); XCTAssertEqual(g.updatedAt, date(w.updatedAt), sc.name)
            }
        }
    }

    private let wireDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("packages/engine/test/wire/from-ts")

    func testAHandoffOfAnOlderBuildKeepsItsMemoryUnderLiveAndMeansNotKnown() throws {
        // the single-CI planner wrote `live.track.state` in another shape; this build reads `liveSummary` only, so the whole handoff still decodes and the activity is "not known"
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: wireDir.appendingPathComponent("handoff-live.json"))) as? [String: Any])
        XCTAssertNotNil(json["liveSummary"])
        json["liveSummary"] = nil
        json["live"] = ["track": ["liveId": "live-x", "pushedAt": "2027-01-15T08:01:00Z", "state": ["type": "live", "rowId": "a", "repo": "acme/api", "ref": "#1", "title": "t", "phase": "running", "done": 1, "total": 2, "line": "", "failedNames": [String](), "startedAt": "2027-01-15T08:00:00Z", "updatedAt": "2027-01-15T08:01:00Z"]]]
        let st = try WaitJSON.decoder.decode(EngineState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(st.liveSummary)
        let p = LiveStagePlanner()
        p.restore(handoff: st.liveSummary)
        XCTAssertNil(p.track); XCTAssertNil(p.handoff, "not known, so the first card seen is continued with an update")
    }

    func testANewHandoffCarriesTheTrackUnderLiveSummaryAndWritesNoLive() throws {
        let data = try Data(contentsOf: wireDir.appendingPathComponent("handoff-live.json"))
        let st = try WaitJSON.decoder.decode(EngineState.self, from: data)
        XCTAssertEqual(st.liveSummary?.track?.liveId, "live-mo4x9z")
        XCTAssertEqual(st.liveSummary?.track?.tracked.map(\.rowId), ["acme/api#219", "acme/web#7"], "the followed CIs that are not on the card travel too")
        let back = try XCTUnwrap(JSONSerialization.jsonObject(with: WaitJSON.encoder.encode(st)) as? [String: Any])
        XCTAssertNil(back["live"], "an older build would fail to read a live track of this shape: it must see none")
        XCTAssertNotNil(back["liveSummary"])
    }

    func testAPlannerThatDoesNotKnowPassesThatOn() {
        let p = LiveStagePlanner()
        XCTAssertEqual(p.handoff, LiveHandoff(track: nil), "a fresh planner knows there is no activity")
        p.restore(handoff: nil)
        XCTAssertNil(p.handoff, "an unknown stays unknown until a look settles it")
    }

    func testTargetsAreOtherPhonesThatWantIt() {
        let now = Date(timeIntervalSince1970: 1000)
        func phone(_ id: String, _ edit: (inout DevicePrefs) -> Void = { _ in }) -> PlannerDevice { var p = DevicePrefs(); edit(&p); return PlannerDevice(id: id, isHuman: true, prefs: p, userActive: false, isPhone: true) }
        let devices = [phone("p-off") { $0.notifyCIDone = false }, phone("p-muted") { $0.mutedUntil = now.addingTimeInterval(1) }, phone("p-ok-b"), phone("p-ok-a"), phone("holder"),
                       PlannerDevice(id: "mac", isHuman: true, prefs: DevicePrefs(), userActive: false),
                       PlannerDevice(id: "agent", isHuman: false, prefs: DevicePrefs(), userActive: false, isPhone: true),
                       phone("p-unmuted") { $0.mutedUntil = now }]
        XCTAssertEqual(LiveStagePlanner.targets(devices: devices, holderId: "holder", now: now), ["p-ok-a", "p-ok-b", "p-unmuted"])
    }
}
