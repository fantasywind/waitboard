// The phone side of the Live Activity widget key (relay DESIGN 7.5): the key in the phone's sealed metadata, what a holder makes of it (one post per phone, sealed
// under that phone's key), what stays out of the notice readers, and the size of the push. The seal itself: Tests/WaitBoardRelayTests/LiveSealTests.swift.
import XCTest
@testable import WaitBoardCore
@testable import WaitBoardRelay
@testable import WaitBoardActivity
@testable import WaitBoardPhone

final class LiveStateOpenerTests: XCTestCase {
    private let rid = RelayIdentifier(Base32.encode(Data(repeating: 9, count: 16)))!

    private func record(_ id: DeviceIdentity, kind: DeviceKind = .ios) -> DeviceRecord {
        DeviceRecord(deviceId: id.deviceId, kind: kind, role: .owner, signPub: Base64URL.encode(id.signPub), kxPub: Base64URL.encode(id.kxPub))
    }

    private func session(_ id: DeviceIdentity, key: Data, trusting: [DeviceIdentity], server: FakeRelay = FakeRelay(clock: FakeClock()), kind: DeviceKind = .ios) throws -> RelaySession {
        let store = MemoryKeyStore()
        try store.saveIdentity(id)
        let config = RelayConfig(relayURL: "https://relay.test", relayId: rid.text, deviceId: id.deviceId, kind: kind, role: .owner)
        let ring = VaultKeyring(store: store); try ring.install(key, epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes), issuer: id.deviceId)
        var seeds: [String: DeviceRole] = [id.deviceId: .owner]
        for t in trusting { seeds[t.deviceId] = .owner }
        return try RelaySession(config: config, identity: id, keyring: ring, api: server.api(for: id.deviceId), trustedSeeds: seeds, store: store)
    }

    private func tempFiles() -> (LiveKeyFiles, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wb-livekey-\(UUID().uuidString)", isDirectory: true)
        return (LiveKeyFiles(directory: dir.appendingPathComponent("live")), dir)
    }

    private func state(at now: Date) -> LiveActivityState {
        LiveActivityState(rows: [LiveRow(rowId: "acme/api#219", repo: "acme/api", ref: "#219", phase: .failed, done: 3, total: 5, failedName: "lint", failedCount: 1, url: "https://github.com/acme/api/pull/219", finishedAt: now)],
                          waiting: 0, fastestEtaAt: nil, startedAt: now.addingTimeInterval(-300), updatedAt: now)
    }

    // MARK: the key in the sealed metadata

    func testThePhoneMakesAKeyPublishesItSealedAndTheHolderReadsIt() throws {
        let phone = DeviceIdentity(), holder = DeviceIdentity(), vault = VaultWrap.newVaultKey(), server = FakeRelay(clock: FakeClock())
        let p = try session(phone, key: vault, trusting: [holder], server: server), h = try session(holder, key: vault, trusting: [phone], server: server, kind: .mac)
        server.deviceList = [record(phone), record(holder, kind: .mac)]
        let (files, dir) = tempFiles(); defer { try? FileManager.default.removeItem(at: dir) }
        try p.rememberMeta(DeviceMeta(name: "My iPhone", model: "iPhone"))
        let key = try p.ensureLiveKey(files: files)
        XCTAssertEqual(files.readKey(), key); XCTAssertEqual(files.readDeviceId(), phone.deviceId)
        XCTAssertEqual(try p.ensureLiveKey(files: files), key, "the same key while nothing changed")
        XCTAssertNil(h.openMeta(server.deviceList[0])?.liveKeyBytes, "not published yet")
        try p.publishLiveKey(key, records: server.deviceList)
        let meta = try XCTUnwrap(h.openMeta(server.deviceList[0]))
        XCTAssertEqual(meta.liveKeyBytes, key); XCTAssertEqual(meta.name, "My iPhone", "the name is kept")
        // it travels only inside the sealed object: the clear device record never shows it
        XCTAssertFalse(String(data: try JSONEncoder().encode(server.deviceList[0]), encoding: .utf8)!.contains(Base64URL.encode(key)))
        XCTAssertNil(Base64URL.decode(server.deviceList[0].metaEnv ?? "").flatMap { $0.range(of: key) })
        // publishing again with nothing changed sends nothing
        let before = server.deviceList[0].metaEnv
        try p.publishLiveKey(key, records: server.deviceList)
        XCTAssertEqual(server.deviceList[0].metaEnv, before)
    }

    func testAKeyMadeBeforeTheNameIsKnownWaitsInsteadOfPublishingAMadeUpName() throws {
        let phone = DeviceIdentity(), vault = VaultWrap.newVaultKey(), server = FakeRelay(clock: FakeClock())
        let p = try session(phone, key: vault, trusting: [], server: server)
        server.deviceList = [record(phone)]          // no sealed metadata of its own yet, and none remembered
        let (files, dir) = tempFiles(); defer { try? FileManager.default.removeItem(at: dir) }
        let key = try p.ensureLiveKey(files: files)
        try p.publishLiveKey(key, records: server.deviceList)
        XCTAssertNil(server.deviceList[0].metaEnv, "nothing published")
        // the name comes from the record once it has one
        server.deviceList[0].metaEnv = try p.sealMeta(DeviceMeta(name: "Mine", model: "iPhone"))
        try p.publishLiveKey(key, records: server.deviceList)
        XCTAssertEqual(p.openMeta(server.deviceList[0])?.name, "Mine"); XCTAssertEqual(p.openMeta(server.deviceList[0])?.liveKeyBytes, key)
    }

    func testANewVaultEpochMakesANewKeyAndAnotherEnrollmentToo() throws {
        let phone = DeviceIdentity(), vault = VaultWrap.newVaultKey()
        let p = try session(phone, key: vault, trusting: [])
        let (files, dir) = tempFiles(); defer { try? FileManager.default.removeItem(at: dir) }
        let k1 = try p.ensureLiveKey(files: files)
        try p.keyring.install(VaultWrap.newVaultKey(), epoch: 2, digest: VaultChain.genesis(relayId: rid.bytes), issuer: phone.deviceId)
        let k2 = try p.ensureLiveKey(files: files)
        XCTAssertNotEqual(k1, k2, "a device that was revoked still has the old vault key and can read the old metadata")
        XCTAssertEqual(files.readKey(), k2)
        XCTAssertEqual(try p.ensureLiveKey(files: files), k2)
        // files left by another enrollment (another device id) are not this device's
        try files.write(key: k2, deviceId: "someoneelsesomeoneelse")
        XCTAssertNotEqual(try p.ensureLiveKey(files: files), k2)
        XCTAssertEqual(files.readDeviceId(), phone.deviceId)
        // a file that went missing is made again
        files.remove()
        XCTAssertNil(files.readKey())
        XCTAssertNoThrow(try p.ensureLiveKey(files: files)); XCTAssertNotNil(files.readKey())
    }

    func testAfterARotationTheMetadataIsNotSealedAgainWithTheOldKeyAndTheNewKeyFollows() throws {
        let phone = DeviceIdentity(), holder = DeviceIdentity(), vault1 = VaultWrap.newVaultKey(), vault2 = VaultWrap.newVaultKey(), server = FakeRelay(clock: FakeClock())
        let p = try session(phone, key: vault1, trusting: [holder], server: server), h = try session(holder, key: vault1, trusting: [phone], server: server, kind: .mac)
        server.deviceList = [record(phone), record(holder, kind: .mac)]
        let (files, dir) = tempFiles(); defer { try? FileManager.default.removeItem(at: dir) }
        try p.rememberMeta(DeviceMeta(name: "My iPhone", model: "iPhone"))
        let old = try p.ensureLiveKey(files: files)
        try p.publishLiveKey(old, records: server.deviceList)
        XCTAssertEqual(h.openMeta(server.deviceList[0])?.liveKeyBytes, old)
        // a device was revoked: the vault rotates, and the phone seals its metadata again before it has made a key for the new epoch
        for s in [p, h] { try s.keyring.install(vault2, epoch: 2, digest: VaultChain.genesis(relayId: rid.bytes), issuer: phone.deviceId) }
        try p.resealAfterRotation(manifest: Optional<DeviceManifest>.none)
        let resealed = try XCTUnwrap(h.openMeta(server.deviceList[0]))
        XCTAssertNil(resealed.liveKey, "a key the old vault key could read is not published under the new epoch")
        XCTAssertEqual(resealed.name, "My iPhone", "the rest of the metadata is kept")
        XCTAssertNil(p.ownMeta?.liveKey)
        // the next round makes the key of the new epoch and publishes it
        let fresh = try p.ensureLiveKey(files: files)
        XCTAssertNotEqual(fresh, old)
        try p.publishLiveKey(fresh, records: server.deviceList)
        XCTAssertEqual(h.openMeta(server.deviceList[0])?.liveKeyBytes, fresh)
        // an old key left in the metadata is dropped even when the epoch marker matches the files' key (the marker alone does not say which key the metadata holds)
        let stale = try session(phone, key: vault2, trusting: [holder], server: server)
        let sfiles = tempFiles(); defer { try? FileManager.default.removeItem(at: sfiles.1) }
        try stale.keyring.install(vault2, epoch: 4, digest: VaultChain.genesis(relayId: rid.bytes), issuer: phone.deviceId)
        _ = try stale.ensureLiveKey(files: sfiles.0)
        try stale.rememberMeta(DeviceMeta(name: "My iPhone", model: "iPhone", liveKey: Base64URL.encode(old)))
        try stale.resealAfterRotation(manifest: Optional<DeviceManifest>.none)
        XCTAssertNil(stale.ownMeta?.liveKey, "the old key is not published again")
        let ok = try session(phone, key: vault2, trusting: [holder], server: server)
        let ofiles = tempFiles(); defer { try? FileManager.default.removeItem(at: ofiles.1) }
        try ok.keyring.install(vault2, epoch: 4, digest: VaultChain.genesis(relayId: rid.bytes), issuer: phone.deviceId)
        let mine = try ok.ensureLiveKey(files: ofiles.0)
        try ok.rememberMeta(DeviceMeta(name: "My iPhone", model: "iPhone", liveKey: Base64URL.encode(mine)))
        try ok.resealAfterRotation(manifest: Optional<DeviceManifest>.none)
        XCTAssertEqual(ok.ownMeta?.liveKeyBytes, mine, "the key made for this epoch stays")
        // a key made for the current epoch before the reseal ran stays
        let q = try session(phone, key: vault2, trusting: [holder], server: server)
        try q.rememberMeta(DeviceMeta(name: "My iPhone", model: "iPhone", liveKey: Base64URL.encode(fresh)))
        try q.keyring.install(vault2, epoch: 3, digest: VaultChain.genesis(relayId: rid.bytes), issuer: phone.deviceId)
        let k3 = try q.ensureLiveKey(files: files)
        try q.rememberMeta(DeviceMeta(name: "My iPhone", model: "iPhone", liveKey: Base64URL.encode(k3)))
        try q.resealAfterRotation(manifest: Optional<DeviceManifest>.none)
        XCTAssertEqual(q.ownMeta?.liveKeyBytes, k3)
    }

    func testLeaveAndRevokeDeleteTheKeyAndTheId() throws {
        let p = try session(DeviceIdentity(), key: VaultWrap.newVaultKey(), trusting: [])
        let (files, dir) = tempFiles(); defer { try? FileManager.default.removeItem(at: dir) }
        let k = try p.ensureLiveKey(files: files)
        p.dropLiveKey(files: files)
        XCTAssertNil(files.readKey()); XCTAssertNil(files.readDeviceId())
        XCTAssertNotEqual(try p.ensureLiveKey(files: files), k, "a new enrollment never reuses the old key")
    }

    func testAKeyIsNeverInAnyErrorOrLogText() throws {
        let p = try session(DeviceIdentity(), key: VaultWrap.newVaultKey(), trusting: [])
        let (files, dir) = tempFiles(); defer { try? FileManager.default.removeItem(at: dir) }
        let key = try p.ensureLiveKey(files: files)
        let text = Base64URL.encode(key)
        // the API the runtime logs a failure of: the error carries the relay's words, never the key
        struct Boom: Error {}
        XCTAssertFalse("\(LogSafe.clean("\(Boom())"))".contains(text))
        XCTAssertFalse(String(describing: DeviceMeta(name: "n", model: "iPhone")).contains(text))
        XCTAssertFalse(LiveStateOpener.diagnose(LiveActivityWire(id: "x", c: "c", s: "update", w: "AAAA"), files: files).contains(text))
    }

    // MARK: what a holder makes of it

    func testAHolderPostsOnePerPhoneEachSealedUnderThatPhonesKey() throws {
        let holder = DeviceIdentity(), a = DeviceIdentity(), b = DeviceIdentity(), vault = VaultWrap.newVaultKey()
        let h = try session(holder, key: vault, trusting: [a, b], kind: .mac)
        let readers = [a.deviceId: try session(a, key: vault, trusting: [holder]), b.deviceId: try session(b, key: vault, trusting: [holder])]
        let ka = LiveSeal.newKey(), kb = LiveSeal.newKey(), now = Date()
        let step = LiveStep(stage: .update, liveId: "live-abc", state: state(at: now))
        let posts = h.makeLivePosts(step, keys: [a.deviceId: ka, b.deviceId: kb], leaseEpoch: 1, now: now)
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(Set(posts.map(\.id)).count, 2, "the relay stores an event id once: each phone needs its own")
        for (id, key) in [(a.deviceId, ka), (b.deviceId, kb)] {
            let post = try XCTUnwrap(posts.first { $0.targets == [id] })
            XCTAssertEqual(post.live, "update"); XCTAssertEqual(post.collapseId, "live-abc")
            let w = try XCTUnwrap(post.liveWidget)
            let ctx = LiveSealContext(target: id, collapseId: "live-abc", stage: "update")
            guard case .success(let opened) = LiveSeal.open(w, key: key, context: ctx, now: now) else { return XCTFail("does not open") }
            XCTAssertEqual(opened.state.rows.first?.failedName, "lint")
            // the other phone's card is not this one's, even with the right activity and stage
            let other = try XCTUnwrap(posts.first { $0.targets != [id] }?.liveWidget)
            if case .success = LiveSeal.open(other, key: key, context: ctx, now: now) { XCTFail("opened another phone's card") }
            // the event the vault key seals (socket and catch-up) is still there and is skipped by the notice readers without a log line
            XCTAssertNil(try readers[id]?.openNotice(id: post.id, envelope: post.eventEnv))
        }
        let readable = try JSONEncoder().encode(posts)
        XCTAssertNil(String(data: readable, encoding: .utf8)!.range(of: "acme"), "nothing in the posts names the row")
    }

    func testAHolderPostsInBatchesOfAtMostFifty() throws {
        let holder = DeviceIdentity(), vault = VaultWrap.newVaultKey(), server = FakeRelay(clock: FakeClock())
        let h = try session(holder, key: vault, trusting: [], server: server, kind: .mac)
        server.devices[holder.deviceId] = FakeRelay.Dev(kind: .mac)
        server.lease.state = "HELD"; server.lease.holder = holder.deviceId; server.lease.epoch = 1; server.lease.expiresAt = server.now + 60_000
        func posts(_ n: Int) throws -> [EventPost] { try (0..<n).map { try h.makeEvent(state(at: Date()), collapseId: "live-a", dedupeKeys: ["k\($0)"], targets: ["t\($0)"], leaseEpoch: 1, live: "update") } }
        _ = try h.postEvents(try posts(120), leaseEpoch: 1)
        XCTAssertEqual(server.postSizes, [50, 50, 20])
        XCTAssertEqual(server.events.count, 120)
        server.postSizes = []
        _ = try h.postEvents(try posts(50), leaseEpoch: 1)
        XCTAssertEqual(server.postSizes, [50], "up to fifty is one post")
        // the lease is gone: the first batch fails and the call throws, so the caller rolls the planner back
        server.postSizes = []; server.lease.holder = nil
        XCTAssertThrowsError(try h.postEvents(try posts(120), leaseEpoch: 1))
        XCTAssertEqual(server.postSizes, [], "nothing reached the relay")
    }

    func testAHolderLeavesOutAPhoneItCannotSealFor() throws {
        let holder = DeviceIdentity(), a = DeviceIdentity()
        let h = try session(holder, key: VaultWrap.newVaultKey(), trusting: [a], kind: .mac)
        let step = LiveStep(stage: .start, liveId: "live-abc", state: state(at: Date()))
        XCTAssertEqual(h.makeLivePosts(step, keys: [a.deviceId: Data(count: 16)], leaseEpoch: 1).count, 0, "a key that is not 32 bytes")
        XCTAssertEqual(h.makeLivePosts(step, keys: [:], leaseEpoch: 1).count, 0)
    }

    func testAPhoneWithoutAKeyInItsMetadataHasNoLiveKey() {
        XCTAssertNil(DeviceMeta(name: "n", model: "iPhone").liveKeyBytes)
        XCTAssertNil(DeviceMeta(name: "n", model: "iPhone", liveKey: String(repeating: "A", count: 42)).liveKeyBytes)
        XCTAssertNil(DeviceMeta(name: "n", model: "iPhone", liveKey: String(repeating: "A", count: 43) + "=").liveKeyBytes)
        XCTAssertNotNil(DeviceMeta(name: "n", model: "iPhone", liveKey: Base64URL.encode(LiveSeal.newKey())).liveKeyBytes)
        // an older build reads the metadata without the field and a newer one reads an older metadata
        let old = Data(#"{"name":"n","model":"iPhone"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(DeviceMeta.self, from: old), DeviceMeta(name: "n", model: "iPhone"))
        let enc = try! JSONEncoder().encode(DeviceMeta(name: "n", model: "iPhone"))
        XCTAssertFalse(String(data: enc, encoding: .utf8)!.contains("liveKey"))
    }

    // MARK: the phone model

    private final class NullEngine: HolderEngine {
        func round(now: Date, inputs: RoundInputs, warmStart: EngineState?) async throws -> PhoneRound { throw CancellationError() }
        func exportState() async -> EngineState? { nil }
        func reset() {}
    }

    func testTheModelWritesTheKeyAtEnrollmentSealsItsOwnCardAndDropsItOnLeave() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wb-phone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MemoryKeyStore()
        let model = PhoneModel(paths: .init(container: dir), defaults: UserDefaults(suiteName: "wb-test-\(UUID().uuidString)")!, store: store, engine: NullEngine())
        XCTAssertNil(model.sealLive(state(at: Date()), stage: .start), "not enrolled: no key, no card")
        let identity = try store.identity()
        let keyring = VaultKeyring(store: store); try keyring.install(VaultWrap.newVaultKey(), epoch: 1)
        let config = RelayConfig(relayURL: "https://relay.example.invalid", relayId: Base32.encode(Data(count: 16)), deviceId: identity.deviceId, kind: .ios, role: .owner)
        try model.openForTesting(EnrolledDevice(config: config, identity: identity, keyring: keyring, trustSeeds: [identity.deviceId: .owner]))
        XCTAssertNotNil(model.liveFiles.readKey()); XCTAssertEqual(model.liveFiles.readDeviceId(), identity.deviceId)
        let now = Date()
        let wire = try XCTUnwrap(model.sealLive(state(at: now), stage: .start))
        XCTAssertEqual(model.openLive(wire)?.rows.first?.rowId, "acme/api#219")
        model.recordLive(wire, activityId: "a1")
        XCTAssertNotNil(model.liveLedger.load("a1"))
        // the key file is in the container the widget reads, and is no bigger than a key
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("live/live-key.bin").path)
        XCTAssertEqual(attrs[.size] as? Int, 32)
    }

    // MARK: skipped where notices are read

    func testALiveStateIsSkippedSilentlyWhereNoticesAreRead() throws {
        let s = try session(DeviceIdentity(), key: VaultWrap.newVaultKey(), trusting: [])
        let post = try s.makeEvent(state(at: Date()), collapseId: "live-x", dedupeKeys: ["x"], targets: [s.deviceId], leaseEpoch: 0)
        XCTAssertNil(try s.openNotice(id: post.id, envelope: post.eventEnv), "a live body is not a notification: nil, no error")
    }

    func testANoticeIsStillOpenedAsANotice() throws {
        let s = try session(DeviceIdentity(), key: VaultWrap.newVaultKey(), trusting: [])
        let e = NoticeEvent(id: "n1", kind: .summary, rowKey: nil, passCount: 1, failCount: 0)
        let post = try s.makeEvent(e, collapseId: "n1", dedupeKeys: ["n1"], targets: [s.deviceId], leaseEpoch: 1)
        XCTAssertEqual(try s.openNotice(id: post.id, envelope: post.eventEnv)?.event.passCount, 1)
    }

    // MARK: the push stays inside what APNs takes

    /// The push-to-start payload is the biggest one (it carries the attributes and an alert on top of `content-state`), built like relay/src/core/apns.ts.
    private func startPayloadBytes(_ post: EventPost, stage: String) throws -> Int {
        let payload: [String: Any] = ["aps": ["timestamp": 1_800_000_000, "event": stage, "content-state": ["v": 2, "id": post.id, "c": post.collapseId, "s": stage, "w": post.liveWidget ?? ""],
                                              "stale-date": 1_800_028_800, "attributes-type": "WaitBoardActivityAttributes", "attributes": [String: String](),
                                              "alert": ["title": "WaitBoard", "body": "CI update"]]]
        return try JSONSerialization.data(withJSONObject: payload).count
    }

    /// Random text does not compress; `cjk` picks the script (CJK is 3 bytes a character, so it is the biggest in JSON).
    private struct Rng: RandomNumberGenerator { var x: UInt64 = 0x9E3779B97F4A7C15
        mutating func next() -> UInt64 { x &+= 0x9E3779B97F4A7C15; var z = x; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) } }
    private func noise(_ n: Int, cjk: Bool, _ g: inout Rng) -> String {
        String(String.UnicodeScalarView((0..<n).compactMap { _ in
            cjk ? Unicode.Scalar(UInt32.random(in: 0x4E00...0x9FA5, using: &g)) : Array("abcdefghijklmnopqrstuvwxyz0123456789".unicodeScalars).randomElement(using: &g)
        }))
    }

    func testAFullCardOfFourWorstCaseRowsSealsBelowTheAPNsLimit() throws {
        let holder = DeviceIdentity(), target = DeviceIdentity()
        let h = try session(holder, key: VaultWrap.newVaultKey(), trusting: [target], kind: .mac)
        let key = LiveSeal.newKey()
        for (name, cjk) in [("ascii", false), ("cjk", true)] {
            var g = Rng()
            // four queued CIs whose every text is far over its limit and every optional number is there, so each row is as big as a row gets
            let rows = (0..<4).map { n -> CIRow in
                let check = CheckRow(name: noise(200, cjk: cjk, &g), status: .queue, timeText: "", url: nil)
                var r = CIRow(id: noise(300, cjk: cjk, &g), sha: "abc", title: noise(80, cjk: cjk, &g) + " · #" + noise(80, cjk: cjk, &g), subtitle: "", elapsedText: "", statusText: "", rowStatus: "", tone: .queue,
                              segments: [.queue], sessionText: "", checks: [check], etaText: nil, prURL: "https://github.com/acme/" + noise(60, cjk: false, &g) + "/pull/\(n)", runURL: nil,
                              stale: false, notifyOn: true, failureKey: nil, elapsedSort: 0)
                r.runnerLabel = "ARM64"; r.waitedSeconds = 600_000
                return r
            }
            var board = BoardState(updatedAt: Date()); board.ci = rows
            let first = try XCTUnwrap(LiveSummary.advance(prev: nil, board: board, now: Date())).state
            // finished rows carry the failed name and the finish time: make two of them failed so that field is at its largest as well
            var done = first; for i in 0..<2 { done.rows[i].phase = .failed; done.rows[i].failedName = LiveSummary.cut(noise(200, cjk: cjk, &g), 24); done.rows[i].failedCount = 99; done.rows[i].finishedAt = Date() }
            for (label, st) in [("queued", first), ("with failures", done)] {
                XCTAssertEqual(st.rows.count, LiveSummary.maxRows)
                let step = LiveStep(stage: .start, liveId: "live-" + String(repeating: "z", count: 59), state: st)
                let post = try XCTUnwrap(h.makeLivePosts(step, keys: [target.deviceId: key], leaseEpoch: 1).first)
                let bytes = try startPayloadBytes(post, stage: "start")
                print("APNS-PAYLOAD-BYTES \(name) \(label) 4 rows: \(bytes) (w: \(post.liveWidget?.count ?? 0) chars)")
                XCTAssertLessThan(bytes, 4096, "\(name) \(label): the relay drops a payload over 4 KB")
                XCTAssertLessThanOrEqual(post.liveWidget?.count ?? .max, LiveSeal.maxWireChars)
                guard case .success = LiveSeal.open(post.liveWidget ?? "", key: key, context: LiveSealContext(target: target.deviceId, collapseId: post.collapseId, stage: "start"), now: Date()) else { return XCTFail("\(name) \(label): does not open") }
            }
        }
    }
}

private extension RelaySession {
    /// The same step for every phone that has a key (what a holder sends when every target has been sent the start).
    func makeLivePosts(_ step: LiveStep, keys: [String: Data], leaseEpoch: UInt64, now: Date = Date()) -> [EventPost] {
        makeLivePosts(keys.keys.map { LiveDelivery(target: $0, step: step) }, keys: keys, leaseEpoch: leaseEpoch, now: now)
    }
}
