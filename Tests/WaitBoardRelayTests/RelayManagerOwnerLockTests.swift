#if canImport(Darwin)
import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardRelay

private final class QuietSensors: RelaySensing {
    var viewing = false
    var githubState: GitHubState = .ok
    var userAllowsPolling = true
    var onChange: () -> Void = {}
    func start() {}
    func conditions() -> DeviceConditions { DeviceConditions() }
}

/// `RelayManager.startLocal()` against the real `relay-owner.lock` on a temporary directory (no Keychain, no network, an isolated defaults domain).
final class RelayManagerOwnerLockTests: XCTestCase {
    private var dir = ""
    private var savedDataDir: String?

    override func setUp() {
        dir = NSTemporaryDirectory() + "wb-mgr-" + String(UUID().uuidString.prefix(8))
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        savedDataDir = ProcessInfo.processInfo.environment["WB_DATA_DIR"]
        setenv("WB_DATA_DIR", dir, 1)
    }

    override func tearDown() {
        UserDefaults(suiteName: Defaults.appDomain + "." + Defaults.isolation())?.removePersistentDomain(forName: Defaults.appDomain + "." + Defaults.isolation())
        if let s = savedDataDir { setenv("WB_DATA_DIR", s, 1) } else { unsetenv("WB_DATA_DIR") }
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func manager(opened: @escaping () -> Void) -> RelayManager {
        let m = RelayManager(sensors: QuietSensors(), makeKeyStore: { opened(); return MemoryKeyStore() }, hostName: { "test" })
        m.supportDir = dir
        return m
    }

    /// Whoever else holds the lock is the owner: this process must not open the identity or start a runtime, whatever is in the store.
    func testAManagerNeverOpensTheIdentityWhileAnotherProcessOwnsTheRelay() throws {
        let other = try XCTUnwrap(AgentLock.tryAcquireRelayOwner(supportDir: dir))
        var storeOpened = 0
        let m = manager { storeOpened += 1 }
        XCTAssertEqual(m.startLocal(), .lockedElsewhere)
        XCTAssertNil(m.runtime)
        XCTAssertEqual(storeOpened, 0, "the key store was opened without the owner lock")
        XCTAssertFalse(m.isRunning)
        XCTAssertNil(RelayOwnerInfo.read(supportDir: dir), "a process that is not the owner does not claim to be")

        // once the other owner lets go, the same manager takes over
        other.release()
        XCTAssertEqual(m.startLocal(), .notEnrolled)
        XCTAssertEqual(storeOpened, 1)
        XCTAssertTrue(m.isRunning)
        XCTAssertTrue(AgentLock.isRelayOwned(supportDir: dir))
        m.stopLocal()
        XCTAssertFalse(AgentLock.isRelayOwned(supportDir: dir))
    }

    /// The page (and `--relay-setup`) may call `setUp` before the coordinator has opened the key store: that is an error the user sees, never a silent return.
    func testSetUpAndJoinBeforeTheStoreIsOpenReportAnError() {
        let m = manager { }
        m.installModelActions()
        XCTAssertFalse(m.isReadyToEnroll)
        m.model.setUp("http://127.0.0.1:9", "secret", "test")
        XCTAssertNotNil(m.model.error, "setUp returned without a word")
        XCTAssertFalse(m.model.busy)
        XCTAssertFalse(m.model.configured)
        m.model.error = nil
        m.model.join("waitboard://pair?x=1", "test")
        XCTAssertNotNil(m.model.error, "join returned without a word")
        XCTAssertFalse(m.model.busy)

        XCTAssertEqual(m.startLocal(), .notEnrolled)
        XCTAssertTrue(m.isReadyToEnroll)
        m.stopLocal()
        XCTAssertFalse(m.isReadyToEnroll)
    }
}
#endif
