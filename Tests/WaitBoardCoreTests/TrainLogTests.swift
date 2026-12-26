import XCTest
import Foundation
@testable import WaitBoardCore

private let iso: ISO8601DateFormatter = ISO8601DateFormatter()
private func stamp(_ d: Date) -> String { iso.string(from: d) }

/// A PR as the pulls API returns it.
private func pull(_ n: Int, _ title: String, user: String = "dev", created: Date, closed: Date? = nil, merged: Date? = nil, train: Bool = false, body: String = "") -> String {
    let ref = train ? "train/\(n)" : "feat-\(n)"
    let jsonBody = body.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n")
    return """
    {"number":\(n),"title":"\(title)","state":"\(closed == nil ? "open" : "closed")","html_url":"https://github.com/Acme/Widget/pull/\(n)","user":{"login":"\(user)"},
     "created_at":"\(stamp(created))","updated_at":"\(stamp(closed ?? created))","closed_at":\(closed.map { "\"\(stamp($0))\"" } ?? "null"),"merged_at":\(merged.map { "\"\(stamp($0))\"" } ?? "null"),
     "body":"\(jsonBody)","head":{"ref":"\(ref)","sha":"abc","repo":{"full_name":"Acme/Widget"}}}
    """
}

private func meta(_ numbers: [Int]) -> String { "<!-- merge-train-meta {\"members\":[\(numbers.map { "{\"number\":\($0)}" }.joined(separator: ","))]} -->" }
private func comment(_ body: String) -> String { "{\"body\":\"\(body)\",\"user\":{\"login\":\"bot\"}}" }

private let config = TrainConfig(repo: "Acme/Widget")

private func temp() -> History {
    let dir = NSTemporaryDirectory() + "trainlog-\(UUID().uuidString)"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return History(path: dir + "/h.sqlite")
}

private func makeRun(_ n: Int, at start: Date, minutes: Double = 20, outcome: TrainOutcome = .landed, members: [Int] = [101], resolved: Bool = true) -> TrainRun {
    TrainRun(repo: "acme/widget", number: n, title: "train: #\(members.first ?? 0)", url: "https://github.com/Acme/Widget/pull/\(n)", startedAt: start,
             endedAt: outcome == .onTheRoad ? nil : start.addingTimeInterval(minutes * 60), outcome: outcome,
             members: members.map { TrainRunMember(number: $0, title: "PR \($0)", author: "dev\($0)", url: "https://github.com/Acme/Widget/pull/\($0)", merged: outcome == .landed) },
             resolved: resolved)
}

final class TrainLogClassifyTests: XCTestCase {
    func testLanded() {
        let c = TrainLog.classify(comment: "🚂 Train closed: All members merged. staging deployed (abc1234).", members: [1, 2])
        XCTAssertEqual(c, TrainClosure(outcome: .landed, removed: [], reason: nil))
        XCTAssertEqual(TrainLog.classify(comment: "🚂 Train closed: All members merged. staging not pushed (--no-deploy).").outcome, .landed)
    }

    func testRemovedMemberKeepsNumberAndNestedReason() {
        let c = TrainLog.classify(comment: "🚂 Train closed: #4849 was removed (Train #4894 failed (lint, test); this was a member); the next tick reassembles with the remaining members.")
        XCTAssertEqual(c.outcome, .failed)
        XCTAssertEqual(c.removed, [4849])
        XCTAssertEqual(c.reason, "Train #4894 failed (lint, test); this was a member")
    }

    func testOnlyMemberRemovedNamesTheMemberFromTheBody() {
        let c = TrainLog.classify(comment: "🚂 Train closed: CI failed; the only member was removed.", members: [77])
        XCTAssertEqual(c.outcome, .failed)
        XCTAssertEqual(c.removed, [77])
        XCTAssertEqual(TrainLog.classify(comment: "🚂 Train closed: CI failed; the only member was removed.", members: [1, 2]).removed, [])
    }

    func testBisectIsAFailure() {
        let c = TrainLog.classify(comment: "🚂 Train closed: CI failed and the log does not say who is at fault; bisecting: first ride with only #1 #2.")
        XCTAssertEqual(c.outcome, .failed)
        XCTAssertTrue(c.reason?.hasPrefix("CI failed and the log") == true)
    }

    func testEveryVoidReason() {
        let voids = [
            "🚂 Train closed: Members #4822 changed; the next tick reassembles.",
            "🚂 Train closed: Members #1 #2 changed while CI was running; the next tick reassembles.",
            "🚂 Train closed: main advanced from a direct merge while CI was running, so the members must be re-verified against the new main; the next tick reassembles.",
            "🚂 Train closed: #5 changed (head or base) just before its merge; the next tick reassembles. Already merged: #3 #4.",
            "🚂 Train closed: Meta is not trustworthy (sha mismatch); voided, the next tick reassembles.",
        ]
        for text in voids { XCTAssertEqual(TrainLog.classify(comment: text).outcome, .voided, text) }
    }

    func testMergeFailureHaltsTheIntegrator() {
        let c = TrainLog.classify(comment: "🚂 #88 merge failed; stopping here. Already merged: #3. Needs manual handling.\n\n```\nboom\n```")
        XCTAssertEqual(c.outcome, .failed)
        XCTAssertEqual(c.removed, [88])
        XCTAssertFalse(c.reason?.contains("boom") ?? true)
    }

    func testUnknownAndMergedFallbacks() {
        XCTAssertEqual(TrainLog.classify(comment: nil).outcome, .unknown)
        XCTAssertEqual(TrainLog.classify(comment: "🚂 Train closed: something new").outcome, .unknown)
        XCTAssertEqual(TrainLog.classify(comment: "hello").outcome, .unknown)
        XCTAssertEqual(TrainLog.classify(comment: nil, merged: true).outcome, .landed)
    }

    func testReasonIsCut() {
        let long = String(repeating: "x", count: 1000)
        let c = TrainLog.classify(comment: "🚂 Train closed: #9 was removed (\(long)); the next tick reassembles.")
        XCTAssertEqual(c.reason?.count, TrainLog.reasonLimit)
        XCTAssertTrue(c.reason?.hasSuffix("…") == true)
    }
}

final class TrainLogParseTests: XCTestCase {
    func testMetaMembersAndBulletFallback() {
        XCTAssertEqual(TrainFetcher.members(body: "text\n\(meta([4822, 4830]))\nmore"), [4822, 4830])
        XCTAssertEqual(TrainFetcher.members(body: "Members:\n- #12 a\n- #13 b\n"), [12, 13])
        XCTAssertEqual(TrainFetcher.members(body: ""), [])
    }

    func testRunFromClosedAndOpenPull() throws {
        let closed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(pull(50, "train: #1 #2", user: "bot", created: t0, closed: t0.addingTimeInterval(1200), train: true, body: meta([1, 2])).utf8)) as? [String: Any])
        let r = try XCTUnwrap(TrainLog.run(from: closed, config: config))
        XCTAssertEqual(r.number, 50)
        XCTAssertEqual(r.members.map(\.number), [1, 2])
        XCTAssertEqual(r.duration, 1200)
        XCTAssertEqual(r.outcome, .unknown)
        let open = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(pull(51, "train: #3", created: t0, train: true, body: meta([3])).utf8)) as? [String: Any])
        let o = try XCTUnwrap(TrainLog.run(from: open, config: config))
        XCTAssertEqual(o.outcome, .onTheRoad)
        XCTAssertNil(o.endedAt)
        XCTAssertNil(o.duration)
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(pull(52, "feat: x", created: t0).utf8)) as? [String: Any])
        XCTAssertNil(TrainLog.run(from: plain, config: config))
    }

    func testTrainPRInfoCreatedAtStaysOffTheWire() throws {
        let info = TrainPRInfo(number: 1, title: "train: #2", url: "u", author: "a", headSha: "s", updatedAt: t0, members: [2], createdAt: t0)
        let text = String(decoding: try JSONEncoder().encode(info), as: UTF8.self)
        XCTAssertFalse(text.contains("createdAt"))
        XCTAssertNil(try JSONDecoder().decode(TrainPRInfo.self, from: Data(text.utf8)).createdAt)
    }
}

final class TrainLogStatsTests: XCTestCase {
    var cal: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
    // 2027-01-15 08:00 UTC
    var noon: Date { cal.date(from: DateComponents(year: 2027, month: 1, day: 15, hour: 12))! }

    func testSummary() {
        let runs = [makeRun(1, at: noon.addingTimeInterval(-6 * 3600), minutes: 10, members: [1, 2]),
                    makeRun(2, at: noon.addingTimeInterval(-4 * 3600), minutes: 30, outcome: .failed, members: [2, 3]),
                    makeRun(3, at: noon.addingTimeInterval(-2 * 3600), minutes: 20, outcome: .voided, members: [3]),
                    makeRun(4, at: noon.addingTimeInterval(-1800), outcome: .onTheRoad, members: [4])]
        let s = TrainLogStats.summary(runs)
        XCTAssertEqual([s.departures, s.landed, s.failed, s.voided, s.onTheRoad], [4, 1, 1, 1, 1])
        // gaps 2h, 2h, 1.5h
        XCTAssertEqual(try XCTUnwrap(s.averageInterval), (7200 + 7200 + 5400) / 3, accuracy: 0.001)
        XCTAssertEqual(s.medianDuration, 20 * 60)   // 10, 20, 30 minutes; the train on the road has none yet
        XCTAssertEqual(s.carriedPRs, 4)
        XCTAssertNil(TrainLogStats.summary([runs[0]]).averageInterval)
        XCTAssertNil(TrainLogStats.summary([]).medianDuration)
    }

    func testDailyCountsFillQuietDays() {
        let runs = [makeRun(1, at: noon), makeRun(2, at: noon.addingTimeInterval(3600)), makeRun(3, at: noon.addingTimeInterval(-86400 * 2))]
        let days = TrainLogStats.dailyCounts(runs, days: 7, now: noon.addingTimeInterval(7200), calendar: cal)
        XCTAssertEqual(days.count, 7)
        XCTAssertEqual(days.map(\.count), [0, 0, 0, 0, 1, 0, 2])
        XCTAssertEqual(days.last?.day, cal.startOfDay(for: noon))
        XCTAssertEqual(days.first?.day, cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: noon)))
    }

    func testWithinRange() {
        let runs = [makeRun(1, at: noon.addingTimeInterval(-23 * 3600)), makeRun(2, at: noon.addingTimeInterval(-25 * 3600))]
        XCTAssertEqual(TrainLogStats.within(runs, range: .day, now: noon).map(\.number), [1])
        XCTAssertEqual(TrainLogStats.within(runs, range: .week, now: noon).count, 2)
    }
}

final class TrainLogHistoryTests: XCTestCase {
    func testSaveReadAndUpsert() {
        let h = temp()
        let r = makeRun(10, at: t0, outcome: .failed, members: [1, 2])
        var failed = r
        failed.removed = [2]; failed.reason = "lint"
        h.saveTrainRun(failed)
        let back = h.trainRun(repo: "Acme/Widget", number: 10)
        XCTAssertEqual(back, failed)
        XCTAssertEqual(back?.members.map(\.author), ["dev1", "dev2"])
        var again = failed
        again.outcome = .landed
        h.saveTrainRun(again)
        XCTAssertEqual(h.trainRuns(repo: "acme/widget", since: t0.addingTimeInterval(-1)).count, 1)
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 10)?.outcome, .landed)
    }

    func testRunsFilterByRepoAndSinceNewestFirst() {
        let h = temp()
        h.saveTrainRun(makeRun(1, at: t0))
        h.saveTrainRun(makeRun(2, at: t0.addingTimeInterval(3600)))
        var other = makeRun(3, at: t0.addingTimeInterval(7200))
        other.repo = "acme/other"
        h.saveTrainRun(other)
        XCTAssertEqual(h.trainRuns(repo: "Acme/Widget", since: t0).map(\.number), [2, 1])
        XCTAssertEqual(h.trainRuns(repo: "Acme/Widget", since: t0.addingTimeInterval(1800)).map(\.number), [2])
    }

    func testUnsettledRuns() {
        let h = temp()
        h.saveTrainRun(makeRun(1, at: t0))
        h.saveTrainRun(makeRun(2, at: t0.addingTimeInterval(10), outcome: .onTheRoad))
        h.saveTrainRun(makeRun(3, at: t0.addingTimeInterval(20), outcome: .unknown, resolved: false))
        XCTAssertEqual(Set(h.unsettledTrainRuns(repo: "acme/widget").map(\.number)), [2, 3])
    }

    func testNinetyDayRetention() {
        let h = temp()
        let now = t0.addingTimeInterval(200 * 86400)
        h.saveTrainRun(makeRun(1, at: now.addingTimeInterval(-91 * 86400)))
        h.saveTrainRun(makeRun(2, at: now.addingTimeInterval(-89 * 86400)))
        h.cacheTrainMember(repo: "acme/widget", TrainRunMember(number: 1, title: "old", author: nil, url: "", merged: true), at: now.addingTimeInterval(-91 * 86400))
        // a shorter general history setting does not shorten the departure log
        h.purge(olderThanDays: 7, now: now)
        XCTAssertEqual(h.trainRuns(repo: "acme/widget", since: .distantPast).map(\.number), [2])
        XCTAssertNil(h.cachedTrainMember(repo: "acme/widget", number: 1))
    }

    func testClearAllForgetsTheDepartureLog() {
        let h = temp()
        h.saveTrainRun(makeRun(1, at: t0))
        h.cacheTrainMember(repo: "acme/widget", TrainRunMember(number: 1, title: "a", author: nil, url: "", merged: true), at: t0)
        h.markTrainLogBackfilled(repo: "acme/widget", at: t0)
        h.clearAll()
        XCTAssertTrue(h.trainRuns(repo: "acme/widget", since: .distantPast).isEmpty)
        XCTAssertNil(h.cachedTrainMember(repo: "acme/widget", number: 1))
        XCTAssertNil(h.trainLogBackfilledAt(repo: "acme/widget"), "the next look is a backfill again")
    }

    func testUnknownTrainsAreReadAgainOncePerClassifierVersion() {
        let h = temp()
        var unknown = makeRun(1, at: t0); unknown.outcome = .unknown; unknown.resolved = true
        var landed = makeRun(2, at: t0); landed.outcome = .landed; landed.resolved = true
        h.saveTrainRun(unknown); h.saveTrainRun(landed)
        XCTAssertEqual(h.reopenUnknownTrainRuns(repo: "Acme/Widget", classifier: 2), 1)
        XCTAssertEqual(h.unsettledTrainRuns(repo: "acme/widget").map(\.number), [1], "only the unknown one is read again")
        h.saveTrainRun(unknown)
        XCTAssertEqual(h.reopenUnknownTrainRuns(repo: "acme/widget", classifier: 2), 0, "once per version")
        XCTAssertEqual(h.reopenUnknownTrainRuns(repo: "acme/widget", classifier: 3), 1)
    }

    func testIntegratorsAreAuthorsOfTrainsWhoseMembersGitHubMerged() {
        let h = temp()
        var a = makeRun(1, at: t0, members: [101]); a.author = "Alice"
        var b = makeRun(2, at: t0, outcome: .unknown, members: [102]); b.author = "bob"
        var c = makeRun(3, at: t0, members: [103]); c.author = "mallory"   // landed by its own comment, members flagged merged, but GitHub never said so
        h.saveTrainRun(a); h.saveTrainRun(b); h.saveTrainRun(c)
        h.cacheTrainMember(repo: "acme/widget", TrainRunMember(number: 101, title: "x", author: "d", url: "u", merged: true), at: t0)
        h.cacheTrainMember(repo: "acme/widget", TrainRunMember(number: 102, title: "x", author: "d", url: "u", merged: true), at: t0)
        h.cacheTrainMember(repo: "acme/widget", TrainRunMember(number: 103, title: "x", author: "d", url: "u", merged: false), at: t0)
        XCTAssertEqual(h.trainIntegrators(repo: "Acme/Widget"), ["alice", "bob"])
    }

    /// It is asked on every write of the state: a long log must not make it slow (it took seconds when each cached member read every member list again).
    func testIntegratorsOfALongLogAreFoundQuickly() {
        let h = temp()
        for n in 0..<400 {
            let members = (0..<4).map { TrainRunMember(number: 10_000 + n * 4 + $0, title: "A change with a title of a usual length", author: "dev", url: "https://github.com/acme/widget/pull/1", merged: true) }
            h.saveTrainRun(TrainRun(repo: "acme/widget", number: n, title: "Train", url: "u", startedAt: t0, endedAt: t0, outcome: .landed, members: members, author: "bot"))
            for m in members { h.cacheTrainMember(repo: "acme/widget", m, at: t0) }
        }
        let start = Date()
        for _ in 0..<5 { XCTAssertEqual(h.trainIntegrators(repo: "acme/widget"), ["bot"]) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testMemberCacheAndBackfillMark() {
        let h = temp()
        let m = TrainRunMember(number: 5, title: "Fix", author: "ann", url: "https://github.com/Acme/Widget/pull/5", merged: true)
        h.cacheTrainMember(repo: "Acme/Widget", m, at: t0)
        XCTAssertEqual(h.cachedTrainMember(repo: "acme/widget", number: 5), m)
        XCTAssertNil(h.trainLogBackfilledAt(repo: "acme/widget"))
        h.markTrainLogBackfilled(repo: "Acme/Widget", at: t0)
        XCTAssertEqual(h.trainLogBackfilledAt(repo: "acme/widget"), t0)
    }
}

final class TrainLogPagingTests: XCTestCase {
    let cutoff = t0.addingTimeInterval(-30 * 86400)

    func testStopsOnShortPageOldPageOrLimit() {
        XCTAssertTrue(TrainLog.wantsAnotherPage(page: 1, count: 100, oldestCreated: t0, cutoff: cutoff, maxPages: 5))
        XCTAssertFalse(TrainLog.wantsAnotherPage(page: 1, count: 99, oldestCreated: t0, cutoff: cutoff, maxPages: 5), "a short page is the last one")
        XCTAssertFalse(TrainLog.wantsAnotherPage(page: 1, count: 100, oldestCreated: cutoff.addingTimeInterval(-1), cutoff: cutoff, maxPages: 5), "reached 30 days back")
        XCTAssertFalse(TrainLog.wantsAnotherPage(page: 5, count: 100, oldestCreated: t0, cutoff: cutoff, maxPages: 5), "at most 5 pages")
        XCTAssertFalse(TrainLog.wantsAnotherPage(page: 1, count: 100, oldestCreated: nil, cutoff: cutoff, maxPages: 5))
    }

    private func fullPage(_ page: Int) -> String {
        // 100 ordinary PRs per page, all newer than the cutoff
        let items: [String] = (0..<100).map { (i: Int) -> String in
            let n: Int = 10_000 - page * 100 - i
            let created: Date = t0.addingTimeInterval(-Double(page * 100 + i) * 60)
            return pull(n, "feat", created: created, closed: t0)
        }
        return "[" + items.joined(separator: ",") + "]"
    }

    func testBackfillAsksForThirtyPagesAtMost() {
        let h = temp()
        let t = URLRouteTransport()
        for p in (1...31).reversed() { t.json("page=\(p)", fullPage(p)) }   // page=31 before page=3: the first route that matches answers
        let client = GitHubClient(transport: t, tokenSource: { "t" })
        XCTAssertNoThrow(try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0, openTrain: nil).get())
        XCTAssertEqual(t.urls.filter { $0.contains("state=closed") }.count, TrainLogFetcher.backfillPages)
        XCTAssertNotNil(h.trainLogBackfilledAt(repo: "acme/widget"))
        XCTAssertEqual(h.trainLogBackfillPages(repo: "acme/widget"), TrainLogFetcher.backfillPages)
    }

    func testABackfillAllowedFewerPagesReadsBackOnceMore() throws {
        let h = temp()
        h.saveTrainRun(makeRun(1, at: t0.addingTimeInterval(-3600)))
        h.markTrainLogBackfilled(repo: "acme/widget", at: t0.addingTimeInterval(-86400))   // by an older build: no page count kept
        let t = URLRouteTransport()
        t.json("state=closed", "[" + pull(7, "feat", created: t0.addingTimeInterval(-3600), closed: t0) + "]")
        let client = GitHubClient(transport: t, tokenSource: { "t" })
        try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0, openTrain: nil).get()
        XCTAssertTrue(t.urls[0].contains("sort=created"), "read back by creation date again")
        XCTAssertEqual(h.trainLogBackfillPages(repo: "acme/widget"), TrainLogFetcher.backfillPages)
        try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0.addingTimeInterval(900), openTrain: nil).get()
        XCTAssertTrue(t.urls.last!.contains("sort=updated"), "and only once")
    }

    func testBackfillStopsOnShortPageAndLaterRoundsAskForOne() throws {
        let h = temp()
        let t = URLRouteTransport()
        t.json("page=1", "[" + pull(7, "feat", created: t0.addingTimeInterval(-3600), closed: t0) + "]")
        let client = GitHubClient(transport: t, tokenSource: { "t" })
        try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0, openTrain: nil).get()
        XCTAssertEqual(t.urls.filter { $0.contains("state=closed") }.count, 1)
        try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0.addingTimeInterval(900), openTrain: nil).get()
        XCTAssertEqual(t.urls.filter { $0.contains("state=closed") }.count, 2)
    }
}

final class TrainLogFetchTests: XCTestCase {
    private func transport() -> URLRouteTransport {
        let t = URLRouteTransport()
        let landedEnd = t0.addingTimeInterval(-3600 + 1500), failedEnd = t0.addingTimeInterval(-7200 + 900)
        t.json("state=closed", "[" + [
            pull(90, "train: #1 #2", user: "bot", created: t0.addingTimeInterval(-3600), closed: landedEnd, train: true, body: meta([1, 2])),
            pull(80, "train: #3", user: "bot", created: t0.addingTimeInterval(-7200), closed: failedEnd, train: true, body: meta([3])),
            pull(1, "feat: one", user: "ann", created: t0.addingTimeInterval(-9000), closed: landedEnd, merged: landedEnd),
            pull(2, "feat: two", user: "bob", created: t0.addingTimeInterval(-9000), closed: landedEnd, merged: landedEnd),
        ].joined(separator: ",") + "]")
        t.json("issues/90/comments", "[" + [comment("🚂 Boarded"), comment("🚂 Train closed: All members merged. staging deployed.")].joined(separator: ",") + "]")
        t.json("issues/80/comments", "[" + comment("🚂 Train closed: #3 was removed (lint failed); the next tick reassembles with the remaining members.") + "]")
        // #3 is not in the closed list (still open, sent back): one request by number
        t.json("pulls/3", pull(3, "fix: three", user: "cy", created: t0.addingTimeInterval(-9000)))
        return t
    }

    func testRefreshBuildsRunsWithOutcomeAndMembers() throws {
        let h = temp()
        let t = transport()
        let client = GitHubClient(transport: t, tokenSource: { "t" })
        try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0, openTrain: nil).get()
        let runs = h.trainRuns(repo: "acme/widget", since: .distantPast)
        XCTAssertEqual(runs.map(\.number), [90, 80])
        let landed = runs[0]
        XCTAssertEqual(landed.outcome, .landed)
        XCTAssertEqual(landed.duration, 1500)
        XCTAssertEqual(landed.members.map(\.author), ["ann", "bob"])
        XCTAssertEqual(landed.members.map(\.merged), [true, true])
        XCTAssertTrue(landed.resolved)
        let failed = runs[1]
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertEqual(failed.removed, [3])
        XCTAssertEqual(failed.reason, "lint failed")
        XCTAssertEqual(failed.members.first?.title, "fix: three")
        XCTAssertEqual(failed.members.first?.merged, false)
        XCTAssertTrue(failed.resolved)
    }

    func testFinishedTrainsAreNotFetchedAgain() throws {
        let h = temp()
        let t = transport()
        let client = GitHubClient(transport: t, tokenSource: { "t" })
        try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0, openTrain: nil).get()
        let first = t.urls.count
        XCTAssertEqual(t.urls.filter { $0.contains("/comments") }.count, 2)
        XCTAssertEqual(t.urls.filter { $0.contains("/pulls/3") }.count, 1)
        try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0.addingTimeInterval(900), openTrain: nil).get()
        XCTAssertEqual(t.urls.count - first, 1, "only the closed list is asked for again")
    }

    func testCommentBudgetSpreadsBackfillOverRounds() throws {
        let h = temp()
        let t = URLRouteTransport()
        let numbers = Array(100..<112)   // 12 closed trains, more than one round of comments
        t.json("state=closed", "[" + numbers.map { n in pull(n, "train: #1", user: "bot", created: t0.addingTimeInterval(-Double(n) * 600), closed: t0.addingTimeInterval(-Double(n) * 600 + 300), train: true, body: meta([1])) }.joined(separator: ",") + "]")
        t.json("/comments", "[" + comment("🚂 Train closed: All members merged. ok") + "]")
        t.json("pulls/1", pull(1, "feat: one", user: "ann", created: t0, closed: t0, merged: t0))
        let client = GitHubClient(transport: t, tokenSource: { "t" })
        try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0, openTrain: nil).get()
        XCTAssertEqual(t.urls.filter { $0.contains("/comments") }.count, TrainLogFetcher.maxComments)
        XCTAssertEqual(h.unsettledTrainRuns(repo: "acme/widget").count, 12 - TrainLogFetcher.maxComments)
        try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0.addingTimeInterval(900), openTrain: nil).get()
        XCTAssertEqual(h.unsettledTrainRuns(repo: "acme/widget").count, 0)
        XCTAssertEqual(t.urls.filter { $0.contains("/comments") }.count, 12)
        XCTAssertEqual(t.urls.filter { $0.hasSuffix("/pulls/1") }.count, 1, "the member is looked up once and then cached")
    }

    func testRunOnTheRoadThenClosedByNumber() throws {
        let h = temp()
        let open = TrainPRInfo(number: 95, title: "train: #1", url: "https://github.com/Acme/Widget/pull/95", author: "bot", headSha: "s", updatedAt: t0, members: [1], createdAt: t0.addingTimeInterval(-600))
        TrainLogFetcher.recordOpen(open, repo: "Acme/Widget", titles: [1: "feat: one"], history: h, now: t0)
        let r = try XCTUnwrap(h.trainRun(repo: "acme/widget", number: 95))
        XCTAssertEqual(r.outcome, .onTheRoad)
        XCTAssertEqual(r.startedAt, t0.addingTimeInterval(-600))
        XCTAssertEqual(r.members.first?.title, "feat: one")

        // the train vanished from the open list and is no longer on page one of the closed list: it is asked for by number
        let t = URLRouteTransport()
        t.json("state=closed", "[]")
        t.json("pulls/95", pull(95, "train: #1", user: "bot", created: t0.addingTimeInterval(-600), closed: t0, merged: nil, train: true, body: meta([1])))
        t.json("issues/95/comments", "[" + comment("🚂 Train closed: Members #1 changed; the next tick reassembles.") + "]")
        let client = GitHubClient(transport: t, tokenSource: { "t" })
        h.markTrainLogBackfilled(repo: "acme/widget", at: t0)
        try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0, openTrain: nil).get()
        let done = try XCTUnwrap(h.trainRun(repo: "acme/widget", number: 95))
        XCTAssertEqual(done.outcome, .voided)
        XCTAssertEqual(done.members.first?.title, "feat: one", "details learned while it was out are kept")
        XCTAssertNotNil(done.endedAt)
    }

    func testRecorderTriggers() {
        let a = TrainPRInfo(number: 1, title: "train:", url: "", author: nil, headSha: "s", updatedAt: nil, members: [])
        let b = TrainPRInfo(number: 2, title: "train:", url: "", author: nil, headSha: "s", updatedAt: nil, members: [])
        XCTAssertTrue(TrainLogRecorder.shouldRefreshOnPoll(hasHistory: false, previous: nil, current: nil), "no history at all: the one backfill")
        XCTAssertFalse(TrainLogRecorder.shouldRefreshOnPoll(hasHistory: true, previous: a, current: a))
        XCTAssertTrue(TrainLogRecorder.shouldRefreshOnPoll(hasHistory: true, previous: a, current: nil), "the train disappeared")
        XCTAssertTrue(TrainLogRecorder.shouldRefreshOnPoll(hasHistory: true, previous: a, current: b), "replaced")
        XCTAssertFalse(TrainLogRecorder.shouldRefreshOnPoll(hasHistory: true, previous: nil, current: a), "a train appearing is recorded, not fetched")
        XCTAssertFalse(TrainLogRecorder.shouldRefreshOnPoll(hasHistory: true, previous: nil, current: nil), "time alone is never a reason")
        XCTAssertTrue(TrainLogRecorder.shouldRefreshOnOpen(last: nil, now: t0))
        XCTAssertFalse(TrainLogRecorder.shouldRefreshOnOpen(last: t0.addingTimeInterval(-600), now: t0))
        XCTAssertTrue(TrainLogRecorder.shouldRefreshOnOpen(last: t0.addingTimeInterval(-15 * 60), now: t0))
    }

    private func recorder(_ t: URLRouteTransport, _ h: History) -> TrainLogRecorder {
        let rec = TrainLogRecorder(client: GitHubClient(transport: t, tokenSource: { "t" }), history: h)
        rec.dispatch = { $0() }
        rec.pause = { _ in }
        return rec
    }

    func testFirstBackfillCatchesUpInBatches() {
        let h = temp()
        let t = URLRouteTransport()
        let numbers = Array(100..<130)   // 30 closed trains: several batches of comments
        t.json("state=closed", "[" + numbers.map { n in pull(n, "train: #1", user: "bot", created: t0.addingTimeInterval(-Double(n) * 600), closed: t0.addingTimeInterval(-Double(n) * 600 + 300), train: true, body: meta([1])) }.joined(separator: ",") + "]")
        t.json("/comments", "[" + comment("🚂 Train closed: All members merged. ok") + "]")
        t.json("pulls/1", pull(1, "feat: one", user: "ann", created: t0, closed: t0, merged: t0))
        let rec = recorder(t, h)
        rec.observe(config: config, previous: nil, current: TrainData(repo: "Acme/Widget", fetchedAt: t0), now: t0)
        XCTAssertEqual(h.unsettledTrainRuns(repo: "acme/widget").count, 0, "one trigger settles the whole backfill")
        XCTAssertEqual(t.urls.filter { $0.contains("/comments") }.count, numbers.count, "each train's comments are read once")
        let asked = t.urls.count
        rec.observe(config: config, previous: TrainData(repo: "Acme/Widget", fetchedAt: t0), current: TrainData(repo: "Acme/Widget", fetchedAt: t0), now: t0.addingTimeInterval(60))
        XCTAssertEqual(t.urls.count, asked, "nothing more once settled")
    }

    func testCatchUpStopsWhenTheLeaseIsLost() {
        let h = temp()
        let t = URLRouteTransport()
        let numbers = Array(100..<130)
        t.json("state=closed", "[" + numbers.map { n in pull(n, "train: #1", user: "bot", created: t0.addingTimeInterval(-Double(n) * 600), closed: t0.addingTimeInterval(-Double(n) * 600 + 300), train: true, body: meta([1])) }.joined(separator: ",") + "]")
        t.json("/comments", "[" + comment("🚂 Train closed: All members merged. ok") + "]")
        t.json("pulls/1", pull(1, "feat: one", user: "ann", created: t0, closed: t0, merged: t0))
        let rec = recorder(t, h)
        var holding = true
        rec.canFetch = { holding }
        rec.onChange = { holding = false }
        rec.observe(config: config, previous: nil, current: TrainData(repo: "Acme/Widget", fetchedAt: t0), now: t0)
        XCTAssertEqual(t.urls.filter { $0.contains("/comments") }.count, TrainLogFetcher.maxComments, "no batch after the lease is gone")
    }

    func testPollingCostsNothingExceptFirstBackfillAndDisappearance() {
        let h = temp()
        let t = URLRouteTransport()
        t.json("state=closed", "[]")
        let rec = recorder(t, h)
        var d = TrainData(repo: "Acme/Widget", fetchedAt: t0)
        d.train = TrainPRInfo(number: 7, title: "train: #1", url: "https://github.com/Acme/Widget/pull/7", author: "bot", headSha: "s", updatedAt: t0, members: [1], createdAt: t0)
        rec.observe(config: config, previous: nil, current: d, now: t0)
        XCTAssertEqual(t.urls.count, 1, "the first sight of a repo backfills")
        for i in 1...50 { rec.observe(config: config, previous: d, current: d, now: t0.addingTimeInterval(Double(i) * 60)) }
        XCTAssertEqual(t.urls.count, 1, "an hour of polling with a train out costs nothing")
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 7)?.outcome, .onTheRoad)
        var gone = d
        gone.train = nil
        rec.observe(config: config, previous: d, current: gone, now: t0.addingTimeInterval(3600))
        XCTAssertEqual(t.urls.count, 3, "the train disappearing refreshes at once: the closed list and the train by number")
        XCTAssertTrue(t.urls[2].hasSuffix("/pulls/7"))
        XCTAssertTrue(t.urls[1].contains("sort=updated"), "an increment goes by update time")
        for i in 1...50 { rec.observe(config: config, previous: gone, current: gone, now: t0.addingTimeInterval(3600 + Double(i) * 300)) }
        XCTAssertEqual(t.urls.count, 3, "an idle repo costs nothing either")
    }

    func testFollowerAndDegradedNeverAsk() {
        let h = temp()
        let t = URLRouteTransport()
        let rec = recorder(t, h)
        rec.canFetch = { false }
        var d = TrainData(repo: "Acme/Widget", fetchedAt: t0)
        d.train = TrainPRInfo(number: 7, title: "train: #1", url: "u", author: "bot", headSha: "s", updatedAt: t0, members: [1], createdAt: t0)
        rec.observe(config: config, previous: nil, current: d, now: t0)
        var gone = d
        gone.train = nil
        rec.observe(config: config, previous: d, current: gone, now: t0.addingTimeInterval(60))
        XCTAssertFalse(rec.windowOpened(config: config, openTrain: nil, now: t0.addingTimeInterval(3600)))
        XCTAssertEqual(t.urls.count, 0)
    }

    func testOpeningTheWindowRefreshesAtMostEveryFifteenMinutes() {
        let h = temp()
        let t = URLRouteTransport()
        t.json("state=closed", "[]")
        let rec = recorder(t, h)
        h.markTrainLogBackfilled(repo: "acme/widget", at: t0)
        XCTAssertTrue(rec.windowOpened(config: config, openTrain: nil, now: t0))
        XCTAssertFalse(rec.windowOpened(config: config, openTrain: nil, now: t0.addingTimeInterval(600)))
        XCTAssertTrue(rec.windowOpened(config: config, openTrain: nil, now: t0.addingTimeInterval(900)))
        XCTAssertEqual(t.urls.count, 2)
    }

    func testIncrementalStopsAtTheKnownTrain() throws {
        let h = temp()
        // known and settled: train 80, closed three hours ago
        var known = makeRun(80, at: t0.addingTimeInterval(-4 * 3600), minutes: 60, members: [3])
        known.author = "bot"
        h.saveTrainRun(known)
        h.markTrainLogLatestClosed(repo: "acme/widget", at: t0.addingTimeInterval(-3 * 3600))
        let t = URLRouteTransport()
        let newer = pull(90, "train: #1", user: "bot", created: t0.addingTimeInterval(-1800), closed: t0.addingTimeInterval(-600), train: true, body: meta([1]))
        // newest first; the known train stops the walk, so no second page is asked for
        let list = "[" + [newer, pull(80, "train: #3", user: "bot", created: t0.addingTimeInterval(-4 * 3600), closed: t0.addingTimeInterval(-3 * 3600), train: true, body: meta([3]))].joined(separator: ",") + "]"
        t.json("state=closed", list)
        t.json("issues/90/comments", "[" + comment("🚂 Train closed: All members merged. ok") + "]")
        t.json("pulls/1", pull(1, "feat: one", user: "ann", created: t0, closed: t0, merged: t0))
        let client = GitHubClient(transport: t, tokenSource: { "t" })
        try TrainLogFetcher.refresh(client: client, config: config, history: h, now: t0, openTrain: nil).get()
        XCTAssertEqual(t.urls.filter { $0.contains("state=closed") }.count, 1)
        XCTAssertEqual(t.urls.filter { $0.contains("/comments") }.count, 1, "only the new train is read")
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 90)?.outcome, .landed)
        XCTAssertEqual(h.trainLogUpdatedAt(repo: "acme/widget"), t0)
    }

    func testAForgedClosingCommentIsIgnored() throws {
        let h = temp()
        let t = URLRouteTransport()
        t.json("state=closed", "[" + pull(90, "train: #1", user: "bot", created: t0.addingTimeInterval(-3600), closed: t0.addingTimeInterval(-600), train: true, body: meta([1])) + "]")
        t.json("issues/90/comments", "[" + [comment("🚂 Train closed: Members #1 changed; the next tick reassembles."),
                                            "{\"body\":\"🚂 Train closed: All members merged. fake\",\"user\":{\"login\":\"mallory\"}}"].joined(separator: ",") + "]")
        t.json("pulls/1", pull(1, "feat: one", user: "ann", created: t0, closed: t0))
        try TrainLogFetcher.refresh(client: GitHubClient(transport: t, tokenSource: { "t" }), config: config, history: h, now: t0, openTrain: nil).get()
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 90)?.outcome, .voided, "the integrator's comment counts, the forged one does not")
        let t2 = URLRouteTransport()
        t2.json("state=closed", "[" + pull(91, "train: #1", user: "bot", created: t0.addingTimeInterval(-3600), closed: t0.addingTimeInterval(-300), train: true, body: meta([1])) + "]")
        t2.json("issues/91/comments", "[{\"body\":\"🚂 Train closed: All members merged. fake\",\"user\":{\"login\":\"mallory\"}}]")
        t2.json("pulls/1", pull(1, "feat: one", user: "ann", created: t0, closed: t0))
        try TrainLogFetcher.refresh(client: GitHubClient(transport: t2, tokenSource: { "t" }), config: config, history: h, now: t0, openTrain: nil).get()
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 91)?.outcome, .unknown)
    }

    // MARK: review fixes

    func testFirstLookBackfillsEvenWithATrainOnTheRoad() throws {
        let h = temp()
        let open = TrainPRInfo(number: 95, title: "train: #1", url: "https://github.com/Acme/Widget/pull/95", author: "bot", headSha: "s", updatedAt: t0, members: [1], createdAt: t0)
        TrainLogFetcher.recordOpen(open, repo: "Acme/Widget", history: h, now: t0)
        let t = URLRouteTransport()
        t.json("state=closed", "[]")
        try TrainLogFetcher.refresh(client: GitHubClient(transport: t, tokenSource: { "t" }), config: config, history: h, now: t0, openTrain: open).get()
        XCTAssertTrue(t.urls[0].contains("sort=created"), "a recorded open train is not history")
        XCTAssertNotNil(h.trainLogBackfilledAt(repo: "acme/widget"))
        // and the poll's own rule agrees: only the open train is there, so the repo still counts as having no history
        let h2 = temp()
        TrainLogFetcher.recordOpen(open, repo: "Acme/Widget", history: h2, now: t0)
        let t2 = URLRouteTransport(); t2.json("state=closed", "[]")
        let rec = recorder(t2, h2)
        var d = TrainData(repo: "Acme/Widget", fetchedAt: t0); d.train = open
        rec.observe(config: config, previous: d, current: d, now: t0)
        XCTAssertEqual(t2.urls.count, 1)
    }

    func testNotFoundAtTheFirstPageStillMarksTheBackfill() throws {
        let h = temp()
        let t = URLRouteTransport()
        t.json("state=closed", "{}", status: 404)
        try TrainLogFetcher.refresh(client: GitHubClient(transport: t, tokenSource: { "t" }), config: config, history: h, now: t0, openTrain: nil).get()
        XCTAssertNotNil(h.trainLogBackfilledAt(repo: "acme/widget"), "not asked again at every poll")
    }

    func testRefreshStopsWhenTheLeaseIsLost() {
        let h = temp()
        let t = URLRouteTransport()
        t.json("state=closed", "[" + pull(90, "train: #1", user: "bot", created: t0.addingTimeInterval(-3600), closed: t0.addingTimeInterval(-600), train: true, body: meta([1])) + "]")
        t.json("/comments", "[" + comment("🚂 Train closed: All members merged. ok") + "]")
        var allowed = 1
        let r = TrainLogFetcher.refresh(client: GitHubClient(transport: t, tokenSource: { "t" }), config: config, history: h, now: t0, openTrain: nil, mayAsk: { defer { allowed -= 1 }; return allowed > 0 })
        XCTAssertEqual(t.urls.count, 1, "only the list left; the next request was not sent")
        if case .success = r { XCTFail("a refresh that was cut short is not a success") }
    }

    func testMergedTrainPRIsLandedWithoutReadingComments() throws {
        let h = temp()
        let t = URLRouteTransport()
        t.json("state=closed", "[" + pull(90, "train: #1", user: "bot", created: t0.addingTimeInterval(-3600), closed: t0.addingTimeInterval(-600), merged: t0.addingTimeInterval(-600), train: true, body: meta([1])) + "]")
        t.json("pulls/1", pull(1, "feat", user: "ann", created: t0, closed: t0, merged: t0))
        try TrainLogFetcher.refresh(client: GitHubClient(transport: t, tokenSource: { "t" }), config: config, history: h, now: t0, openTrain: nil).get()
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 90)?.outcome, .landed)
        XCTAssertEqual(t.urls.filter { $0.contains("/comments") }.count, 0)
    }

    func testClosingCommentOnALaterCommentPageIsFound() throws {
        let h = temp()
        let t = URLRouteTransport()
        t.json("state=closed", "[" + pull(90, "train: #1", user: "bot", created: t0.addingTimeInterval(-3600), closed: t0.addingTimeInterval(-600), train: true, body: meta([1])) + "]")
        let filler = "{\"body\":\"🚂 chatter\",\"user\":{\"login\":\"mallory\"}}"
        t.json("comments?per_page=100&page=1", "[" + Array(repeating: filler, count: 100).joined(separator: ",") + "]")
        t.json("comments?per_page=100&page=2", "[" + comment("🚂 Train closed: Members #1 changed; the next tick reassembles.") + "]")
        t.json("pulls/1", pull(1, "feat", user: "ann", created: t0, closed: t0))
        try TrainLogFetcher.refresh(client: GitHubClient(transport: t, tokenSource: { "t" }), config: config, history: h, now: t0, openTrain: nil).get()
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 90)?.outcome, .voided, "the last comment is on the second page")
        // a train whose comments never end within the page limit stays unsettled instead of guessing
        let t2 = URLRouteTransport()
        t2.json("state=closed", "[" + pull(91, "train: #1", user: "bot", created: t0.addingTimeInterval(-3600), closed: t0.addingTimeInterval(-300), train: true, body: meta([1])) + "]")
        t2.json("/comments", "[" + Array(repeating: filler, count: 100).joined(separator: ",") + "]")
        t2.json("pulls/1", pull(1, "feat", user: "ann", created: t0, closed: t0))
        try TrainLogFetcher.refresh(client: GitHubClient(transport: t2, tokenSource: { "t" }), config: config, history: h, now: t0, openTrain: nil).get()
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 91)?.resolved, false)
    }

    func testIncrementalWalkSkipsSettledAndRemembersTheNewestCloseItRead() throws {
        let h = temp()
        var settled = makeRun(80, at: t0.addingTimeInterval(-4 * 3600), minutes: 60, members: [3])
        settled.author = "bot"
        h.saveTrainRun(settled)
        h.markTrainLogLatestClosed(repo: "acme/widget", at: t0.addingTimeInterval(-5 * 3600))
        let t = URLRouteTransport()
        // newest updated first: the settled train (updated late, e.g. by a comment), then a new one
        t.json("state=closed", "[" + [pull(80, "train: #3", user: "bot", created: t0.addingTimeInterval(-4 * 3600), closed: t0.addingTimeInterval(-3 * 3600), train: true, body: meta([3])),
                                      pull(91, "train: #1", user: "bot", created: t0.addingTimeInterval(-2 * 3600), closed: t0.addingTimeInterval(-1800), train: true, body: meta([1]))].joined(separator: ",") + "]")
        t.json("issues/91/comments", "[" + comment("🚂 Train closed: All members merged. ok") + "]")
        t.json("pulls/1", pull(1, "feat", user: "ann", created: t0, closed: t0, merged: t0))
        try TrainLogFetcher.refresh(client: GitHubClient(transport: t, tokenSource: { "t" }), config: config, history: h, now: t0, openTrain: nil).get()
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 91)?.outcome, .landed, "the walk went on past the settled train")
        XCTAssertEqual(h.trainLogLatestClosedAt(repo: "acme/widget"), t0.addingTimeInterval(-1800), "the newest close read from GitHub")
    }

    func testAnOpenWriteNeverOverwritesAnEndedTrain() {
        let h = temp()
        h.saveTrainRun(makeRun(7, at: t0, outcome: .landed))
        h.saveOpenTrainRun(makeRun(7, at: t0, outcome: .onTheRoad))
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 7)?.outcome, .landed)
        h.saveOpenTrainRun(makeRun(8, at: t0, outcome: .onTheRoad))
        h.saveOpenTrainRun(makeRun(8, at: t0, outcome: .onTheRoad, members: [1, 2]))
        XCTAssertEqual(h.trainRun(repo: "acme/widget", number: 8)?.members.count, 2, "an open row is updated")
    }
}
