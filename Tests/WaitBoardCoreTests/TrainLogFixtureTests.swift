import XCTest
import Foundation
@testable import WaitBoardCore

/// The rules of the departure log, driven by the fixtures in test/trainlog/ that the TypeScript engine reads too.
private let fixtureDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("test/trainlog")

private func fixtureData(_ name: String) throws -> Data { try Data(contentsOf: fixtureDir.appendingPathComponent(name)) }
private func fixtureObject(_ name: String) throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: fixtureData(name)) as? [String: Any]) }
private func iso(_ s: Any?) -> Date? { Date.parseISO(s as? String) }

private func decoder() -> JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
private func snapshot(_ o: Any?) throws -> TrainLogSnapshot {
    try decoder().decode(TrainLogSnapshot.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(o)))
}

final class TrainLogFixtureTests: XCTestCase {
    func testClassify() throws {
        let cases = try XCTUnwrap(fixtureObject("classify.json")["cases"] as? [[String: Any]])
        XCTAssertGreaterThan(cases.count, 15)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let expect = try XCTUnwrap(c["expect"] as? [String: Any])
            let got = TrainLog.classify(comment: c["comment"] as? String, merged: c["merged"] as? Bool ?? false, members: c["members"] as? [Int] ?? [])
            XCTAssertEqual(got.outcome.rawValue, expect["outcome"] as? String, name)
            XCTAssertEqual(got.removed, expect["removed"] as? [Int], name)
            XCTAssertEqual(got.reason, expect["reason"] as? String, name)
        }
    }

    func testClosingCommentTrustsOnlyTheIntegrator() throws {
        for c in try XCTUnwrap(fixtureObject("closing.json")["cases"] as? [[String: Any]]) {
            let comments = (c["comments"] as? [[String: Any]] ?? []).map { (author: $0["author"] as? String, body: $0["body"] as? String ?? "") }
            XCTAssertEqual(TrainLog.closingComment(comments, prAuthor: c["prAuthor"] as? String, integrators: Set(c["integrators"] as? [String] ?? [])), c["expect"] as? String, c["name"] as? String ?? "?")
        }
    }

    func testIncrementalPageAndPaging() throws {
        let f = try fixtureObject("incremental.json")
        for c in try XCTUnwrap(f["cases"] as? [[String: Any]]) {
            let items = (c["items"] as? [[String: Any]] ?? []).map { (number: $0["number"] as? Int ?? 0, isTrain: $0["isTrain"] as? Bool ?? false, updatedAt: iso($0["updatedAt"])) }
            let got = TrainLog.incrementalPage(items, settled: Set(c["settled"] as? [Int] ?? []), latestClosedAt: iso(c["latestClosedAt"]))
            let expect = try XCTUnwrap(c["expect"] as? [String: Any])
            XCTAssertEqual(got.take, expect["take"] as? [Int], c["name"] as? String ?? "?")
            XCTAssertEqual(got.consumed, expect["consumed"] as? Int, c["name"] as? String ?? "?")
            XCTAssertEqual(got.stop, expect["stop"] as? Bool, c["name"] as? String ?? "?")
        }
        for c in try XCTUnwrap(f["paging"] as? [[String: Any]]) {
            let got = TrainLog.wantsAnotherPage(page: c["page"] as? Int ?? 0, count: c["count"] as? Int ?? 0, oldestCreated: iso(c["oldestCreated"]), cutoff: iso(c["cutoff"]) ?? .distantPast, maxPages: c["maxPages"] as? Int ?? 5)
            XCTAssertEqual(got, c["expect"] as? Bool, c["name"] as? String ?? "?")
        }
    }

    func testSnapshotWireFormatRoundTrips() throws {
        let f = try fixtureObject("snapshot.json")
        let wire = try XCTUnwrap(f["snapshot"])
        let s = try snapshot(wire)
        XCTAssertEqual(s.repos.count, 2)
        XCTAssertNil(s.repos[0].runs[0].url, "the usual URL is left out")
        XCTAssertEqual(s.allRuns.first?.members.first?.url, "https://github.com/acme/widget/pull/101", "and comes back")
        XCTAssertEqual(s.allRuns.first { $0.number == 230 }?.url, "https://ghe.example.com/acme/widget/pull/230")
        // writes the same JSON it read (keys, absent optionals, ISO dates)
        let again = try XCTUnwrap(JSONSerialization.jsonObject(with: s.encoded()) as? NSDictionary)
        XCTAssertEqual(again, wire as? NSDictionary)
        XCTAssertEqual(s.encoded().count, f["canonicalBytes"] as? Int)
        XCTAssertFalse(String(decoding: s.encoded(), as: UTF8.self).contains("\\/"), "slashes are not escaped")
    }

    func testBuild() throws {
        let f = try fixtureObject("build.json")
        let runs = try decoder().decode([TrainRun].self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(f["runs"])))
        let built = TrainLogSnapshot.build(runs, now: try XCTUnwrap(iso(f["now"])))
        XCTAssertEqual(built, try snapshot(f["expect"]))
    }

    func testTrimDropsTheOldestRunsFirst() throws {
        let f = try fixtureObject("trim.json")
        let big = try snapshot(f["snapshot"])
        let limit = try XCTUnwrap(f["limit"] as? Int)
        XCTAssertEqual(big.encoded().count, f["fullBytes"] as? Int)
        let trimmed = big.trimmed(toBytes: limit)
        XCTAssertEqual(trimmed, try snapshot(f["expect"]))
        XCTAssertEqual(trimmed.encoded().count, f["expectBytes"] as? Int)
        XCTAssertLessThanOrEqual(trimmed.encoded().count, limit)
        XCTAssertEqual(big.trimmed(toBytes: 10_000_000), big, "a snapshot that fits is left alone")
        XCTAssertTrue(big.trimmed(toBytes: 10).isEmpty)
    }

    func testTheDefaultLimitIsSixtyFourKiB() {
        XCTAssertEqual(TrainLogSnapshot.maxBytes, 64 * 1024)
        // a busy repo for a month: many runs with long titles stay under the limit once trimmed
        let runs = (0..<2000).map { i in
            TrainRun(repo: "acme/widget", number: i, title: String(repeating: "t", count: 200), url: "https://github.com/acme/widget/pull/\(i)", startedAt: t0.addingTimeInterval(-Double(i) * 600),
                     endedAt: t0.addingTimeInterval(-Double(i) * 600 + 300), outcome: .landed,
                     members: (0..<4).map { TrainRunMember(number: i * 10 + $0, title: String(repeating: "m", count: 200), author: "someone", url: "https://github.com/acme/widget/pull/\(i * 10 + $0)", merged: true) },
                     reason: String(repeating: "r", count: 400), resolved: true)
        }
        let full = TrainLogSnapshot.build(runs, now: t0)
        XCTAssertGreaterThan(full.encoded().count, TrainLogSnapshot.maxBytes)
        let t = full.trimmed()
        XCTAssertLessThanOrEqual(t.encoded().count, TrainLogSnapshot.maxBytes)
        XCTAssertEqual(t.allRuns.first?.number, 0, "the newest run stays")
        XCTAssertGreaterThan(t.allRuns.count, 20)
    }

    func testMergeNeverOverwritesAnEndedTrain() throws {
        let f = try fixtureObject("merge.json")
        let taken = TrainLogSnapshot.merge(existing: try snapshot(f["existing"]).allRuns, incoming: try snapshot(f["incoming"]))
        let expect = (try XCTUnwrap(f["expectTaken"] as? [[String: Any]])).map { "\($0["repo"] as? String ?? "")#\($0["number"] as? Int ?? 0) resolved=\($0["resolved"] as? Bool ?? true)" }
        XCTAssertEqual(taken.map { "\($0.repo.lowercased())#\($0.number) resolved=\($0.resolved)" }, expect)
    }

    func testMergeIntoHistory() throws {
        let f = try fixtureObject("merge.json")
        // the fixture's times are around 2027-01-15
        let t0 = try XCTUnwrap(iso((f["incoming"] as? [String: Any])?["generatedAt"]))
        let h = History(path: NSTemporaryDirectory() + "trainlog-\(UUID().uuidString).sqlite")
        for r in try snapshot(f["existing"]).allRuns { h.saveTrainRun(r) }
        let inc = try snapshot(f["incoming"])
        let known: Set<String> = ["acme/widget", "acme/new"]
        XCTAssertEqual(h.mergeTrainLog(inc, knownRepos: known, hosts: [], now: t0), 4)
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 1)?.members.first?.title, "settled local", "an ended train is not overwritten")
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 2)?.outcome, .landed, "one still out is ended by the incoming")
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 2)?.resolved, false, "but not settled: this device reads the comment itself when it holds the lease")
        XCTAssertNil(h.trainRun(repo: "acme/widget", number: 900), "a number far above the local ones is refused")
        XCTAssertEqual(h.trainRun(repo: "acme/new", number: 1)?.outcome, .landed)
        XCTAssertEqual(h.trainLogUpdatedAt(repo: "acme/widget"), inc.generatedAt)
        XCTAssertEqual(h.mergeTrainLog(inc, knownRepos: known, hosts: [], now: t0), 0, "merging the same snapshot again changes nothing")
    }

    func testSanitizedKeepsOnlyWhatChecksOut() throws {
        let f = try fixtureObject("sanitize.json")
        let raw = try snapshot(f["raw"])
        let got = raw.sanitized(now: try XCTUnwrap(iso(f["now"])), knownRepos: Set(f["knownRepos"] as? [String] ?? []), hosts: Set(f["hosts"] as? [String] ?? []))
        XCTAssertEqual(got, try snapshot(f["expect"]))
    }

    func testSanitizedRefusesAnOversizedOrForeignSnapshot() throws {
        let f = try fixtureObject("sanitize.json")
        let now = try XCTUnwrap(iso(f["now"]))
        var big = try snapshot(f["expect"])
        big.repos[0].runs = (0..<2000).map { i in var r = big.repos[0].runs[0]; r.number = i + 1; r.title = String(repeating: "t", count: 80); r.reason = String(repeating: "r", count: 160); return r }
        XCTAssertGreaterThan(big.encoded().count, TrainLogSnapshot.maxBytes)
        XCTAssertTrue(big.sanitized(now: now, knownRepos: ["acme/widget"], hosts: []).isEmpty, "over 64 KiB: refused whole")
        var other = try snapshot(f["expect"])
        other.schema = 2
        XCTAssertTrue(other.sanitized(now: now, knownRepos: ["acme/widget"], hosts: []).isEmpty)
        XCTAssertTrue(try snapshot(f["expect"]).sanitized(now: now, knownRepos: [], hosts: []).isEmpty, "no known train repo: nothing taken")
    }

    func testCountsAreCapped() throws {
        let f = try fixtureObject("sanitize.json")
        let now = try XCTUnwrap(iso(f["now"]))
        var s = try snapshot(f["expect"])
        let run = s.repos[0].runs[0]
        s.repos = (0..<60).map { TrainLogSnapshot.Repo(repo: "acme/r\($0)", runs: [run]) }
        let known = Set(s.repos.map { $0.repo })
        XCTAssertEqual(s.sanitized(now: now, knownRepos: known, hosts: []).repos.count, TrainLogSnapshot.maxRepos)
    }

    func testUnreadableSnapshotsNeverThrow() throws {
        let d = decoder()
        for text in ["5", "\"x\"", "[]", "{}", "{\"schema\":1}", "{\"schema\":2,\"generatedAt\":\"2027-01-15T12:00:00Z\",\"repos\":[]}",
                     "{\"schema\":1,\"generatedAt\":\"2027-01-15T12:00:00Z\",\"repos\":\"no\"}",
                     "{\"schema\":1,\"generatedAt\":\"2027-01-15T12:00:00Z\",\"repos\":[5,{\"repo\":3},{\"repo\":\"a/b\",\"runs\":[1,{\"number\":\"x\"}]}]}"] {
            let s = try d.decode(TrainLogSnapshot.self, from: Data(text.utf8))
            XCTAssertTrue(s.allRuns.isEmpty, text)
        }
        let good = try d.decode(TrainLogSnapshot.self, from: Data("{\"schema\":1,\"generatedAt\":\"2027-01-15T12:00:00Z\",\"repos\":[5,{\"repo\":\"a/b\",\"runs\":[1,{\"number\":3,\"title\":\"t\",\"startedAt\":\"2027-01-15T12:00:00Z\",\"outcome\":\"warp\",\"members\":[],\"resolved\":true}]}]}".utf8))
        XCTAssertEqual(good.allRuns.map(\.number), [3], "a bad element costs only itself")
        XCTAssertEqual(good.allRuns.first?.outcome, .unknown, "an outcome this build does not know reads as unknown")
    }

    func testStatsOverASnapshot() throws {
        let f = try fixtureObject("stats.json")
        let s = try snapshot(f["snapshot"])
        let now = try XCTUnwrap(iso(f["now"]))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: f["timeZone"] as? String ?? "UTC"))
        let ranges = try XCTUnwrap(f["ranges"] as? [String: [String: Any]])
        for (key, want) in ranges {
            let range = try XCTUnwrap(TrainLogRange(rawValue: key))
            XCTAssertEqual(range.days, want["days"] as? Int)
            let sum = TrainLogStats.summary(s, repo: f["repo"] as? String ?? "", range: range, now: now)
            let e = try XCTUnwrap(want["summary"] as? [String: Any])
            XCTAssertEqual([sum.departures, sum.landed, sum.failed, sum.voided, sum.onTheRoad, sum.carriedPRs],
                           ["departures", "landed", "failed", "voided", "onTheRoad", "carriedPRs"].map { e[$0] as? Int ?? -1 }, key)
            XCTAssertEqual(sum.averageInterval, e["averageInterval"] as? Double, key)
            XCTAssertEqual(sum.medianDuration, e["medianDuration"] as? Double, key)
            let daily = TrainLogStats.dailyCounts(s, repo: f["repo"] as? String ?? "", range: range, now: now, calendar: cal)
            XCTAssertEqual(daily.map(\.count), want["dailyCounts"] as? [Int], key)
        }
    }
}

final class TrainLogSharingTests: XCTestCase {
    func testHandoffCarriesTheLogAndAnOldOneStillDecodes() throws {
        var prefs = Prefs()
        prefs.trainRepos = [TrainConfig(repo: "acme/widget")]
        let from = Engine(client: GitHubClient(transport: URLRouteTransport(), tokenSource: { "t" }), history: History(path: NSTemporaryDirectory() + "tl-\(UUID().uuidString).sqlite"), prefs: prefs)
        let run = TrainRun(repo: "acme/widget", number: 5, title: "train: #1", url: "https://github.com/acme/widget/pull/5", startedAt: t0.addingTimeInterval(-3600), endedAt: t0.addingTimeInterval(-3000),
                           outcome: .landed, members: [TrainRunMember(number: 1, title: "a", author: "x", url: "https://github.com/acme/widget/pull/1", merged: true)], resolved: true)
        from.history.saveTrainRun(run)
        let state = from.exportState(now: t0)
        XCTAssertEqual(state.trainLog?.allRuns.map(\.number), [5])
        let json = try JSONEncoder().encode(state)

        let to = Engine(client: GitHubClient(transport: URLRouteTransport(), tokenSource: { "t" }), history: History(path: NSTemporaryDirectory() + "tl-\(UUID().uuidString).sqlite"), prefs: prefs)
        to.importState(try JSONDecoder().decode(EngineState.self, from: json), now: t0)
        XCTAssertEqual(to.history.trainRun(repo: "acme/widget", number: 5)?.outcome, .landed, "the next holder starts with the history")

        // a repo this device does not know as a train repo is not taken in
        let stranger = Engine(client: GitHubClient(transport: URLRouteTransport(), tokenSource: { "t" }), history: History(path: NSTemporaryDirectory() + "tl-\(UUID().uuidString).sqlite"))
        stranger.importState(try JSONDecoder().decode(EngineState.self, from: json), now: t0)
        XCTAssertNil(stranger.history.trainRun(repo: "acme/widget", number: 5))

        // a broken log does not spoil the handoff
        var broken = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        broken["trainLog"] = ["schema": "x", "repos": 7]
        let still = try JSONDecoder().decode(EngineState.self, from: JSONSerialization.data(withJSONObject: broken))
        XCTAssertTrue(still.trainLog?.isEmpty ?? true)
        XCTAssertEqual(still.view.snapshots, state.view.snapshots)

        // a handoff from a holder that knows nothing of the log
        var o = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        o["trainLog"] = nil
        let old = try JSONDecoder().decode(EngineState.self, from: JSONSerialization.data(withJSONObject: o))
        XCTAssertNil(old.trainLog)
    }

    func testEngineMayRequestOnlyWhileItHoldsTheLease() {
        let e = Engine(client: GitHubClient(transport: URLRouteTransport(), tokenSource: { "t" }), history: History(path: NSTemporaryDirectory() + "tl-\(UUID().uuidString).sqlite"))
        e.mode = .standalone
        XCTAssertTrue(e.canRequestGitHub)
        e.mode = .holder; e.fence = { true }
        XCTAssertTrue(e.canRequestGitHub)
        e.fence = { false }
        XCTAssertFalse(e.canRequestGitHub, "the lease was lost")
        e.mode = .follower
        XCTAssertFalse(e.canRequestGitHub)
        e.mode = .degraded
        XCTAssertFalse(e.canRequestGitHub)
    }

    func testNothingToShareIsNil() {
        XCTAssertNil(History(path: NSTemporaryDirectory() + "tl-\(UUID().uuidString).sqlite").trainLogSnapshot(now: t0))
    }
}
