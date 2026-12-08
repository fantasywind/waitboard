// The TypeScript engine as the phone's holder: the real bundle in JavaScriptCore with a fake GitHub.
import XCTest
@testable import WaitBoardCore
import WaitBoardEngineJS
@testable import WaitBoardPhone

final class HolderEngineTests: XCTestCase {
    private final class FakeGitHub {
        var requests: [EngineJSRequest] = []
        var status = 401
        lazy var handler: EngineJS.HTTPHandler = { [unowned self] req, done in
            self.requests.append(req)
            done(.response(EngineJSResponse(status: self.status, headers: ["x-ratelimit-remaining": "4000"], body: "{\"message\":\"Bad credentials\"}")))
        }
    }

    private var prefsWithRepo: Prefs { var p = Prefs(); p.extraRepos = ["acme/api"]; return p }

    /// One Mac session with a PR, as a manifest carries it: the holder has something to ask GitHub about.
    private func inputs(now: Date = Date()) -> RoundInputs {
        let child = SessionChild(id: "c1", href: "https://github.com/acme/api/pull/5", kind: "pr", title: nil)
        let session = Session(id: "s1", name: "rate-limit", phase: .working, cwd: "", children: [child], updatedAt: now, lastTerminalAt: nil, cliVersion: nil)
        let m = SessionManifest(sessions: [session], contexts: [:], formatUnreadable: false, total: 1, updatedAt: now)
        return RoundInputs(prefs: prefsWithRepo, manifest: m)
    }

    func testARoundWithoutAValidTokenReportsTheFailureInTheView() async throws {
        let gh = FakeGitHub()
        let engine = JSHolderEngine(http: gh.handler)
        let round = try await engine.round(now: Date(), inputs: inputs(), warmStart: nil)
        XCTAssertFalse(gh.requests.isEmpty, "a watched PR must lead to a request")
        XCTAssertEqual(round.view.failure, .notLoggedIn)
        XCTAssertGreaterThan(round.nextInterval, 0)
    }

    func testTheExportedStateReadsAsASwiftEngineStateAndWarmStartsANewEngine() async throws {
        let gh = FakeGitHub()
        let a = JSHolderEngine(http: gh.handler)
        _ = try await a.round(now: Date(), inputs: inputs(), warmStart: nil)
        let state = await a.exportState()
        XCTAssertNotNil(state, "a hand-over must decode as the Swift EngineState every device reads")
        let b = JSHolderEngine(http: gh.handler)
        let round = try await b.round(now: Date(), inputs: inputs(), warmStart: state)
        XCTAssertEqual(round.view.failure, .notLoggedIn)
    }

    func testNoRoundYetMeansNoStateToHandOver() async {
        let engine = JSHolderEngine(http: FakeGitHub().handler)
        let state = await engine.exportState()
        XCTAssertNil(state)
    }

    func testTheGitHubHandlerRefusesAnyHostButGitHubAndAnswers401WithoutAToken() {
        let handler = JSHolderEngine.githubHandler(token: { nil })
        var got: [EngineJSOutcome] = []
        handler(EngineJSRequest.make("https://evil.example/graphql")) { got.append($0) }
        handler(EngineJSRequest.make("https://api.github.com/graphql")) { got.append($0) }
        guard case .failure(let kind) = got[0] else { return XCTFail() }
        XCTAssertEqual(kind, "offline")
        guard case .response(let r) = got[1] else { return XCTFail() }
        XCTAssertEqual(r.status, 401)
    }

    func testTheUnionOfManifestsKeepsTheNewestEntryPerSessionAndDropsOldOnes() {
        let now = Date()
        func m(_ at: Date, _ names: [String]) -> SessionManifest {
            SessionManifest(sessions: names.map { Session(id: "s-\($0)", name: $0, phase: .working, cwd: "", children: [], updatedAt: at, lastTerminalAt: nil, cliVersion: nil) }, contexts: [:],
                            formatUnreadable: false, total: names.count, updatedAt: at)
        }
        let merged = ManifestMerge.union([m(now.addingTimeInterval(-60), ["a"]), m(now, ["a", "b"]), m(now.addingTimeInterval(-8 * 86400), ["old"])], now: now)
        XCTAssertEqual(merged?.sessions.map(\.id), ["s-a", "s-b"])
        XCTAssertNil(ManifestMerge.union([], now: now))
    }
}

extension EngineJSRequest {
    static func make(_ url: String) -> EngineJSRequest {
        try! JSONDecoder().decode(EngineJSRequest.self, from: Data("{\"method\":\"GET\",\"url\":\"\(url)\",\"headers\":{}}".utf8))
    }
}
