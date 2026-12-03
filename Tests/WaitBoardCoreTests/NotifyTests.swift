import XCTest
@testable import WaitBoardCore

final class NotifyTests: LocalizedTestCase {
    var store = MemoryNotifiedStore()
    lazy var engine = NotifyEngine(store: store)
    var prefs = Prefs()

    func result(_ o: CIResult.Outcome, key: String = "Acme/Widget#1", sha: String = "s1", session: String = "Widget work", failed: [String] = [],
                finished: Date? = nil, label: String? = nil) -> CIResult {
        CIResult(key: key, sha: sha, outcome: o, failedNames: failed, checkCount: 5, finishedAt: finished, startedAt: finished.map { $0.addingTimeInterval(-700) },
                 sessionKey: session, sessionNames: [session], label: label ?? "Widget #\(key.split(separator: "#").last ?? "1")",
                 prURL: "https://github.com/pr", runURL: "https://github.com/run")
    }
    func board(_ rs: [CIResult] = [], runners: [RunnerGroupRow] = []) -> BoardState {
        var b = BoardState(updatedAt: t0); b.results = rs; b.runners = runners; return b
    }

    func testPassNotifiesOnlyAfterObservingPending() {
        XCTAssertTrue(engine.evaluate(board: board([result(.passed, finished: t0.addingTimeInterval(-3600))]), now: t0, prefs: prefs).isEmpty,
                      "already finished before we looked: stay quiet")
        let e2 = NotifyEngine(store: MemoryNotifiedStore())
        _ = e2.evaluate(board: board([result(.pending)]), now: t0, prefs: prefs)
        let n = e2.evaluate(board: board([result(.passed, finished: t0)]), now: t0.addingTimeInterval(20), prefs: prefs)
        XCTAssertEqual(n.count, 1)
        XCTAssertEqual(n[0].kind, .ciPassed)
        XCTAssertEqual(n[0].actionTitle, "開啟 PR")
        XCTAssertTrue(n[0].body.contains("5 項檢查全數通過"))
        XCTAssertTrue(e2.evaluate(board: board([result(.passed, finished: t0)]), now: t0.addingTimeInterval(40), prefs: prefs).isEmpty, "same commit, same result: once")
    }

    func testFailureFiresOnceEvenWhileOthersRun() {
        _ = engine.evaluate(board: board([result(.pending)]), now: t0, prefs: prefs)
        let f = result(.failed, failed: ["Isolation"], finished: t0)
        let n = engine.evaluate(board: board([f]), now: t0.addingTimeInterval(10), prefs: prefs)
        XCTAssertEqual(n.map(\.kind), [.ciFailed])
        XCTAssertTrue(n[0].body.contains("Isolation 失敗"))
        XCTAssertTrue(engine.evaluate(board: board([f]), now: t0.addingTimeInterval(30), prefs: prefs).isEmpty)
    }

    func testRerunThatPassesNotifiesAgain() {
        _ = engine.evaluate(board: board([result(.pending)]), now: t0, prefs: prefs)
        _ = engine.evaluate(board: board([result(.failed, failed: ["t"], finished: t0)]), now: t0.addingTimeInterval(5), prefs: prefs)
        _ = engine.evaluate(board: board([result(.pending)]), now: t0.addingTimeInterval(100), prefs: prefs)
        let n = engine.evaluate(board: board([result(.passed, finished: t0.addingTimeInterval(200))]), now: t0.addingTimeInterval(205), prefs: prefs)
        XCTAssertEqual(n.map(\.kind), [.ciPassed], "the result changed after a re-run")
    }

    func testStaleFailureAtStartupIsSilent() {
        let n = engine.evaluate(board: board([result(.failed, failed: ["t"], finished: t0.addingTimeInterval(-7200))]), now: t0, prefs: prefs)
        XCTAssertTrue(n.isEmpty)
        XCTAssertTrue(store.wasNotified("Acme/Widget#1:s1:fail"))
    }

    func testMergesSameSessionWithinTwoMinutesAndKeepsFailures() {
        let pend = (1...3).map { result(.pending, key: "Acme/Widget#\($0)", sha: "s\($0)", session: "Widget") }
        _ = engine.evaluate(board: board(pend), now: t0, prefs: prefs)
        let first = engine.evaluate(board: board([
            result(.passed, key: "Acme/Widget#1", sha: "s1", session: "Widget", finished: t0),
            result(.pending, key: "Acme/Widget#2", sha: "s2", session: "Widget"), result(.pending, key: "Acme/Widget#3", sha: "s3", session: "Widget")]),
            now: t0.addingTimeInterval(5), prefs: prefs)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].kind, .ciPassed)
        let second = engine.evaluate(board: board([
            result(.passed, key: "Acme/Widget#1", sha: "s1", session: "Widget", finished: t0),
            result(.failed, key: "Acme/Widget#2", sha: "s2", session: "Widget", failed: ["gate/test"], finished: t0.addingTimeInterval(50)),
            result(.pending, key: "Acme/Widget#3", sha: "s3", session: "Widget")]),
            now: t0.addingTimeInterval(60), prefs: prefs)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second[0].id, first[0].id, "same identifier replaces the earlier banner")
        XCTAssertEqual(second[0].kind, .ciMixed)
        XCTAssertTrue(second[0].body.contains("1 個通過（#1）"), second[0].body)
        XCTAssertTrue(second[0].body.contains("1 個失敗（#2 gate/test）"), second[0].body)
        // after the window a new result is a separate notice
        let third = engine.evaluate(board: board([
            result(.passed, key: "Acme/Widget#3", sha: "s3", session: "Widget", finished: t0.addingTimeInterval(400))]),
            now: t0.addingTimeInterval(401), prefs: prefs)
        XCTAssertNotEqual(third.first?.id, first[0].id)
    }

    func testScopeMarkedOnly() {
        prefs.ciScope = .marked
        _ = engine.evaluate(board: board([result(.pending)]), now: t0, prefs: prefs)
        XCTAssertTrue(engine.evaluate(board: board([result(.passed, finished: t0)]), now: t0.addingTimeInterval(5), prefs: prefs).isEmpty)
        let e = NotifyEngine(store: MemoryNotifiedStore())
        prefs.markedTargets = ["Acme/Widget#1"]
        _ = e.evaluate(board: board([result(.pending)]), now: t0, prefs: prefs)
        XCTAssertEqual(e.evaluate(board: board([result(.passed, finished: t0)]), now: t0.addingTimeInterval(5), prefs: prefs).count, 1)
    }

    func testRunnerQueueAlertOncePerEpisode() {
        func g(_ q: Int, _ w: TimeInterval) -> RunnerGroupRow {
            RunnerGroupRow(id: "k", name: "Acme · x64", busy: 2, total: 2, queued: q, oldestWait: w, text: "", tone: .warn, running: [], queue: [], queueMore: 0, others: [], inferred: true)
        }
        XCTAssertTrue(engine.evaluate(board: board(runners: [g(3, 600)]), now: t0, prefs: prefs).isEmpty, "below the 30 minute threshold")
        XCTAssertEqual(engine.evaluate(board: board(runners: [g(7, 7440)]), now: t0.addingTimeInterval(1), prefs: prefs).count, 1)
        XCTAssertTrue(engine.evaluate(board: board(runners: [g(7, 7500)]), now: t0.addingTimeInterval(2), prefs: prefs).isEmpty)
        _ = engine.evaluate(board: board(runners: [g(0, 0)]), now: t0.addingTimeInterval(3), prefs: prefs)
        XCTAssertEqual(engine.evaluate(board: board(runners: [g(2, 4000)]), now: t0.addingTimeInterval(4), prefs: prefs).count, 1, "new episode alerts again")
        prefs.runnerQueueMinutes = 180
        let e = NotifyEngine(store: MemoryNotifiedStore())
        XCTAssertTrue(e.evaluate(board: board(runners: [g(7, 7440)]), now: t0, prefs: prefs).isEmpty, "threshold is adjustable")
    }

    func testMuteSuppressesThenSummarises() {
        _ = engine.evaluate(board: board([result(.pending, key: "Acme/Widget#1"), result(.pending, key: "Acme/Widget#2", sha: "s2")]), now: t0, prefs: prefs)
        prefs.mutedUntil = t0.addingTimeInterval(3600)
        let muted = engine.evaluate(board: board([result(.passed, key: "Acme/Widget#1", finished: t0),
                                                  result(.failed, key: "Acme/Widget#2", sha: "s2", failed: ["x"], finished: t0)]),
                                    now: t0.addingTimeInterval(5), prefs: prefs)
        XCTAssertTrue(muted.isEmpty)
        prefs.mutedUntil = nil
        let after = engine.evaluate(board: board(), now: t0.addingTimeInterval(4000), prefs: prefs)
        XCTAssertEqual(after.map(\.kind), [.summary])
        XCTAssertEqual(after[0].body, "暫停期間：1 個通過、1 個失敗")
        XCTAssertTrue(engine.evaluate(board: board(), now: t0.addingTimeInterval(4100), prefs: prefs).isEmpty, "summary only once")
    }

    func testQuietHoursKeepOnlyFailures() {
        var cal = Calendar.current; cal.timeZone = .current
        let c = cal.dateComponents([.hour, .minute], from: t0)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        prefs.quietStartMinute = (m + 1440 - 30) % 1440
        prefs.quietEndMinute = (m + 30) % 1440
        XCTAssertTrue(prefs.inQuietHours(t0))
        _ = engine.evaluate(board: board([result(.pending, key: "Acme/Widget#1"), result(.pending, key: "Acme/Widget#2", sha: "s2")]), now: t0, prefs: prefs)
        let n = engine.evaluate(board: board([result(.passed, key: "Acme/Widget#1", finished: t0), result(.failed, key: "Acme/Widget#2", sha: "s2", failed: ["x"], finished: t0)]), now: t0.addingTimeInterval(3), prefs: prefs)
        XCTAssertEqual(n.map(\.kind), [.ciFailed], "quiet hours keep only CI failures")
    }
}

final class NotifySwitchTests: LocalizedTestCase {
    func result(_ o: CIResult.Outcome, key: String = "Acme/Widget#1", sha: String = "s1", finished: Date? = nil) -> CIResult {
        CIResult(key: key, sha: sha, outcome: o, failedNames: ["t"], checkCount: 5, finishedAt: finished, startedAt: finished.map { $0.addingTimeInterval(-700) },
                 sessionKey: "S", sessionNames: ["S"], label: "Widget #1", prURL: "u", runURL: "r")
    }
    func board(_ rs: [CIResult] = [], runners: [RunnerGroupRow] = []) -> BoardState {
        var b = BoardState(updatedAt: t0); b.results = rs; b.runners = runners; return b
    }

    func testDefaultsAreAllOn() {
        let p = Prefs()
        XCTAssertTrue(p.notifyCIFailed && p.notifyCIDone && p.notifyRunnerQueue)
    }

    func testFailureSwitchOffSilencesFailuresOnly() {
        var p = Prefs(); p.notifyCIFailed = false
        let e = NotifyEngine(store: MemoryNotifiedStore())
        _ = e.evaluate(board: board([result(.pending), result(.pending, key: "Acme/Widget#2", sha: "x")]), now: t0, prefs: p)
        let n = e.evaluate(board: board([result(.failed, finished: t0), result(.passed, key: "Acme/Widget#2", sha: "x", finished: t0)]),
                           now: t0.addingTimeInterval(5), prefs: p)
        XCTAssertEqual(n.map(\.kind), [.ciPassed])
    }

    func testDoneSwitchOffSilencesPassesOnly() {
        var p = Prefs(); p.notifyCIDone = false
        let e = NotifyEngine(store: MemoryNotifiedStore())
        _ = e.evaluate(board: board([result(.pending)]), now: t0, prefs: p)
        XCTAssertTrue(e.evaluate(board: board([result(.passed, finished: t0)]), now: t0.addingTimeInterval(5), prefs: p).isEmpty)
        _ = e.evaluate(board: board([result(.pending, sha: "s2")]), now: t0.addingTimeInterval(10), prefs: p)
        XCTAssertEqual(e.evaluate(board: board([result(.failed, sha: "s2", finished: t0.addingTimeInterval(12))]), now: t0.addingTimeInterval(15), prefs: p).map(\.kind), [.ciFailed])
    }

    func testRunnerSwitch() {
        var p = Prefs(); p.notifyRunnerQueue = false
        let e = NotifyEngine(store: MemoryNotifiedStore())
        _ = e.evaluate(board: board(), now: t0, prefs: p)
        let g = RunnerGroupRow(id: "g", name: "Linux", busy: 1, total: 1, queued: 3, oldestWait: 7200, text: "", tone: .warn, running: [], queue: [], queueMore: 0, others: [], inferred: true)
        XCTAssertTrue(e.evaluate(board: board(runners: [g]), now: t0.addingTimeInterval(5), prefs: p).isEmpty)
        // turning them back on does not replay what was already seen while off
        XCTAssertTrue(e.evaluate(board: board(runners: [g]), now: t0.addingTimeInterval(10), prefs: Prefs()).isEmpty)
    }

}
