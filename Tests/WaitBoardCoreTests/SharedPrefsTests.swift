// What a device accepts from the shared preferences on the relay (relay DESIGN 8.5). `packages/engine/test/wire/shared-prefs-cases.json` is read by the TypeScript
// engine as well (`sharedPrefs.test.ts`): both sides must give the same answer for every case.
import XCTest
import Foundation
@testable import WaitBoardCore

final class SharedPrefsTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Case: Decodable { var name: String; var input: RawJSON; var expected: RawJSON }
        var base: SharedPrefs
        var baseRaw: RawJSON
        var cases: [Case]
        private enum Keys: String, CodingKey { case base, cases }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            base = try c.decode(SharedPrefs.self, forKey: .base)
            baseRaw = try c.decode(RawJSON.self, forKey: .base)
            cases = try c.decode([Case].self, forKey: .cases)
        }
    }

    private func fixture() throws -> Fixture {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("packages/engine/test/wire/shared-prefs-cases.json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func testEveryCaseOfTheSharedFixture() throws {
        let f = try fixture()
        XCTAssertGreaterThan(f.cases.count, 10)
        guard case .object(let baseObject) = f.baseRaw else { return XCTFail() }
        for c in f.cases {
            let expected: [String: RawJSON]
            switch c.expected {
            case .string("base"): expected = baseObject
            case .object(let over): expected = baseObject.merging(over) { _, new in new }
            default: return XCTFail("bad fixture: \(c.name)")
            }
            // compared as JSON: a train entry without `deployBranch` means "no deploy" on the wire, which `TrainConfig.init(from:)` would read as the default branch
            let actual = try JSONDecoder().decode(RawJSON.self, from: JSONEncoder().encode(SharedPrefs.sanitized(c.input, onto: f.base)))
            XCTAssertEqual(actual, .object(expected), c.name)
        }
    }

    func testLimitsOnListsAndStrings() {
        let base = SharedPrefs()
        func repos(_ n: Int) -> RawJSON { .object(["extraRepos": .array((0..<n).map { .string("acme/r\($0)") })]) }
        XCTAssertEqual(SharedPrefs.sanitized(repos(500), onto: base).extraRepos.count, 500)
        XCTAssertEqual(SharedPrefs.sanitized(repos(501), onto: base).extraRepos, [])
        let long: RawJSON = .object(["extraRepos": .array([.string("acme/" + String(repeating: "x", count: 101))])])
        XCTAssertEqual(SharedPrefs.sanitized(long, onto: base).extraRepos, [])
        XCTAssertEqual(SharedPrefs.sanitized(.null, onto: base), base)
        XCTAssertEqual(SharedPrefs.sanitized(.array([]), onto: base), base)
    }

    func testBooleansAndFractionsAreNotNumbers() throws {
        let raw = try JSONDecoder().decode(RawJSON.self, from: Data(#"{"historyDays":true,"activePollSeconds":15.5,"idlePollSeconds":60}"#.utf8))
        var base = SharedPrefs(); base.historyDays = 5; base.activePollSeconds = 20; base.idlePollSeconds = 99
        let out = SharedPrefs.sanitized(raw, onto: base)
        XCTAssertEqual([out.historyDays, out.activePollSeconds, out.idlePollSeconds], [5, 20, 60])
    }

    func testOnlyTheChangedFieldsAreLaidOver() {
        let base = SharedPrefs()
        var mine = base; mine.markedTargets = ["acme/widget#1"]
        var theirs = base; theirs.extraRepos = ["acme/widget"]; theirs.historyDays = 7
        XCTAssertEqual(mine.changedFields(from: base), [.markedTargets])
        var expected = theirs; expected.markedTargets = ["acme/widget#1"]
        XCTAssertEqual(theirs.overlaying(mine, fields: mine.changedFields(from: base)), expected)
    }

    func testTheOrderOfASetLikeListIsNotAChange() {
        var a = SharedPrefs(); a.markedTargets = ["acme/widget#1", "acme/widget#2"]; a.extraRepos = ["acme/a", "acme/b"]
        var b = a; b.markedTargets = ["acme/widget#2", "acme/widget#1"]
        XCTAssertEqual(a.changedFields(from: b), [])
        b.extraRepos = ["acme/b", "acme/a"]
        XCTAssertEqual(a.changedFields(from: b), [.extraRepos])
    }

    func testTheSharedPartRoundTripsThroughPrefs() {
        var p = Prefs(); p.markedTargets = ["acme/widget#1"]; p.notifyCIDone = false; p.activePollSeconds = 30
        let s = SharedPrefs(p, notifyOn: .allDevices)
        var q = Prefs(); q.notifyCIDone = true
        s.apply(to: &q)
        XCTAssertEqual(q.markedTargets, ["acme/widget#1"]); XCTAssertEqual(q.activePollSeconds, 30)
        XCTAssertTrue(q.notifyCIDone, "the fields that stay on the device are not touched")
        XCTAssertEqual(Set(SharedPrefs.Field.allCases.map(\.rawValue)).count, 13)
    }

    func testTheWireBodyIsWhatTypeScriptWrites() throws {
        var s = SharedPrefs(); s.markedTargets = ["acme/widget#12"]; s.notifyOn = .allDevices; s.trainRepos = [TrainConfig(repo: "acme/widget", deployBranch: nil)]
        let data = try JSONEncoder().encode(s)
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(o.keys), Set(SharedPrefs.Field.allCases.map(\.rawValue)).subtracting(["ownerLogin"]))
        let raw = try JSONDecoder().decode(RawJSON.self, from: data)
        XCTAssertEqual(SharedPrefs.sanitized(raw, onto: SharedPrefs()), s)
    }
}
