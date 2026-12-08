import XCTest
@testable import WaitBoardCore

final class NoticeEventTests: LocalizedTestCase {
    private func result(_ o: CIResult.Outcome, key: String = "Acme/Widget#1", sha: String = "s1", failed: [String] = [], finished: Date? = nil) -> CIResult {
        CIResult(key: key, sha: sha, outcome: o, failedNames: failed, checkCount: 5, finishedAt: finished, startedAt: finished.map { $0.addingTimeInterval(-700) },
                 sessionKey: "Widget", sessionNames: ["Widget"], label: "Widget #1", prURL: "https://github.com/pr", runURL: "https://github.com/run")
    }
    private func board(_ rs: [CIResult]) -> BoardState { var b = BoardState(updatedAt: t0); b.results = rs; return b }

    /// The holder's candidates, rendered on a device, are exactly the notices the standalone path produces.
    func testRenderedEventsEqualTheStandaloneNotices() throws {
        let a = NotifyEngine(store: MemoryNotifiedStore()), b = NotifyEngine(store: MemoryNotifiedStore())
        let prefs = Prefs()
        for bd in [board([result(.pending)]), board([result(.failed, failed: ["Isolation"], finished: t0)]),
                   board([result(.pending, key: "Acme/Widget#2", sha: "s2"), result(.passed, key: "Acme/Widget#3", sha: "s3", finished: t0)])] {
            let events = b.events(board: bd, now: t0.addingTimeInterval(10), prefs: prefs)
            let viaWire = try JSONDecoder().decode([NoticeEvent].self, from: JSONEncoder().encode(events)).map(NoticeRenderer.render)
            XCTAssertEqual(viaWire, a.evaluate(board: bd, now: t0.addingTimeInterval(10), prefs: prefs))
        }
    }

    func testEventsCarryTheDedupeKeysForTheEventId() {
        let e = NotifyEngine(store: MemoryNotifiedStore())
        _ = e.events(board: board([result(.pending)]), now: t0, prefs: Prefs())
        let ev = e.events(board: board([result(.failed, failed: ["t"], finished: t0)]), now: t0.addingTimeInterval(5), prefs: Prefs())
        XCTAssertEqual(ev.first?.dedupeKeys, ["Acme/Widget#1:s1:fail"])
    }
}

final class DeliveryPlannerTests: XCTestCase {
    private func fail() -> NoticeEvent {
        var e = NoticeEvent(id: "ci-1", kind: .ciFailed, rowKey: "Acme/Widget#1", passCount: 0, failCount: 1)
        e.entries = [NoticeEntry(key: "Acme/Widget#1", label: "Widget #1", short: "#1", failed: true, failedNames: ["t"], checkCount: 5, duration: nil, session: "", prURL: nil, runURL: nil, dedupeKey: "k")]
        return e
    }
    private func pass() -> NoticeEvent {
        var e = NoticeEvent(id: "ci-2", kind: .ciPassed, rowKey: "Acme/Widget#2", passCount: 1, failCount: 0)
        e.entries = [NoticeEntry(key: "Acme/Widget#2", label: "Widget #2", short: "#2", failed: false, failedNames: [], checkCount: 5, duration: nil, session: "", prURL: nil, runURL: nil, dedupeKey: "k2")]
        return e
    }
    private func dev(_ id: String, human: Bool = true, active: Bool = false, _ f: (inout DevicePrefs) -> Void = { _ in }) -> PlannerDevice {
        var p = DevicePrefs(); f(&p); return PlannerDevice(id: id, isHuman: human, prefs: p, userActive: active)
    }

    func testAgentsAreNeverTargetsAndTheActiveDeviceWins() {
        let p = DeliveryPlanner()
        let out = p.plan(events: [fail()], devices: [dev("mac", active: true), dev("phone"), dev("agent", human: false)], notifyOn: .activeDevice, now: t0)
        XCTAssertEqual(out.map(\.targets), [["mac"]])
        let none = p.plan(events: [fail()], devices: [dev("mac"), dev("phone"), dev("agent", human: false)], notifyOn: .activeDevice, now: t0)
        XCTAssertEqual(none.first?.targets, ["mac", "phone"], "nobody active: every human device that allows it")
        let all = p.plan(events: [fail()], devices: [dev("mac", active: true), dev("phone")], notifyOn: .allDevices, now: t0)
        XCTAssertEqual(all.first?.targets, ["mac", "phone"])
    }

    func testEachDevicesOwnSwitchesAndScopeApply() {
        let p = DeliveryPlanner()
        let out = p.plan(events: [fail(), pass()], devices: [dev("a") { $0.notifyCIDone = false }, dev("b") { $0.ciScope = .marked }, dev("c")], notifyOn: .allDevices, now: t0)
        XCTAssertEqual(out.first { $0.event.id == "ci-1" }?.targets, ["a", "b", "c"])
        XCTAssertEqual(out.first { $0.event.id == "ci-2" }?.targets, ["c"])
        let marked = p.plan(events: [pass()], devices: [dev("b") { $0.ciScope = .marked }], notifyOn: .allDevices, markedTargets: ["Acme/Widget#2"], now: t0)
        XCTAssertEqual(marked.first?.targets, ["b"])
    }

    /// L-quiet: 23:30 UTC is 07:30 in Taipei. The holder (an agent in UTC) judges each device in its own zone.
    func testQuietHoursAreJudgedInTheDevicesTimeZone() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 23, minute: 30))!
        func quiet(_ p: inout DevicePrefs, tz: String) { p.quietStartMinute = 23 * 60; p.quietEndMinute = 7 * 60; p.timeZone = tz }
        let p = DeliveryPlanner()
        let out = p.plan(events: [pass()], devices: [dev("taipei") { quiet(&$0, tz: "Asia/Taipei") }, dev("london") { quiet(&$0, tz: "UTC") }], notifyOn: .allDevices, now: now)
        XCTAssertEqual(out.first?.targets, ["taipei"], "07:30 in Taipei is after the quiet hours; 23:30 in UTC is inside them")
    }

    func testMuteHoldsBackAndSummarisesAfterwards() {
        let p = DeliveryPlanner()
        let muted = dev("mac") { $0.mutedUntil = t0.addingTimeInterval(60) }
        XCTAssertTrue(p.plan(events: [fail(), pass()], devices: [muted], notifyOn: .allDevices, now: t0).isEmpty)
        let after = p.plan(events: [], devices: [dev("mac")], notifyOn: .allDevices, now: t0.addingTimeInterval(120))
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after[0].event.kind, .summary)
        XCTAssertEqual([after[0].event.passCount, after[0].event.failCount], [1, 1])
        XCTAssertEqual(after[0].targets, ["mac"])
        XCTAssertTrue(p.plan(events: [], devices: [dev("mac")], notifyOn: .allDevices, now: t0.addingTimeInterval(180)).isEmpty, "only once")
        // state survives a hand-over
        let state = try! JSONDecoder().decode(PlannerState.self, from: JSONEncoder().encode(p.state))
        XCTAssertEqual(state, p.state)
    }
}
