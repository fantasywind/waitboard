#if os(macOS)
import XCTest
import Foundation
#if canImport(SQLite3)
import SQLite3
#endif
@testable import WaitBoardCore
@testable import WaitBoardRelay
@testable import WaitBoardAgentRelay

/// A Mac that ran WaitBoard 0.5.0 in relay mode (identity in the Keychain, relay.json, an old history.sqlite) meets the agent of 0.8.0: the app's coordinator moves the
/// identity and the agent takes the relay. The "Keychain" is a memory store and everything else lives in a temporary directory; nothing real is touched.
final class MigrationFrom050Tests: XCTestCase {
    private var dir = ""
    private var savedDataDir: String?

    override func setUp() {
        dir = NSTemporaryDirectory() + "wb-050-" + String(UUID().uuidString.prefix(8))
        try? FileManager.default.createDirectory(atPath: dir + "/agent", withIntermediateDirectories: true)
        savedDataDir = ProcessInfo.processInfo.environment["WB_DATA_DIR"]
        setenv("WB_DATA_DIR", dir, 1)
    }

    override func tearDown() {
        UserDefaults(suiteName: Defaults.appDomain + "." + Defaults.isolation())?.removePersistentDomain(forName: Defaults.appDomain + "." + Defaults.isolation())
        if let s = savedDataDir { setenv("WB_DATA_DIR", s, 1) } else { unsetenv("WB_DATA_DIR") }
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// The schema of 0.5.0: none of the columns added later, and one notification de-duplication key the new code must still honour.
    private func writeOldHistory() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir + "/history.sqlite", &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE job_samples(job_id INTEGER PRIMARY KEY, repo TEXT, labels TEXT, workflow TEXT, queued_at REAL, started_at REAL, completed_at REAL, seen_at REAL);
        CREATE TABLE run_samples(run_id INTEGER PRIMARY KEY, repo TEXT, workflow TEXT, duration REAL, success INTEGER, seen_at REAL);
        CREATE TABLE notified(key TEXT PRIMARY KEY, at REAL);
        CREATE TABLE usage_events(ts REAL, kind TEXT, points INTEGER);
        INSERT INTO notified VALUES('ci-failed:acme/widget:42', 1700000000);
        INSERT INTO run_samples VALUES(1, 'acme/widget', 'ci', 120.0, 1, 1700000000);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func enrollInFakeKeychain() throws -> (store: MemoryKeyStore, deviceId: String) {
        let store = MemoryKeyStore()
        let id = try store.identity()
        let rid = try XCTUnwrap(RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16))))
        try VaultKeyring(store: store).install(VaultWrap.newVaultKey(), epoch: 2, digest: VaultChain.genesis(relayId: rid.bytes), issuer: id.deviceId)
        try store.write("config", JSONEncoder().encode(RelayConfig(relayURL: "http://127.0.0.1:9", relayId: rid.text, deviceId: id.deviceId, kind: .mac, role: .owner)))
        return (store, id.deviceId)
    }

    private final class ProcessAlive { var value = true }

    private final class AppSide: LocalRelay {
        let supportDir: String
        var lock: AgentLock?
        var starts = 0
        init(_ d: String) { supportDir = d }
        var isRunning: Bool { lock != nil }
        func startLocal() -> LocalStart { if lock != nil { return .started }; guard let l = AgentLock.tryAcquireRelayOwner(supportDir: supportDir) else { return .lockedElsewhere }; lock = l; starts += 1; return .started }
        func stopLocal() { lock?.release(); lock = nil }
        func installModelActions() {}
    }

    private final class RemoteSide: RemoteRelayControl {
        var running = false
        func start(noticesAfter: Int?) { running = true }
        func stop() { running = false }
        func setViewing(_ on: Bool) {}
    }

    private func spin(_ seconds: TimeInterval, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    func testTheRelayOf050MovesToTheAgentAndTheAppBecomesItsUI() throws {
        // 0.5.0 state on disk
        try writeOldHistory()
        let (keychain, deviceId) = try enrollInFakeKeychain()
        try Data("{\"mode\":\"relay\",\"device\":\"\(deviceId)\",\"relay\":\"http://127.0.0.1:9\",\"state\":\"standby\",\"leaseEpoch\":3,\"degraded\":false}".utf8)
            .write(to: URL(fileURLWithPath: RelayPaths.relayJSON(supportDir: dir)))

        // the agent starts first (launchd): it sees an enrollment it cannot read and polls nothing
        let agentKeychain = MemoryKeyStore()     // the agent's own Keychain items, in memory
        let identity = AgentIdentityStore(keychain: agentKeychain, identityPath: RelayPaths.identity(supportDir: dir), log: { _ in })
        let runner = MacHostRunner(MacHostConfig(agentDir: dir + "/agent", supportDir: dir, githubAPI: "http://127.0.0.1:9", identity: identity, log: { _ in }))
        let evaluated = expectation(description: "first look")
        DispatchQueue.global().async { runner.evaluate(); evaluated.fulfill() }
        wait(for: [evaluated], timeout: 20)
        XCTAssertEqual(runner.state, .unmigrated)
        XCTAssertFalse(runner.isPollingStandalone)

        // the 0.8.0 app starts and finds the agent
        let app = AppSide(dir), remote = RemoteSide()
        let processAlive = ProcessAlive()      // a dead agent process answers nothing: its socket is gone
        let coordinator = RelayCoordinator(
            local: app, remote: remote,
            probe: { processAlive.value ? runner.controlService.handle(RelayControlRequest(op: "hello")) : nil },
            adopt: { runner.controlService.handle(RelayControlRequest(op: "adopt")) },
            keychain: { keychain }, identityPath: RelayPaths.identity(supportDir: dir), pause: { _ in Thread.sleep(forTimeInterval: 0.05) })
        let handedOver = expectation(description: "hand over")
        DispatchQueue.global().async { coordinator.tick(); handedOver.fulfill() }       // the agent starts the relay on the main queue: keep the main thread free
        wait(for: [handedOver], timeout: 30)

        XCTAssertEqual(coordinator.mode, .remote)
        XCTAssertTrue(remote.running)
        XCTAssertFalse(app.isRunning, "the app does not hold the relay any more")
        XCTAssertEqual(runner.state, .owner)
        XCTAssertTrue(AgentLock.isRelayOwned(supportDir: dir))
        XCTAssertEqual(try keychain.names(), [], "the Keychain copy is gone")

        // the agent moved the hand-over file into its own Keychain item and runs the same identity from there; no plaintext copy is left
        XCTAssertFalse(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir)))
        let restored = try XCTUnwrap(try Enrollment.restore(store: agentKeychain))
        XCTAssertEqual(restored.identity.deviceId, deviceId)
        XCTAssertEqual(restored.keyring.epoch, 2)
        let reply = answer(runner, RelayControlRequest(op: "model"))
        XCTAssertEqual(reply.model?.configured, true)

        // relay.json is rewritten by its new owner; the old history opens with the new schema and keeps what it had
        spin(10) { (try? String(contentsOfFile: RelayPaths.relayJSON(supportDir: self.dir)))?.contains("\"owner\":\"agent\"") == true }
        XCTAssertTrue((try String(contentsOfFile: RelayPaths.relayJSON(supportDir: dir))).contains("\"owner\":\"agent\""))
        let history = History(path: dir + "/history.sqlite")
        XCTAssertTrue(history.wasNotified("ci-failed:acme/widget:42"), "the notification record of 0.5.0 survived")
        XCTAssertTrue(history.columns(of: "job_samples").contains("runner_name"), "the schema was brought up to date on open")

        // the agent dies: the kernel frees the lock and the app takes the lock back. It cannot read the identity (it lives in the agent's Keychain item and no file is left),
        // which is the price of the agent-owned item: see docs/design/relay-in-agent.md 4 for what the app does about it
        shutdown(runner)
        processAlive.value = false
        XCTAssertFalse(AgentLock.isRelayOwned(supportDir: dir))
        let fellBack = expectation(description: "fall back")
        DispatchQueue.global().async { for _ in 0..<4 { coordinator.tick() }; fellBack.fulfill() }
        wait(for: [fellBack], timeout: 20)
        XCTAssertEqual(coordinator.mode, .local)
        XCTAssertTrue(app.isRunning)
        XCTAssertEqual(try keychain.names(), [], "still nothing in the app's Keychain")
        XCTAssertFalse(RelayKeyStoreChoice.fileHoldsEnrollment(identityPath: RelayPaths.identity(supportDir: dir)), "no file for the app to open")
        XCTAssertTrue(try agentKeychain.names().contains("config"), "the identity stays in the agent's item")
    }

    private func answer(_ r: MacHostRunner, _ q: RelayControlRequest) -> RelayControlReply {
        var out: RelayControlReply?
        let done = expectation(description: "answer")
        DispatchQueue.global().async { out = r.controlService.handle(q); done.fulfill() }
        wait(for: [done], timeout: 20)
        return out ?? RelayControlReply(ok: false)
    }

    private func shutdown(_ r: MacHostRunner) {
        let done = expectation(description: "stop")
        DispatchQueue.global().async { r.stopForTests(); done.fulfill() }
        wait(for: [done], timeout: 20)
    }
}
#endif
