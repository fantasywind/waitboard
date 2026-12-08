import XCTest
import Foundation
import Crypto
@testable import WaitBoardCore
@testable import WaitBoardRelay

/// After a rotation nothing sealed under the epoch before can be read (no old keys are kept), so every device seals its metadata and manifest again, an owner
/// seals the shared preferences again, and a manifest that is still on its way does not make its sessions vanish meanwhile.
final class ResealAfterRotationTests: XCTestCase {
    private let rid = RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16)))!
    struct Prefs: Codable, Equatable { var n: Int }

    private struct Pair { var a: RelaySession, b: RelaySession; var ids: (a: DeviceIdentity, b: DeviceIdentity); var server: FakeRelay; var key1: Data }
    private func pair(roleB: DeviceRole = .owner) throws -> Pair {
        let ia = DeviceIdentity(), ib = DeviceIdentity(), server = FakeRelay(clock: FakeClock()), key1 = VaultWrap.newVaultKey()
        server.deviceList = [ia, ib].map { DeviceRecord(deviceId: $0.deviceId, kind: .mac, role: .owner, signPub: Base64URL.encode($0.signPub), kxPub: Base64URL.encode($0.kxPub)) }
        func make(_ id: DeviceIdentity, role: DeviceRole, peer: DeviceIdentity, peerRole: DeviceRole) throws -> RelaySession {
            let ring = VaultKeyring(); try ring.install(key1, epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes))
            return try RelaySession(config: RelayConfig(relayURL: "https://r", relayId: rid.text, deviceId: id.deviceId, kind: .mac, role: role), identity: id, keyring: ring,
                                    api: server.api(for: id.deviceId), trustedSeeds: [peer.deviceId: peerRole], store: MemoryKeyStore())
        }
        return Pair(a: try make(ia, role: .owner, peer: ib, peerRole: roleB), b: try make(ib, role: roleB, peer: ia, peerRole: .owner), ids: (ia, ib), server: server, key1: key1)
    }
    private func name(of s: RelaySession, _ id: DeviceIdentity, _ server: FakeRelay) -> String? {
        server.deviceList.first { $0.deviceId == id.deviceId }.flatMap(s.openMeta)?.name
    }
    /// What a rotation does to a device that follows it: the new key replaces the old one.
    private func rotate(_ sessions: [RelaySession], to epoch: UInt32, key: Data) throws {
        for s in sessions { try s.keyring.install(key, epoch: epoch, digest: Data(repeating: UInt8(epoch), count: 32), issuer: sessions[0].deviceId) }
    }

    func testDeviceNamesAndManifestsAreSealedAgainAfterARotationAndShowAgain() throws {
        let p = try pair()
        for (s, n) in [(p.a, "Mac A"), (p.b, "Mac B")] { try s.rememberMeta(DeviceMeta(name: n, model: "Mac")); try s.api.putMeta(s.sealMeta(DeviceMeta(name: n, model: "Mac"))); try s.markPublished() }
        let m1 = DeviceManifest(sessions: nil, prefs: DevicePrefs(), publishedAt: Date())
        try p.b.publishManifest(m1)
        XCTAssertEqual(name(of: p.a, p.ids.b, p.server), "Mac B")
        XCTAssertEqual(try p.a.fetchManifests(DeviceManifest.self).keys.sorted(), [p.ids.b.deviceId])

        try rotate([p.a, p.b], to: 2, key: VaultWrap.newVaultKey())
        XCTAssertNil(name(of: p.a, p.ids.b, p.server), "sealed under the epoch before: not readable")
        XCTAssertTrue(try p.a.fetchManifests(DeviceManifest.self).isEmpty)
        XCTAssertNotEqual(p.a.keyring.epoch, p.a.publishedEpoch)

        // each device seals its own again
        let m2 = DeviceManifest(sessions: nil, prefs: DevicePrefs(), publishedAt: Date().addingTimeInterval(1))
        try p.b.resealAfterRotation(manifest: m2)
        try p.a.resealAfterRotation(manifest: DeviceManifest(sessions: nil, prefs: DevicePrefs(), publishedAt: Date()))
        XCTAssertEqual(name(of: p.a, p.ids.b, p.server), "Mac B")
        XCTAssertEqual(name(of: p.b, p.ids.a, p.server), "Mac A")
        XCTAssertEqual(try p.a.fetchManifests(DeviceManifest.self).keys.sorted(), [p.ids.a.deviceId, p.ids.b.deviceId].sorted())
        XCTAssertEqual(p.a.publishedEpoch, 2)
        // and once is enough for an epoch
        p.server.deviceList = p.server.deviceList.map { var d = $0; d.metaEnv = nil; return d }
        try p.a.resealAfterRotation(manifest: m2)
        XCTAssertNil(p.server.deviceList.first { $0.deviceId == p.ids.a.deviceId }?.metaEnv)
    }

    func testAFailedResealIsRetriedAndTheEpochIsNotMarkedUntilItWentThrough() throws {
        let p = try pair()
        try p.a.rememberMeta(DeviceMeta(name: "Mac A", model: "Mac"))
        try rotate([p.a], to: 2, key: VaultWrap.newVaultKey())
        p.server.deviceList = []                                               // the relay has no record of it: putMeta fails
        XCTAssertThrowsError(try p.a.resealAfterRotation(manifest: Optional<DeviceManifest>.none))
        XCTAssertEqual(p.a.publishedEpoch, 0)
    }

    func testTheOwnersSharedPrefsSurviveARotationAndTheLosingOwnerStaysQuiet() throws {
        let p = try pair()
        // owner B sealed the preferences under epoch 1
        let env = try p.b.seal(Prefs(n: 7), type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)
        p.server.prefs = (3, Base64URL.encode(env))
        // both owners read them while they still can, then the key changes
        p.a.carrySharedPrefs(); p.b.carrySharedPrefs()
        try rotate([p.a, p.b], to: 2, key: VaultWrap.newVaultKey())
        XCTAssertNil(p.a.openSharedPrefs(Prefs.self, try XCTUnwrap(Base64URL.decode(try XCTUnwrap(p.server.prefs).env))), "unreadable until sealed again")
        try p.a.resealAfterRotation(manifest: Optional<DeviceManifest>.none)
        XCTAssertEqual(p.server.prefs?.version, 4)
        let after = try XCTUnwrap(Base64URL.decode(try XCTUnwrap(p.server.prefs).env))
        XCTAssertEqual(p.b.openSharedPrefs(Prefs.self, after), Prefs(n: 7))
        // B was second: its write sees the new version and is dropped without an error
        XCTAssertNoThrow(try p.b.resealAfterRotation(manifest: Optional<DeviceManifest>.none))
        XCTAssertEqual(p.server.prefs?.version, 4)
    }

    func testAnAgentDoesNotSealPrefsAndPrefsFromANonOwnerAreNotCarried() throws {
        let p = try pair(roleB: .agent)
        // sealed by the agent (not an owner): never carried, never sealed again by an owner
        let env = try p.b.seal(Prefs(n: 1), type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)
        p.server.prefs = (1, Base64URL.encode(env))
        p.a.carrySharedPrefs(); p.b.carrySharedPrefs()
        try rotate([p.a, p.b], to: 2, key: VaultWrap.newVaultKey())
        try p.a.resealAfterRotation(manifest: Optional<DeviceManifest>.none)
        try p.b.resealAfterRotation(manifest: Optional<DeviceManifest>.none)
        XCTAssertEqual(p.server.prefs?.version, 1)
    }

    func testAManifestThatIsStillOnItsWayIsKeptForATrustedDeviceAndReplacedWhenItArrives() {
        let now = Date()
        func manifest(_ at: TimeInterval, tz: String = "UTC") -> DeviceManifest { DeviceManifest(sessions: nil, prefs: DevicePrefs(), timeZone: tz, publishedAt: now.addingTimeInterval(at)) }
        var cache = ManifestCache()
        cache.merge(["a": manifest(-30), "b": manifest(-30), "c": manifest(-30), "d": manifest(-8 * 86400)], trusted: ["a", "b", "c", "d"], now: now)
        XCTAssertEqual(Set(cache.items.keys), ["a", "b", "c", "d"])
        // after the rotation: only `a` has published again; `b` is still on its way, `c` is no longer trusted, `d` is older than a week
        cache.merge(["a": manifest(-1, tz: "Asia/Taipei")], trusted: ["a", "b", "d"], now: now)
        XCTAssertEqual(Set(cache.items.keys), ["a", "b"], "no gap for b, nothing kept for c or d")
        XCTAssertEqual(cache.items["a"]?.timeZone, "Asia/Taipei", "the new one replaces the old")
        // b publishes
        cache.merge(["a": manifest(-1), "b": manifest(0, tz: "Europe/Paris")], trusted: ["a", "b"], now: now)
        XCTAssertEqual(cache.items["b"]?.timeZone, "Europe/Paris")
    }
}
