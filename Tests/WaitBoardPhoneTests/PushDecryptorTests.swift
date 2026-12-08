// The Notification Service Extension's logic (relay DESIGN 7.5): decrypt, render in the device language, de-duplicate by event id.
import XCTest
@testable import WaitBoardCore
@testable import WaitBoardRelay
@testable import WaitBoardPhone

final class PushDecryptorTests: XCTestCase {
    private let rid = RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16)))!

    private struct World {
        var holder: RelaySession, holderId: DeviceIdentity
        var phoneStore: MemoryKeyStore, phoneId: DeviceIdentity
        var decryptor: PushDecryptor
        var history: History, cache: RenderedCache
        var dir: URL
    }

    private func world(keyForPhone: Data? = nil) throws -> World {
        let hid = DeviceIdentity(), pid = DeviceIdentity(), server = FakeRelay(clock: FakeClock()), key = VaultWrap.newVaultKey()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wb-push-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // the holder (a Mac) and the phone, in one relay; the phone trusts the Mac as its approver
        let hring = VaultKeyring(); try hring.install(key, epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes))
        let holder = try RelaySession(config: RelayConfig(relayURL: "https://relay.test", relayId: rid.text, deviceId: hid.deviceId, kind: .mac, role: .owner), identity: hid, keyring: hring,
                                      api: server.api(for: hid.deviceId), trustedSeeds: [pid.deviceId: .agent], store: MemoryKeyStore())
        let store = MemoryKeyStore()
        try store.saveIdentity(pid)
        let config = RelayConfig(relayURL: "https://relay.test", relayId: rid.text, deviceId: pid.deviceId, kind: .ios, role: .owner)
        try store.write("config", JSONEncoder().encode(config))
        let pring = VaultKeyring(store: store); try pring.install(keyForPhone ?? key, epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes), issuer: hid.deviceId)
        let session = try RelaySession(config: config, identity: pid, keyring: pring, api: server.api(for: pid.deviceId), trustedSeeds: [pid.deviceId: .owner, hid.deviceId: .owner], store: store)
        try session.updateTrust([])        // writes the trust record the extension reads
        let history = History(path: dir.appendingPathComponent("h.sqlite").path), cache = RenderedCache(directory: dir.appendingPathComponent("rendered"))
        return World(holder: holder, holderId: hid, phoneStore: store, phoneId: pid, decryptor: PushDecryptor(store: store, history: history, cache: cache), history: history, cache: cache, dir: dir)
    }

    private func failedEvent() -> NoticeEvent {
        var e = NoticeEvent(id: "api#219", kind: .ciFailed, rowKey: "acme/api#219", passCount: 0, failCount: 1)
        e.entries = [NoticeEntry(key: "acme/api#219", label: "api #219", short: "#219", failed: true, failedNames: ["lint"], checkCount: 5, duration: 62, session: "", prURL: nil, runURL: "https://github.com/acme/api/actions/runs/1", dedupeKey: "acme/api#219:abc:fail")]
        e.dedupeKeys = ["acme/api#219:abc:fail"]
        return e
    }

    private func payload(_ w: World, _ e: NoticeEvent, targets: [String]) throws -> [AnyHashable: Any] {
        let post = try w.holder.makeEvent(e, collapseId: e.id, dedupeKeys: e.dedupeKeys, targets: targets, leaseEpoch: 3)
        return ["aps": ["alert": ["title": "WaitBoard", "body": "CI update"], "mutable-content": 1], "wb": ["v": 1, "id": post.id, "e": post.eventEnv]]
    }

    func testDecryptsRendersAndMarksTheEventDelivered() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        let info = try payload(w, failedEvent(), targets: [w.phoneId.deviceId])
        guard case .rendered(let c) = w.decryptor.handle(userInfo: info) else { return XCTFail("not decrypted") }
        XCTAssertEqual(c.title, NoticeRenderer.render(failedEvent()).title)
        XCTAssertTrue(c.title.contains("api #219"))
        XCTAssertTrue(c.sound, "a failure has a sound"); XCTAssertEqual(c.level, .active)
        XCTAssertEqual(c.threadId, "acme/api#219")
        XCTAssertTrue(w.history.wasNotified("delivered:\(c.eventId)"))
    }

    func testAPassIsPassiveAndSilent() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        var e = NoticeEvent(id: "p1", kind: .ciPassed, rowKey: "acme/api#220", passCount: 1, failCount: 0)
        e.entries = [NoticeEntry(key: "acme/api#220", label: "api #220", short: "#220", failed: false, failedNames: [], checkCount: 4, duration: 100, session: "", prURL: nil, runURL: nil, dedupeKey: "k")]
        guard case .rendered(let c) = w.decryptor.handle(userInfo: try payload(w, e, targets: [])) else { return XCTFail() }
        XCTAssertFalse(c.sound); XCTAssertEqual(c.level, .passive)
    }

    /// The same id a second time (the app showed it first, or the push repeats) comes back as the same text under the same collapse id, never as a new event.
    func testASecondPushWithTheSameIdRepeatsTheContent() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        let info = try payload(w, failedEvent(), targets: [w.phoneId.deviceId])
        guard case .rendered(let first) = w.decryptor.handle(userInfo: info) else { return XCTFail() }
        guard case .duplicate(let second) = w.decryptor.handle(userInfo: info) else { return XCTFail("expected a duplicate") }
        XCTAssertEqual(first, second); XCTAssertEqual(second.collapseId, "api#219")
    }

    func testAnEventTheAppShowedFirstIsARepeatInTheExtension() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        let info = try payload(w, failedEvent(), targets: [w.phoneId.deviceId])
        let id = (info["wb"] as! [String: Any])["id"] as! String
        w.cache.write(PushContent.make(event: failedEvent(), eventId: id))
        guard case .duplicate = w.decryptor.handle(userInfo: info) else { return XCTFail("expected a duplicate") }
    }

    func testAnEventForAnotherDeviceStaysAPlaceholder() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        let info = try payload(w, failedEvent(), targets: [DeviceIdentity().deviceId])
        guard case .placeholder = w.decryptor.handle(userInfo: info) else { return XCTFail("a relay must not redirect an event") }
    }

    func testAWrongVaultKeyOrAMangledEnvelopeStaysAPlaceholder() throws {
        let w = try world(keyForPhone: VaultWrap.newVaultKey())
        defer { try? FileManager.default.removeItem(at: w.dir) }
        guard case .placeholder = w.decryptor.handle(userInfo: try payload(w, failedEvent(), targets: [])) else { return XCTFail() }
        guard case .placeholder = w.decryptor.handle(userInfo: ["wb": ["v": 1, "id": "X1", "e": "AAAA"]]) else { return XCTFail() }
        guard case .placeholder = w.decryptor.handle(userInfo: ["aps": [:]]) else { return XCTFail() }
    }

    func testNoEnrollmentIsAPlaceholder() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        let empty = PushDecryptor(store: MemoryKeyStore(), history: w.history, cache: w.cache)
        guard case .placeholder = empty.handle(userInfo: try payload(w, failedEvent(), targets: [])) else { return XCTFail() }
    }

    func testTheRenderedCacheRefusesIdsThatAreNotPlainTokens() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wb-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = RenderedCache(directory: dir)
        cache.write(PushContent(eventId: "../evil", collapseId: "c", title: "t", body: "b", threadId: nil, sound: false, level: .passive, actionURL: nil, failCount: 0, passCount: 0))
        XCTAssertNil(cache.read("../evil"))
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.count, 0)
    }

    private func decryptor(_ w: World, at date: Date) -> PushDecryptor { PushDecryptor(store: w.phoneStore, history: w.history, cache: w.cache, clock: { date }) }

    func testAnEventSealedInTheFutureOrLongAgoIsNotShown() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        let info = try payload(w, failedEvent(), targets: [])
        guard case .placeholder(let r1) = decryptor(w, at: Date().addingTimeInterval(-3600)).handle(userInfo: info) else { return XCTFail("future") }
        XCTAssertTrue(r1.contains("future"))
        guard case .placeholder(let r2) = decryptor(w, at: Date().addingTimeInterval(3600)).handle(userInfo: info) else { return XCTFail("stale") }
        XCTAssertEqual(r2, "stale")
        XCTAssertFalse(w.history.wasNotified("delivered:\((info["wb"] as! [String: Any])["id"] as! String)"), "a refused event is not marked delivered")
    }

    func testAnOldIdIsNotRepeatedFromTheCache() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        let info = try payload(w, failedEvent(), targets: [])
        guard case .rendered = w.decryptor.handle(userInfo: info) else { return XCTFail() }
        guard case .placeholder = decryptor(w, at: Date().addingTimeInterval(3600)).handle(userInfo: info) else { return XCTFail("a replay an hour later must not show the old text") }
    }

    func testAnIdMarkedDeliveredWithoutCachedTextIsNotShownAgain() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        let info = try payload(w, failedEvent(), targets: [])
        w.history.markNotified("delivered:\((info["wb"] as! [String: Any])["id"] as! String)", at: Date())
        guard case .placeholder = w.decryptor.handle(userInfo: info) else { return XCTFail() }
    }

    func testABannerLinkOutsideGitHubIsDropped() {
        var e = failedEvent()
        e.entries = [NoticeEntry(key: "k", label: "api #1", short: "#1", failed: true, failedNames: ["lint"], checkCount: 1, duration: nil, session: "", prURL: nil, runURL: "https://evil.example/x", dedupeKey: "d")]
        XCTAssertNil(PushContent.make(event: e, eventId: "E1").actionURL)
        XCTAssertNotNil(PushContent.make(event: failedEvent(), eventId: "E2").actionURL)
    }

    // MARK: tap resolution: the relay's plaintext `url` never steers a tap

    func testATapOpensTheURLOfDecryptedContent() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        let info = try payload(w, failedEvent(), targets: [w.phoneId.deviceId])
        guard case .rendered(let c) = w.decryptor.handle(userInfo: info) else { return XCTFail("not decrypted") }
        XCTAssertEqual(w.cache.tapURL(userInfo: info)?.absoluteString, c.actionURL)
        XCTAssertEqual(c.actionURL, "https://github.com/acme/api/actions/runs/1")
    }

    func testAPlaintextURLThatWasNeverDecryptedDoesNotOpen() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        // the extension failed: the relay's raw payload is what the user taps, with a url it chose
        var info = try payload(w, failedEvent(), targets: [w.phoneId.deviceId])
        info["url"] = "https://github.com/evil/phish"
        XCTAssertNil(w.cache.tapURL(userInfo: info), "nothing was decrypted for this id")
        XCTAssertNil(w.cache.tapURL(userInfo: ["url": "https://github.com/evil/phish"]), "no id at all")
        XCTAssertNil(w.cache.tapURL(userInfo: ["wb": ["id": "../../etc/passwd"], "url": "https://github.com/evil"]))
    }

    func testATapDoesNotOpenAnOldCacheEntry() throws {
        let w = try world()
        defer { try? FileManager.default.removeItem(at: w.dir) }
        let info = try payload(w, failedEvent(), targets: [w.phoneId.deviceId])
        _ = w.decryptor.handle(userInfo: info)
        XCTAssertNil(w.cache.tapURL(userInfo: info, now: Date().addingTimeInterval(8 * 86400)))
    }
}
