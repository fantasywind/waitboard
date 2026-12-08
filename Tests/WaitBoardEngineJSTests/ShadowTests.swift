// The bridge's failure paths and the shadow comparator: a planted difference must be found, a harmless one must not.
#if canImport(JavaScriptCore)
import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardEngineJS

final class EngineJSBridgeTests: XCTestCase {
    func testAScriptErrorComesBackAsAnError() async throws {
        let js = try EngineJS(http: { _, done in done(.failure("offline")) })
        do { _ = try await js.call("noSuchMethod"); XCTFail("expected an error") }
        catch EngineJSError.script(_, let message, _) { XCTAssertTrue(message.contains("noSuchMethod"), message) }
    }

    func testACallThatNeverSettlesWedgesTheEngine() async throws {
        let js = try EngineJS(http: { _, _ in /* never answers */ })
        _ = try await js.call("create", ["githubAPI": "https://api.github.com", "mode": "holder", "nowMs": 1_800_000_000_000.0])
        _ = try await js.call("configure", ["manifest": ["sessions": [], "contexts": [:], "formatUnreadable": false, "total": 0, "timeZone": "UTC", "updatedAt": "2027-01-15T08:00:00Z"],
                                            "waiters": [], "prefs": ["extraRepos": ["Acme/Widget"]]])
        do { _ = try await js.call("poll", ["scope": "board", "nowMs": 1_800_000_000_000.0], timeout: 0.5); XCTFail("expected a timeout") }
        catch { XCTAssertEqual(error as? EngineJSError, .wedged) }
        XCTAssertTrue(js.isWedged)
        do { _ = try await js.call("export"); XCTFail("a wedged engine is not used again") } catch { XCTAssertEqual(error as? EngineJSError, .wedged) }
    }

    func testTheMissingBundleIsReported() {
        XCTAssertThrowsError(try EngineJS(script: URL(fileURLWithPath: "/nonexistent/engine.js"), http: { _, _ in })) { XCTAssertEqual($0 as? EngineJSError, .missingBundle) }
    }

    func testMemoryFootprintIsReadable() { XCTAssertGreaterThan(ProcessMemory.footprint(), 1_000_000) }
}

final class ShadowComparatorTests: XCTestCase {
    private let view: [String: Any] = [
        "snapshots": [["target": ["pr": ["_0": "a/b", "_1": 2]], "n": 1.0], ["target": ["pr": ["_0": "a/b", "_1": 1]], "n": 2.0]],
        "closedPRs": [], "trainSnapshots": [], "trainData": [], "discoveredTrains": [], "runnerHistories": [],
        "waitState": ["pid": 1, "updatedAt": "2027-01-15T08:00:00Z", "runs": []],
        "nextInterval": 15,
    ]

    private func outputs(_ view: [String: Any], requests: [String] = ["GET /a"], events: [Any] = [], next: Double = 15) -> RoundOutputs {
        RoundOutputs(requests: requests, view: view, events: events, nextInterval: next)
    }

    func testEqualRoundsHaveNoDifferences() {
        XCTAssertTrue(ShadowComparator.compare(swift: outputs(view), js: outputs(view)).isEmpty)
    }

    func testSetLikeOrderProcessIdAndStallAreIgnored() {
        var other = view
        other["snapshots"] = Array((view["snapshots"] as! [Any]).reversed())
        other["waitState"] = ["pid": 999, "updatedAt": "2030-01-01T00:00:00Z", "runs": []]
        XCTAssertTrue(ShadowComparator.compare(swift: outputs(view, events: [["id": "e"]]), js: outputs(other, events: [["id": "e", "stall": ["x": 1]]])).isEmpty)
    }

    func testStallTextIsComparedOnlyForBeingPresent() {
        // the app language against the English wire line: same event, different words
        let swift = outputs(view, events: [["id": "e", "stallText": "整合器可能停了 · 最後活動 1 小時前"]])
        let js = outputs(view, events: [["id": "e", "stallText": "Integrator may have stopped · Last activity 1 hr ago", "stall": ["activityAgeSec": 3600]]])
        XCTAssertTrue(ShadowComparator.compare(swift: swift, js: js).isEmpty)
        let missing = ShadowComparator.compare(swift: swift, js: outputs(view, events: [["id": "e", "stallText": ""]]))
        XCTAssertEqual(missing.map(\.path), ["$[0].stallText"])
    }

    func testDoublesWithinToleranceAreEqual() {
        var other = view
        other["snapshots"] = [["target": ["pr": ["_0": "a/b", "_1": 2]], "n": 1.0 + 1e-9], ["target": ["pr": ["_0": "a/b", "_1": 1]], "n": 2.0]]
        XCTAssertTrue(ShadowComparator.compare(swift: outputs(view), js: outputs(other)).isEmpty)
    }

    func testAChangedValueIsFoundWithItsPath() {
        var other = view
        other["snapshots"] = [["target": ["pr": ["_0": "a/b", "_1": 2]], "n": 1.5], ["target": ["pr": ["_0": "a/b", "_1": 1]], "n": 2.0]]
        let d = ShadowComparator.compare(swift: outputs(view), js: outputs(other))
        XCTAssertEqual(d.count, 1)
        XCTAssertEqual(d.first?.output, "view")
        XCTAssertTrue(d.first?.path.hasSuffix(".n") ?? false, "\(d)")
    }

    func testAMissingKeyAnExtraRequestAnEventAndTheIntervalAreFound() {
        var other = view
        other["nextInterval"] = nil
        let d = ShadowComparator.compare(swift: outputs(view, requests: ["GET /a", "GET /b"], events: [["id": "x"]]),
                                         js: outputs(other, requests: ["GET /a", "GET /c"], events: [], next: 60))
        XCTAssertEqual(Set(d.map(\.output)), ["plan", "view", "events", "nextInterval"])
        XCTAssertTrue(d.contains { $0.output == "plan" && $0.path == "missing" && $0.swift == "GET /b" })
        XCTAssertTrue(d.contains { $0.output == "plan" && $0.path == "extra" && $0.js == "GET /c" })
    }

    func testABooleanIsNotANumber() {
        var out: [ShadowDiff] = []
        ShadowComparator.diff(true, 1, output: "x", into: &out)
        XCTAssertEqual(out.count, 1)
    }
}

final class TapeReplayTests: XCTestCase {
    private func entry(_ path: String, status: Int = 200, etag: String? = nil, sent: String? = nil, body: String = "{}", query: String? = nil, method: String = "GET") -> TapeEntry {
        TapeEntry(method: method, path: path, query: query, ifNoneMatch: sent, status: status, headers: etag.map { ["etag": $0] } ?? [:], body: body, failure: nil)
    }

    private func req(_ path: String, etag: String? = nil) -> EngineJSRequest {
        EngineJSRequest(method: "GET", url: "https://api.github.com" + path, headers: etag.map { ["If-None-Match": $0] } ?? [:], body: nil)
    }

    func testAnAnswerComesFromTheTapeAndEachEntryIsUsedOnce() {
        let t = TapeReplay([entry("/repos/a/b/pulls?state=open", body: "[1]")])
        guard case .response(let r) = t.answer(req("/repos/a/b/pulls?state=open")) else { return XCTFail() }
        XCTAssertEqual(r.body, "[1]")
        guard case .failure(let kind) = t.answer(req("/repos/a/b/pulls?state=open")) else { return XCTFail("a second ask is not on the tape") }
        XCTAssertEqual(kind, "offline")
        XCTAssertEqual(t.unexpected, ["GET /repos/a/b/pulls?state=open"])
    }

    func testARecorded304IsRepeatedOnlyForTheSameETag() {
        let e = entry("/x", status: 304, etag: "\"v1\"", sent: "\"v1\"", body: "{\"cached\":true}")
        guard case .response(let same) = TapeReplay([e]).answer(req("/x", etag: "\"v1\"")) else { return XCTFail() }
        XCTAssertEqual(same.status, 304)
        XCTAssertEqual(same.body, "")
        guard case .response(let other) = TapeReplay([e]).answer(req("/x")) else { return XCTFail() }
        XCTAssertEqual(other.status, 200)
        XCTAssertEqual(other.body, "{\"cached\":true}")
    }

    func testGraphQLIsMatchedByQueryText() {
        let t = TapeReplay([entry("/graphql", body: "{\"data\":{}}", query: "query { a }", method: "POST")])
        let hit = EngineJSRequest(method: "POST", url: "https://api.github.com/graphql", headers: [:], body: "{\"query\":\"query { a }\"}")
        let miss = EngineJSRequest(method: "POST", url: "https://api.github.com/graphql", headers: [:], body: "{\"query\":\"query { b }\"}")
        guard case .failure = t.answer(miss) else { return XCTFail() }
        guard case .response(let r) = t.answer(hit) else { return XCTFail() }
        XCTAssertEqual(r.body, "{\"data\":{}}")
        XCTAssertEqual(t.requested.first, "POST /graphql\nquery { b }")
    }

    private func rate(_ path: String, seq: Int, remaining: Int) -> TapeEntry {
        var e = entry(path)
        e = TapeEntry(method: e.method, path: e.path, query: nil, ifNoneMatch: nil, status: 200, headers: ["x-ratelimit-remaining": "\(remaining)"], body: "{}", failure: nil, seq: seq)
        return e
    }

    /// The rate-remaining differences of the first long run: the engines keep the quota of the answer that arrived last, so the replay
    /// has to hand answers over in the order the Swift client took them in, not in the order the other engine asked.
    func testAnswersAreDeliveredInTheOrderSwiftTookThemIn() {
        let t = TapeReplay([rate("/a", seq: 2, remaining: 4990), rate("/b", seq: 1, remaining: 4992), rate("/c", seq: 3, remaining: 4989)])
        var order: [String] = []
        let lock = NSLock()
        func done(_ name: String) -> (EngineJSOutcome) -> Void {
            { _ in lock.lock(); order.append(name); lock.unlock() }
        }
        t.deliver(req("/c"), done("c"))
        t.deliver(req("/a"), done("a"))
        XCTAssertEqual(order, [], "nothing is handed over while the first answer is still outstanding")
        t.deliver(req("/b"), done("b"))
        XCTAssertEqual(order, ["b", "a", "c"])
    }

    func testTheGateOpensWhenAnEarlierAnswerIsNeverAsked() {
        let t = TapeReplay([rate("/a", seq: 1, remaining: 10), rate("/b", seq: 2, remaining: 9)])
        let delivered = expectation(description: "delivered after the gate timeout")
        t.deliver(req("/b")) { _ in delivered.fulfill() }
        wait(for: [delivered], timeout: TapeReplay.gateTimeout + 2)
        XCTAssertEqual(t.requested, ["GET /b"])
    }

    func testAnswersWithoutASequenceNumberAreDeliveredAtOnce() {
        var got = false
        TapeReplay([entry("/x")]).deliver(req("/x")) { _ in got = true }
        XCTAssertTrue(got)
    }

    func testAFailureOnTheTapeIsAFailureOnReplay() {
        let f = TapeEntry(method: "GET", path: "/y", query: nil, ifNoneMatch: nil, status: 0, headers: [:], body: "", failure: "offline")
        guard case .failure(let kind) = TapeReplay([f]).answer(req("/y")) else { return XCTFail() }
        XCTAssertEqual(kind, "offline")
    }
}
#endif
