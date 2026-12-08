import XCTest
import WaitBoardCore
@testable import WaitBoardRelay

/// The departure log rides in the holder's DeviceManifest: older manifests without it still read, and the snapshot stays small.
final class TrainLogManifestTests: XCTestCase {
    private func coder() -> (JSONEncoder, JSONDecoder) {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return (e, d)
    }

    private func snapshot(runs: Int, now: Date) -> TrainLogSnapshot {
        let list = (0..<runs).map { i in
            TrainRun(repo: "acme/widget", number: i, title: String(repeating: "t", count: 200), url: "https://github.com/acme/widget/pull/\(i)", startedAt: now.addingTimeInterval(-Double(i) * 600),
                     endedAt: now.addingTimeInterval(-Double(i) * 600 + 300), outcome: .landed,
                     members: (0..<4).map { TrainRunMember(number: i * 10 + $0, title: String(repeating: "m", count: 200), author: "someone", url: "https://github.com/acme/widget/pull/\(i * 10 + $0)", merged: true) },
                     reason: String(repeating: "r", count: 400), resolved: true)
        }
        return TrainLogSnapshot.build(list, now: now)
    }

    func testManifestWithTrainLogRoundTrips() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let log = snapshot(runs: 3, now: now)
        let (e, d) = coder()
        let m = DeviceManifest(sessions: nil, prefs: DevicePrefs(), timeZone: "UTC", publishedAt: now, trainLog: log)
        let back = try d.decode(DeviceManifest.self, from: e.encode(m))
        XCTAssertEqual(back.trainLog, log)
        XCTAssertEqual(back, m)
    }

    func testManifestOfAnOlderBuildDecodesWithoutTrainLog() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (e, d) = coder()
        let json = try e.encode(DeviceManifest(sessions: nil, prefs: DevicePrefs(), timeZone: "UTC", publishedAt: now))
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("trainLog"), "no log, no key")
        XCTAssertNil(try d.decode(DeviceManifest.self, from: json).trainLog)
    }

    func testABrokenTrainLogDoesNotSpoilTheManifest() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let (e, d) = coder()
        let json = try e.encode(DeviceManifest(sessions: nil, prefs: DevicePrefs(), timeZone: "Asia/Taipei", publishedAt: now, trainLog: snapshot(runs: 2, now: now)))
        for garbage: Any in [5, "text", [1, 2], ["schema": "x"], ["schema": 1, "generatedAt": "nope", "repos": [["repo": 3]]], ["schema": 9, "generatedAt": "2027-01-15T12:00:00Z", "repos": []]] {
            var o = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
            o["trainLog"] = garbage
            let m = try d.decode(DeviceManifest.self, from: JSONSerialization.data(withJSONObject: o))
            XCTAssertEqual(m.timeZone, "Asia/Taipei")
            XCTAssertEqual(m.publishedAt, now)
            XCTAssertTrue(m.trainLog?.isEmpty ?? true)
        }
    }

    func testAttachedSnapshotIsAtMost64KiB() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let big = snapshot(runs: 1500, now: now)
        XCTAssertGreaterThan(big.encoded().count, TrainLogSnapshot.maxBytes)
        XCTAssertLessThanOrEqual(big.trimmed().encoded().count, TrainLogSnapshot.maxBytes)
    }
}
