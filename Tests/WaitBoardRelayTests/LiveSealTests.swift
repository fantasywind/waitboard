// The Live Activity card sealed for one phone's widget (relay DESIGN 7.5): the cross-language vector, what a widget refuses, the widget key files, the key
// in the phone's sealed metadata, and the posts a holder makes. The TypeScript side: packages/relay-crypto/test/live.test.ts, packages/agent/test/liveInterop.test.ts
// and the conformance vectors (packages/conformance/vectors/v1/live.json).
import XCTest
import Crypto
@testable import WaitBoardCore
@testable import WaitBoardRelay
@testable import WaitBoardActivity

final class LiveSealTests: XCTestCase {
    private struct Vector: Decodable { var key, nonce, target, collapseId, stage, plaintext, aad, w: String; var sealedAt: Int64 }
    private let vector: Vector = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/relay/vectors/live-widget.json")
        return try! JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
    }()
    private func bytes(_ hex: String) -> Data { Data(stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! }) }
    private var ctx: LiveSealContext { LiveSealContext(target: vector.target, collapseId: vector.collapseId, stage: vector.stage) }
    private let now = Date(timeIntervalSince1970: 1_800_000_150)

    // MARK: the vector the TypeScript side reproduces

    func testTheSharedVectorHasTheSameAuthenticatedDataSealAndOpen() throws {
        XCTAssertEqual(Hex.encode(try LiveSeal.aad(ctx)), vector.aad)
        XCTAssertEqual(try LiveSeal.sealBytes(Data(vector.plaintext.utf8), key: bytes(vector.key), context: ctx, nonce: bytes(vector.nonce)), vector.w)
        guard case .success(let plain) = LiveSeal.openBytes(vector.w, key: bytes(vector.key), context: ctx) else { return XCTFail("does not open") }
        XCTAssertEqual(String(data: plain, encoding: .utf8), vector.plaintext)
    }

    func testTheSharedPlaintextIsACardAndItEncodesBackToTheSameBytes() throws {
        guard case .success(let opened) = LiveSeal.open(vector.w, key: bytes(vector.key), context: ctx, now: now) else { return XCTFail("does not open as a card") }
        XCTAssertEqual(opened.state.rows.map(\.phase), [.failed, .running, .queued])
        XCTAssertEqual(opened.sealedAt, Date(timeIntervalSince1970: Double(vector.sealedAt) / 1000))
        let again = try LiveSeal.seal(opened.state, sealedAt: opened.sealedAt, key: bytes(vector.key), context: ctx, nonce: bytes(vector.nonce))
        XCTAssertEqual(again, vector.w, "Swift writes the plaintext the TypeScript engine wrote, byte for byte")
    }

    // MARK: what does not open

    func testACardForAnotherPhoneActivityStageOrKeyOrAChangedOneDoesNotOpen() throws {
        let k = bytes(vector.key), w = vector.w
        func refusal(_ w: String, key: Data? = nil, _ c: LiveSealContext? = nil) -> LiveSealRefusal? { if case .failure(let r) = LiveSeal.openBytes(w, key: key ?? k, context: c ?? ctx) { return r }; return nil }
        XCTAssertEqual(refusal(w, LiveSealContext(target: "otherotherotherotherother", collapseId: ctx.collapseId, stage: ctx.stage)), .authentication, "A's card is not B's")
        XCTAssertEqual(refusal(w, LiveSealContext(target: ctx.target, collapseId: "live-mo4x9y", stage: ctx.stage)), .authentication)
        XCTAssertEqual(refusal(w, LiveSealContext(target: ctx.target, collapseId: ctx.collapseId, stage: "start")), .authentication, "an update is not a start")
        XCTAssertEqual(refusal(w, LiveSealContext(target: ctx.target, collapseId: ctx.collapseId, stage: "end")), .authentication, "and not an end")
        XCTAssertEqual(refusal(w, key: LiveSeal.newKey()), .authentication)
        var raw = LiveSeal.base64urlDecode(w)!
        for at in [0, 11, 12, raw.count - 1] {
            raw[at] ^= 1
            XCTAssertEqual(refusal(LiveSeal.base64urlEncode(raw)), .authentication, "byte \(at)")
            raw[at] ^= 1
        }
        XCTAssertEqual(refusal(""), .encoding); XCTAssertEqual(refusal(String(repeating: "A", count: 37)), .encoding)
        XCTAssertEqual(refusal(String(repeating: "A", count: LiveSeal.maxWireChars + 1)), .size)
        XCTAssertEqual(refusal(String(repeating: "A", count: 60) + "=="), .encoding); XCTAssertEqual(refusal(String(repeating: "!", count: 60)), .encoding)
        XCTAssertEqual(refusal(w, key: Data(count: 31)), .size)
    }

    func testTheSealIsBoundToItsFieldsWithoutAmbiguityAndUsesAFreshNonceEveryTime() throws {
        XCTAssertNotEqual(try LiveSeal.aad(LiveSealContext(target: "ab", collapseId: "c", stage: "end")), try LiveSeal.aad(LiveSealContext(target: "a", collapseId: "bc", stage: "end")))
        let k = LiveSeal.newKey(), p = Data("x".utf8)
        let nonces = Set(try (0..<50).map { _ in String(try LiveSeal.sealBytes(p, key: k, context: ctx).prefix(16)) })
        XCTAssertEqual(nonces.count, 50)
        XCTAssertThrowsError(try LiveSeal.sealBytes(p, key: Data(count: 16), context: ctx))
        XCTAssertThrowsError(try LiveSeal.sealBytes(p, key: k, context: ctx, nonce: Data(count: 24)))
        XCTAssertThrowsError(try LiveSeal.sealBytes(Data(count: 3000), key: k, context: ctx)) { XCTAssertEqual($0 as? LiveSealError, .tooLarge) }
    }

    private func card(at t: Date, _ edit: (inout LiveActivityState) -> Void = { _ in }) -> LiveActivityState {
        var s = LiveActivityState(rows: [LiveRow(rowId: "acme/api#219", repo: "acme/api", ref: "#219", phase: .failed, done: 3, total: 5, failedName: "lint", failedCount: 1, url: "https://github.com/acme/api/pull/219", finishedAt: t)],
                                  waiting: 0, fastestEtaAt: nil, startedAt: t.addingTimeInterval(-300), updatedAt: t)
        edit(&s); return s
    }

    func testTheWidgetChecksTheTypeVersionRowsAndTheAgeOfTheCard() throws {
        let k = LiveSeal.newKey(), n = Date()
        func open(_ edit: (inout LiveActivityState) -> Void, sealedAt: Date = n, at: Date = n) throws -> LiveSealRefusal? {
            let w = try LiveSeal.seal(card(at: n, edit), sealedAt: sealedAt, key: k, context: ctx)
            if case .failure(let r) = LiveSeal.open(w, key: k, context: ctx, now: at) { return r }; return nil
        }
        XCTAssertNil(try open { _ in })
        XCTAssertEqual(try open { $0.type = "notice" }, .type)
        XCTAssertEqual(try open { $0.v = 3 }, .version)
        XCTAssertEqual(try open { $0.rows = [] }, .rows)
        XCTAssertEqual(try open { st in st.rows = Array(repeating: st.rows[0], count: LiveSummary.maxRows + 1) }, .rows)
        XCTAssertNil(try open({ _ in }, at: n.addingTimeInterval(7 * 3600)))
        XCTAssertEqual(try open({ _ in }, at: n.addingTimeInterval(8 * 3600 + 1)), .age, "older than the 8 h stale date")
        XCTAssertNil(try open({ _ in }, sealedAt: n.addingTimeInterval(100)), "a little ahead is the two clocks")
        XCTAssertNil(try open({ _ in }, sealedAt: n.addingTimeInterval(590)), "a phone clock that runs minutes behind still opens a holder's card")
        XCTAssertEqual(try open({ _ in }, sealedAt: n.addingTimeInterval(601)), .age, "sealed in the future")
        // not a card at all, whatever it is sealed under
        let w = try LiveSeal.sealBytes(Data("{\"sealedAt\":1}".utf8), key: k, context: ctx)
        if case .failure(let r) = LiveSeal.open(w, key: k, context: ctx, now: n) { XCTAssertEqual(r, .body) } else { XCTFail("opened") }
    }

    // MARK: the key files (app writes, widget reads)

    private func tempDir() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("wb-live-\(UUID().uuidString)", isDirectory: true) }

    func testTheKeyFilesAreWrittenReadAndRemoved() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let files = LiveKeyFiles(directory: dir.appendingPathComponent("live"))
        XCTAssertNil(files.readKey()); XCTAssertNil(files.readDeviceId())
        let key = LiveSeal.newKey()
        try files.write(key: key, deviceId: "phonephonephonephonephone")
        XCTAssertEqual(files.readKey(), key); XCTAssertEqual(files.readDeviceId(), "phonephonephonephonephone")
        #if canImport(Darwin)   // backup exclusion is an Apple file attribute; Linux has no backup to stay out of
        XCTAssertTrue(files.isExcludedFromBackup(), "the key is not copied into an iCloud or computer backup")
        #endif
        try files.write(key: LiveSeal.newKey(), deviceId: "phonephonephonephonephone")   // an atomic rewrite makes a new file: still excluded
        #if canImport(Darwin)
        XCTAssertTrue(files.isExcludedFromBackup())
        #endif
        try files.write(key: key, deviceId: "phonephonephonephonephone")
        XCTAssertThrowsError(try files.write(key: Data(count: 16), deviceId: "x"))
        // a file that is not exactly 32 bytes, or an empty or enormous id, is not a key: the widget draws the placeholder
        try Data(count: 31).write(to: dir.appendingPathComponent("live/live-key.bin")); XCTAssertNil(files.readKey())
        try Data(count: 33).write(to: dir.appendingPathComponent("live/live-key.bin")); XCTAssertNil(files.readKey())
        try Data().write(to: dir.appendingPathComponent("live/device-id")); XCTAssertNil(files.readDeviceId())
        try Data(repeating: 65, count: 65).write(to: dir.appendingPathComponent("live/device-id")); XCTAssertNil(files.readDeviceId())
        try files.write(key: key, deviceId: "phonephonephonephonephone")
        files.remove()
        XCTAssertNil(files.readKey()); XCTAssertNil(files.readDeviceId())
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("live/live-key.bin").path))
    }

    // MARK: the widget's entry

    private func files(_ key: Data, device: String) throws -> (LiveKeyFiles, URL) {
        let dir = tempDir(); let f = LiveKeyFiles(directory: dir)
        try f.write(key: key, deviceId: device); return (f, dir)
    }
    private let phone = "phonephonephonephonephone"

    private func wire(_ state: LiveActivityState, key: Data, target: String? = nil, collapseId: String = "live-a", stage: String = "update", sealedAt: Date? = nil) throws -> LiveActivityWire {
        let c = LiveSealContext(target: target ?? phone, collapseId: collapseId, stage: stage)
        return LiveActivityWire(id: "e1", c: collapseId, s: stage, w: try LiveSeal.seal(state, sealedAt: sealedAt ?? state.updatedAt, key: key, context: c))
    }

    func testTheWidgetOpensACardForItsOwnPhoneAndOnlyThat() throws {
        let key = LiveSeal.newKey(), n = Date()
        let (f, dir) = try files(key, device: phone); defer { try? FileManager.default.removeItem(at: dir) }
        let good = try wire(card(at: n), key: key)
        XCTAssertEqual(LiveStateOpener.open(good, files: f, now: n)?.rows.first?.failedName, "lint")
        XCTAssertNil(LiveStateOpener.open(try wire(card(at: n), key: key, target: "otherotherotherotherother"), files: f, now: n), "sealed for another phone")
        XCTAssertNil(LiveStateOpener.open(try wire(card(at: n), key: LiveSeal.newKey()), files: f, now: n), "another key")
        var rebadged = good; rebadged.s = "end"
        XCTAssertNil(LiveStateOpener.open(rebadged, files: f, now: n), "an update relabelled as an end")
        rebadged = good; rebadged.c = "live-b"
        XCTAssertNil(LiveStateOpener.open(rebadged, files: f, now: n), "another activity")
        rebadged = good; rebadged.v = 1
        XCTAssertNil(LiveStateOpener.open(rebadged, files: f, now: n))
        // the event id is not authenticated: it changes nothing (and a relay gains nothing from it)
        rebadged = good; rebadged.id = "other"
        XCTAssertNotNil(LiveStateOpener.open(rebadged, files: f, now: n))
    }

    func testWithoutAKeyFileOrADeviceIdTheWidgetFailsClosed() throws {
        let key = LiveSeal.newKey(), n = Date()
        let (f, dir) = try files(key, device: phone); defer { try? FileManager.default.removeItem(at: dir) }
        let w = try wire(card(at: n), key: key)
        let ledger = MemoryLiveLedger(), memory = LiveCardMemory()
        XCTAssertNotNil(LiveStateOpener.resolve(w, files: f, activityId: "a1", ledger: ledger, memory: memory, now: n))
        f.remove()
        XCTAssertNil(LiveStateOpener.resolve(w, files: f, activityId: "a1", ledger: ledger, memory: memory, now: n), "left or revoked: the placeholder, not the card it drew before")
        XCTAssertEqual(LiveStateOpener.diagnose(w, files: f, now: n), "key file: missing or not 32 bytes")
        try f.write(key: key, deviceId: phone)
        XCTAssertEqual(LiveStateOpener.diagnose(w, files: f, now: n).prefix(2), "ok")
        XCTAssertEqual(LiveStateOpener.diagnose(LiveActivityWire(id: "x", c: "c", s: "update", w: "AAAA"), files: f, now: n), "refused: encoding")
        XCTAssertEqual(LiveStateOpener.diagnose(LiveActivityWire(v: 1, id: "x", c: "", s: "", w: ""), files: f, now: n), "wire version 1")
    }

    func testAnOlderBuildsContentStateDecodesAndFailsClosed() throws {
        let old = Data(#"{"v":1,"id":"abc","e":"AAAA"}"#.utf8)
        let w = try JSONDecoder().decode(LiveActivityWire.self, from: old)
        XCTAssertEqual(w.v, 1); XCTAssertEqual(w.w, "")
        let (f, dir) = try files(LiveSeal.newKey(), device: phone); defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertNil(LiveStateOpener.open(w, files: f))
        XCTAssertNoThrow(try JSONDecoder().decode(LiveActivityWire.self, from: Data("{}".utf8)))
        let enc = try JSONEncoder().encode(LiveActivityWire(id: "i", c: "c", s: "start", w: "W"))
        XCTAssertEqual(Set((try JSONSerialization.jsonObject(with: enc) as! [String: Any]).keys), ["v", "id", "c", "s", "w"])
    }

    // MARK: monotonic (the widget cannot write; its memory and the app's ledger are the floor)

    func testAnOlderCardResentByTheRelayKeepsTheCurrentCard() throws {
        let key = LiveSeal.newKey(), n = Date()
        let (f, dir) = try files(key, device: phone); defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = MemoryLiveLedger(), memory = LiveCardMemory()
        func w(_ phase: LiveRow.Phase, _ t: TimeInterval) throws -> LiveActivityWire { try wire(card(at: n.addingTimeInterval(t)) { $0.rows[0].phase = phase }, key: key) }
        func phase(_ x: LiveActivityWire) -> LiveRow.Phase? { LiveStateOpener.resolve(x, files: f, activityId: "a1", ledger: ledger, memory: memory, now: n)?.rows.first?.phase }
        let running = try w(.running, -20), failed = try w(.failed, 0)
        XCTAssertEqual(phase(running), .running)
        XCTAssertEqual(phase(failed), .failed, "a normal increase is accepted")
        XCTAssertEqual(phase(running), .failed, "the old state is refused: the card stays")
        XCTAssertEqual(phase(failed), .failed, "the same state again changes nothing")
    }

    func testAfterTheWidgetProcessRestartsTheAppsLedgerIsTheFloor() throws {
        let key = LiveSeal.newKey(), n = Date()
        let (f, dir) = try files(key, device: phone); defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = MemoryLiveLedger()
        func w(_ phase: LiveRow.Phase, _ t: TimeInterval) throws -> LiveActivityWire { try wire(card(at: n.addingTimeInterval(t)) { $0.rows[0].phase = phase }, key: key) }
        // the app, in the foreground, saw the failed card and recorded it
        LiveStateOpener.record(try w(.failed, 0), files: f, activityId: "a1", ledger: ledger, now: n)
        LiveStateOpener.record(try w(.running, -20), files: f, activityId: "a1", ledger: ledger, now: n)   // an older one never lowers it
        // a new process of the widget (empty memory): the relay replays the older running card
        let fresh = LiveCardMemory()
        XCTAssertEqual(LiveStateOpener.resolve(try w(.running, -20), files: f, activityId: "a1", ledger: ledger, memory: fresh, now: n)?.rows.first?.phase, .failed)
        XCTAssertEqual(LiveStateOpener.resolve(try w(.passed, 30), files: f, activityId: "a1", ledger: ledger, memory: fresh, now: n.addingTimeInterval(30))?.rows.first?.phase, .passed, "a newer one is drawn")
        // a card that does not verify is never recorded
        let other = MemoryLiveLedger()
        LiveStateOpener.record(try wire(card(at: n), key: LiveSeal.newKey()), files: f, activityId: "a1", ledger: other, now: n)
        XCTAssertTrue(other.isEmpty)
    }

    func testTheHoldersUpdateIsAcceptedByTheCardThePhoneStartedItself() throws {
        let key = LiveSeal.newKey(), n = Date()
        let (f, dir) = try files(key, device: phone); defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = MemoryLiveLedger(), memory = LiveCardMemory()
        func w(start: TimeInterval, _ phase: LiveRow.Phase, _ t: TimeInterval, collapse: String) throws -> LiveActivityWire {
            try wire(card(at: n.addingTimeInterval(t)) { $0.startedAt = n.addingTimeInterval(start); $0.rows[0].phase = phase }, key: key, collapseId: collapse)
        }
        func phase(_ x: LiveActivityWire, at: TimeInterval = 0) -> LiveRow.Phase? { LiveStateOpener.resolve(x, files: f, activityId: "a1", ledger: ledger, memory: memory, now: n.addingTimeInterval(at))?.rows.first?.phase }
        XCTAssertEqual(phase(try w(start: -100, .running, -10, collapse: LiveStateOpener.localCollapseId)), .running)
        XCTAssertEqual(phase(try w(start: -600, .failed, 0, collapse: "live-h")), .failed, "a newer genuine state of the one card is drawn")
        XCTAssertEqual(phase(try w(start: -600, .passed, 30, collapse: "live-h"), at: 30), .passed, "and so is the holder's end")
        XCTAssertEqual(phase(try w(start: -3600, .running, -60, collapse: "live-old")), .passed, "an older card of another start, replayed, is refused")
    }

    func testAnActivityStaysBoundToTheFirstCollapseIdItAccepted() throws {
        let key = LiveSeal.newKey(), n = Date()
        let (f, dir) = try files(key, device: phone); defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = MemoryLiveLedger(), memory = LiveCardMemory()
        func w(_ phase: LiveRow.Phase, _ t: TimeInterval, collapse: String, stage: String = "update") throws -> LiveActivityWire {
            try wire(card(at: n.addingTimeInterval(t)) { $0.rows[0].phase = phase }, key: key, collapseId: collapse, stage: stage)
        }
        func phase(_ x: LiveActivityWire, id: String = "a1", at: TimeInterval = 0) -> LiveRow.Phase? { LiveStateOpener.resolve(x, files: f, activityId: id, ledger: ledger, memory: memory, now: n.addingTimeInterval(at))?.rows.first?.phase }
        XCTAssertEqual(phase(try w(.running, -30, collapse: "live-h")), .running)
        // a relay moves a genuine, newer card of this phone's other activity here: it opens, but the activity is another one
        XCTAssertEqual(phase(try w(.failed, 0, collapse: "live-other")), .running, "the card the activity has stays")
        XCTAssertEqual(phase(try w(.failed, 0, collapse: "live-h")), .failed, "its own collapse id still follows")
        // a card with the other collapse id is drawn by an activity that has none yet
        XCTAssertEqual(phase(try w(.failed, 0, collapse: "live-other"), id: "a2"), .failed)
        // an end sent with an update card is a card of the same activity: the stage is not what binds (the widget cannot see the push's event)
        XCTAssertEqual(phase(try w(.passed, 30, collapse: "live-h", stage: "end"), at: 30), .passed)
    }

    func testTheOnlyChangeOfBindingIsFromTheAppsOwnCardToAHoldersAndItIsFinal() throws {
        let key = LiveSeal.newKey(), n = Date()
        let (f, dir) = try files(key, device: phone); defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = MemoryLiveLedger(), memory = LiveCardMemory()
        func w(_ phase: LiveRow.Phase, _ t: TimeInterval, collapse: String) throws -> LiveActivityWire {
            try wire(card(at: n.addingTimeInterval(t)) { $0.rows[0].phase = phase }, key: key, collapseId: collapse)
        }
        func phase(_ x: LiveActivityWire, at: TimeInterval = 0) -> LiveRow.Phase? { LiveStateOpener.resolve(x, files: f, activityId: "a1", ledger: ledger, memory: memory, now: n.addingTimeInterval(at))?.rows.first?.phase }
        XCTAssertEqual(phase(try w(.running, -30, collapse: LiveStateOpener.localCollapseId)), .running)
        XCTAssertEqual(phase(try w(.failed, 0, collapse: "live-h")), .failed, "the app's card hands over to a holder's, once")
        XCTAssertEqual(phase(try w(.passed, 30, collapse: "live-x"), at: 30), .failed, "another holder's id is refused from then on")
        XCTAssertEqual(phase(try w(.passed, 40, collapse: LiveStateOpener.localCollapseId), at: 40), .failed, "and so is the app's own card (a replay of its old one)")
        XCTAssertEqual(phase(try w(.passed, 50, collapse: "live-h"), at: 50), .passed)
    }

    func testTheBindingSurvivesAWidgetProcessRestartThroughTheAppsLedgerAndNeverFollowsAnotherActivity() throws {
        let key = LiveSeal.newKey(), n = Date()
        let (f, dir) = try files(key, device: phone); defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = MemoryLiveLedger()
        func w(_ phase: LiveRow.Phase, _ t: TimeInterval, collapse: String) throws -> LiveActivityWire {
            try wire(card(at: n.addingTimeInterval(t)) { $0.rows[0].phase = phase }, key: key, collapseId: collapse)
        }
        // the app, in the foreground, recorded the holder's card of activity a1
        LiveStateOpener.record(try w(.running, -30, collapse: "live-h"), files: f, activityId: "a1", ledger: ledger, now: n)
        // a card of another activity is not recorded over it either
        LiveStateOpener.record(try w(.failed, 0, collapse: "live-other"), files: f, activityId: "a1", ledger: ledger, now: n)
        let fresh = LiveCardMemory()
        XCTAssertEqual(LiveStateOpener.resolve(try w(.failed, 0, collapse: "live-other"), files: f, activityId: "a1", ledger: ledger, memory: fresh, now: n)?.rows.first?.phase, .running, "a new process still knows which activity this is")
        XCTAssertEqual(LiveStateOpener.resolve(try w(.failed, 0, collapse: "live-h"), files: f, activityId: "a1", ledger: ledger, memory: fresh, now: n)?.rows.first?.phase, .failed)
        // a record an older build wrote has no collapse id: it binds nothing
        struct Old: Codable { var state: LiveActivityState; var sealedAt: Date }
        let old = MemoryLiveLedger()
        old.save("a1", try JSONEncoder().encode(Old(state: card(at: n.addingTimeInterval(-60)), sealedAt: n.addingTimeInterval(-60))))
        XCTAssertNotNil(LiveStateOpener.resolve(try w(.failed, 0, collapse: "live-any"), files: f, activityId: "a1", ledger: old, memory: LiveCardMemory(), now: n))
    }

    func testARememberedCardOlderThanMaxAgeIsNotKept() throws {
        let key = LiveSeal.newKey(), n = Date()
        let (f, dir) = try files(key, device: phone); defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = MemoryLiveLedger(), memory = LiveCardMemory()
        let old = n.addingTimeInterval(-9 * 3600)
        LiveStateOpener.record(try wire(card(at: old), key: key, sealedAt: old), files: f, activityId: "a1", ledger: ledger, now: old)
        XCTAssertNotNil(ledger.load("a1"))
        XCTAssertNil(LiveStateOpener.resolve(LiveActivityWire(id: "x", c: "c", s: "update", w: "AAAA"), files: f, activityId: "a1", ledger: ledger, memory: memory, now: n), "unverifiable: the placeholder, not the old card")
        // and an older (still genuine) card is not held back by a floor that is itself expired
        XCTAssertNotNil(LiveStateOpener.resolve(try wire(card(at: n.addingTimeInterval(-30)), key: key), files: f, activityId: "a1", ledger: ledger, memory: memory, now: n))
    }

    func testTheAppSealsItsOwnCardForItsOwnWidget() throws {
        let key = LiveSeal.newKey(), n = Date()
        let (f, dir) = try files(key, device: phone); defer { try? FileManager.default.removeItem(at: dir) }
        for stage in [LiveStage.start, .update, .end] {
            let w = try XCTUnwrap(LiveStateOpener.seal(card(at: n), stage: stage, files: f, now: n))
            XCTAssertEqual(w.v, 2); XCTAssertEqual(w.s, stage.rawValue); XCTAssertEqual(w.c, LiveStateOpener.localCollapseId)
            XCTAssertEqual(LiveStateOpener.open(w, files: f, now: n)?.rows.first?.rowId, "acme/api#219")
            var relabelled = w; relabelled.s = stage == .end ? "start" : "end"
            XCTAssertNil(LiveStateOpener.open(relabelled, files: f, now: n))
            XCTAssertFalse(String(data: try JSONEncoder().encode(w), encoding: .utf8)!.contains("acme"), "nothing readable in the content state")
        }
        f.remove()
        XCTAssertNil(LiveStateOpener.seal(card(at: n), stage: .start, files: f), "no key, no card")
    }

    // MARK: the defaults ledger

    func testTheDefaultsLedgerDropsEveryLiveKey() {
        let suite = "wb-live-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        d.set("keep", forKey: "onboarded")
        let l = DefaultsLiveLedger(d)
        l.save("a1", Data([1])); l.save("a2", Data([2]))
        l.remove("a1")
        XCTAssertNil(l.load("a1")); XCTAssertNotNil(l.load("a2"))
        l.removeAll()
        XCTAssertNil(l.load("a2")); XCTAssertEqual(d.string(forKey: "onboarded"), "keep")
    }
}
