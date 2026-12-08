// The phone model keeps exactly one runtime and one socket: opening the relay again retires the previous one (no duplicate lease clients, no duplicate requests).
import XCTest
import WaitBoardCore
@testable import WaitBoardRelay
@testable import WaitBoardPhone

final class PhoneModelRuntimeTests: XCTestCase {
    private final class NullEngine: HolderEngine {
        func round(now: Date, inputs: RoundInputs, warmStart: EngineState?) async throws -> PhoneRound { throw CancellationError() }
        func exportState() async -> EngineState? { nil }
        func reset() {}
    }

    private func enrolled(_ store: KeyStore) throws -> EnrolledDevice {
        let identity = try store.identity()
        let keyring = VaultKeyring(store: store)
        try keyring.install(VaultWrap.newVaultKey(), epoch: 1)
        let config = RelayConfig(relayURL: "https://relay.example.invalid", relayId: Base32.encode(Data(count: 16)), deviceId: identity.deviceId, kind: .ios, role: .owner)
        return EnrolledDevice(config: config, identity: identity, keyring: keyring, trustSeeds: [identity.deviceId: .owner])
    }

    func testOpeningTwiceLeavesOneLiveRuntime() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wb-phone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MemoryKeyStore()
        let model = PhoneModel(paths: .init(container: dir), defaults: UserDefaults(suiteName: "wb-test-\(UUID().uuidString)")!, store: store, engine: NullEngine())
        try model.openForTesting(try enrolled(store))
        let first = try XCTUnwrap(model.runtimeForTesting)
        XCTAssertNotEqual(first.status.state, .standalone, "the first runtime is running")
        try model.openForTesting(try enrolled(store))
        let second = try XCTUnwrap(model.runtimeForTesting)
        XCTAssertFalse(first === second)
        XCTAssertEqual(first.status.state, .standalone, "the replaced runtime is stopped")
        XCTAssertNotEqual(second.status.state, .standalone)
    }

    func testStartTwiceDoesNotStackTimers() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wb-phone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = PhoneModel(paths: .init(container: dir), defaults: UserDefaults(suiteName: "wb-test-\(UUID().uuidString)")!, store: MemoryKeyStore(), engine: NullEngine())
        model.start(); model.start()
        XCTAssertEqual(model.tickTimersForTesting, 1)
    }
}
