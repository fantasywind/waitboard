#if os(macOS)
import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardRelay
@testable import WaitBoardAgentRelay

/// The agent's state machine against a temporary support directory: no real GitHub, relay, Keychain, launchd or user data. The relay URL is a loopback port nothing listens on.
final class MacHostRunnerTests: XCTestCase {
    private var dir = ""
    private var logLines: [String] = []
    private var savedDataDir: String?
    /// The agent's Keychain items, in memory: these tests never reach a real Keychain.
    private var keychain = DownableKeyStore()

    override func setUp() {
        keychain = DownableKeyStore()
        dir = NSTemporaryDirectory() + "wb-agent-" + String(UUID().uuidString.prefix(8))
        try? FileManager.default.createDirectory(atPath: dir + "/agent", withIntermediateDirectories: true)
        savedDataDir = ProcessInfo.processInfo.environment["WB_DATA_DIR"]
        setenv("WB_DATA_DIR", dir, 1)      // every file and the defaults suite follow it
        setenv("WB_TEST", "1", 1)
    }

    override func tearDown() {
        UserDefaults(suiteName: Defaults.appDomain + "." + Defaults.isolation())?.removePersistentDomain(forName: Defaults.appDomain + "." + Defaults.isolation())
        if let s = savedDataDir { setenv("WB_DATA_DIR", s, 1) } else { unsetenv("WB_DATA_DIR") }
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func runner(noRelay: Bool = false) -> MacHostRunner {
        let identity = AgentIdentityStore(keychain: keychain, identityPath: RelayPaths.identity(supportDir: dir), log: { [unowned self] in logLines.append($0) })
        return MacHostRunner(MacHostConfig(agentDir: dir + "/agent", supportDir: dir, githubAPI: "http://127.0.0.1:9", noRelay: noRelay, identity: identity, log: { [unowned self] in logLines.append($0) }))
    }

    /// `evaluate` starts the relay on the main queue, so the tests drive it from a background queue while the main thread keeps running.
    private func evaluate(_ r: MacHostRunner) {
        let done = expectation(description: "evaluate")
        DispatchQueue.global().async { r.evaluate(); done.fulfill() }
        wait(for: [done], timeout: 20)
    }

    /// An enrollment as the app's hand over leaves it, written straight into the identity file (the agent moves it into its Keychain item).
    private func writeIdentityFile() throws {
        let store = try RelayKeyStoreChoice.fileStore(identityPath: RelayPaths.identity(supportDir: dir))
        let id = try store.identity()
        let rid = try XCTUnwrap(RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16))))
        try VaultKeyring(store: store).install(VaultWrap.newVaultKey(), epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes), issuer: id.deviceId)
        try store.write("config", JSONEncoder().encode(RelayConfig(relayURL: "http://127.0.0.1:9", relayId: rid.text, deviceId: id.deviceId, kind: .mac, role: .owner)))
    }

    func testWithNothingEnrolledTheAgentPollsAloneAsBefore() {
        let r = runner()
        evaluate(r)
        XCTAssertEqual(r.state, .standalone)
        XCTAssertTrue(r.isPollingStandalone)
        XCTAssertFalse(r.runsRelay)
        XCTAssertFalse(AgentLock.isRelayOwned(supportDir: dir))
    }

    func testAnEnrollmentThatLivesInTheKeychainMakesTheAgentWaitInsteadOfPollingBesideTheApp() throws {
        try Data("{\"mode\":\"relay\",\"owner\":\"app\"}".utf8).write(to: URL(fileURLWithPath: RelayPaths.relayJSON(supportDir: dir)))
        let r = runner()
        evaluate(r)
        XCTAssertEqual(r.state, .unmigrated)
        XCTAssertFalse(r.isPollingStandalone, "two pollers would burn the shared GitHub quota")
        XCTAssertFalse(r.runsRelay)
        XCTAssertEqual(r.controlService.handle(RelayControlRequest(op: "hello")).state, .unmigrated)
        XCTAssertFalse(r.controlService.handle(RelayControlRequest(op: "model")).ok)
    }

    /// A `relay.json` left behind by a crashed or quit app must not freeze the agent in `unmigrated`: nobody polls then, and the board stands still.
    func testALeftoverRelayJSONDoesNotKeepTheAgentIdle() throws {
        let path = RelayPaths.relayJSON(supportDir: dir)
        try Data("{\"mode\":\"relay\",\"owner\":\"app\"}".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: path)
        let r = runner()
        evaluate(r)
        XCTAssertEqual(r.state, .standalone)
        XCTAssertTrue(r.isPollingStandalone)
    }

    func testNoRelayForcesTheSingleMacPoller() throws {
        try writeIdentityFile()
        let r = runner(noRelay: true)
        evaluate(r)
        XCTAssertEqual(r.state, .standalone)
        XCTAssertTrue(r.isPollingStandalone)
        XCTAssertFalse(AgentLock.isRelayOwned(supportDir: dir))
    }

    func testWhileTheAppOwnsTheRelayTheAgentWaitsAndNeverTakesIt() throws {
        try writeIdentityFile()
        let appLock = try XCTUnwrap(AgentLock.tryAcquireRelayOwner(supportDir: dir))
        let r = runner()
        evaluate(r)
        XCTAssertEqual(r.state, .waiting)
        XCTAssertFalse(r.runsRelay)
        evaluate(r)
        XCTAssertEqual(r.state, .waiting, "asked again, still not the owner")
        // the app lets go; the agent's next look takes the relay
        appLock.release()
        evaluate(r)
        XCTAssertEqual(r.state, .owner)
        XCTAssertTrue(r.runsRelay)
        XCTAssertNil(AgentLock.tryAcquireRelayOwner(supportDir: dir), "the owner lock is held by the agent")
        shutdown(r)
    }

    func testTheAgentRunsTheRelayFromTheIdentityFileAndAnswersThePage() throws {
        try writeIdentityFile()
        let r = runner()
        evaluate(r)
        XCTAssertEqual(r.state, .owner)
        XCTAssertTrue(AgentLock.isRelayOwned(supportDir: dir))
        XCTAssertEqual(RelayOwnerInfo.read(supportDir: dir)?.owner, .agent)
        XCTAssertNil(AgentLock.tryAcquireRelayOwner(supportDir: dir), "nobody else can open the identity now")

        let model = answer(r, RelayControlRequest(op: "model"))
        XCTAssertTrue(model.ok)
        XCTAssertEqual(model.model?.configured, true)
        XCTAssertEqual(model.state, .owner)
        // an action reaches the manager's model
        XCTAssertTrue(answer(r, RelayControlRequest(op: "act", name: "setNotifyOn", args: ["value": "allDevices"])).ok)
        XCTAssertFalse(answer(r, RelayControlRequest(op: "act", name: "no-such-action")).ok)
        XCTAssertEqual(answer(r, RelayControlRequest(op: "model")).model?.notifyOn, NotifyOn.allDevices.rawValue)

        // the identity moved into the Keychain item and the plaintext file is gone
        XCTAssertFalse(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir)))
        XCTAssertNotNil(try keychain.read("config"))

        // after `leave` the relay is gone: the identity is empty, so the agent goes back to polling alone and frees the lock
        try keychain.wipe()
        try? FileManager.default.removeItem(atPath: RelayPaths.relayJSON(supportDir: dir))
        evaluate(r)
        XCTAssertEqual(r.state, .standalone)
        XCTAssertFalse(r.runsRelay)
        XCTAssertFalse(AgentLock.isRelayOwned(supportDir: dir))
        XCTAssertNil(RelayOwnerInfo.read(supportDir: dir))
        shutdown(r)
    }

    /// Without the app nobody reads the agent's notice ring: the agent must tell the holder's planner that this Mac cannot show notices (it then goes to the phone).
    func testTheAgentSaysItCannotShowNoticesUntilTheAppFetchesThem() throws {
        try writeIdentityFile()
        let r = runner()
        evaluate(r)
        let host = try XCTUnwrap(r.relayHostForTests)
        XCTAssertFalse(host.hasNoticeConsumer)
        XCTAssertFalse(host.manager.canDisplayNotices(), "no app: the manifest must say this Mac cannot display")
        let runtime = try XCTUnwrap(host.manager.runtime)
        XCTAssertEqual(runtime.localPrefs().canDisplay, false, "the manifest and the holder's own planner read this")
        XCTAssertTrue(answer(r, RelayControlRequest(op: "model", after: 0)).ok)
        XCTAssertTrue(host.hasNoticeConsumer)
        XCTAssertTrue(host.manager.canDisplayNotices(), "the app is looking: this Mac can display again")
        XCTAssertNil(runtime.localPrefs().canDisplay)
        shutdown(r)
    }

    /// `config` is in the agent's Keychain items but the trust record is gone: not "never enrolled" (a fresh start could replace it, a session would run with nothing
    /// to compare against) but a refusal that is retried.
    func testAnEnrollmentThatLostItsTrustRecordInTheKeychainIsRefusedNotTreatedAsNew() throws {
        try writeIdentityFile()
        let first = runner()
        evaluate(first)
        XCTAssertEqual(first.state, .owner)
        shutdown(first)
        XCTAssertNotNil(try keychain.read("trust"), "the move into the Keychain wrote the record a first session would have written")
        try keychain.remove("trust")
        let r = runner()
        evaluate(r)
        XCTAssertEqual(r.state, .waiting)
        XCTAssertFalse(r.runsRelay)
        XCTAssertFalse(r.isPollingStandalone)
        XCTAssertFalse(AgentLock.isRelayOwned(supportDir: dir), "a failed start gives the owner lock back")
        XCTAssertTrue(logLines.contains { $0.contains("could not be used") && $0.contains("incompleteState") })
        XCTAssertNotNil(try keychain.read("config"), "nothing was replaced or deleted")
        XCTAssertNil(try keychain.read("trust"), "and no new record was invented")
    }

    func testAnUnreadableIdentityDoesNotLeaveALockBehind() throws {
        try writeIdentityFile()
        // the vault key of the enrollment is gone: `Enrollment.restore` finds no enrollment
        try FileKeyStore(path: RelayPaths.identity(supportDir: dir)).remove("vault.key.1")
        let r = runner()
        evaluate(r)
        XCTAssertEqual(r.state, .waiting)
        XCTAssertFalse(r.runsRelay)
        XCTAssertFalse(AgentLock.isRelayOwned(supportDir: dir), "a failed start gives the owner lock back")
    }

    /// Leaving the relay must take the Keychain items, the marker and any file with it: the host hooks the manager's `afterLeave` to the identity store.
    func testLeavingTheRelayDestroysTheWholeIdentity() throws {
        try writeIdentityFile()
        let r = runner()
        evaluate(r)
        let host = try XCTUnwrap(r.relayHostForTests)
        XCTAssertFalse(try keychain.names().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir) + ".in-keychain"))
        let hook = try XCTUnwrap(host.manager.afterLeave)
        hook()
        XCTAssertEqual(try keychain.names(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir) + ".in-keychain"))
        shutdown(r)
    }

    /// A leave that left keys behind is reported as a failure on the page, never as a success; the removal is retried and finished later.
    func testALeaveThatCannotRemoveEverythingIsReportedAndRetried() throws {
        try writeIdentityFile()
        let r = runner()
        evaluate(r)
        let host = try XCTUnwrap(r.relayHostForTests)
        XCTAssertTrue(host.model.configured)
        keychain.failRemove = true
        host.model.leave()
        let failed = expectation(description: "leave reported")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in if host.model.error != nil { failed.fulfill() } }
        wait(for: [failed], timeout: 20)
        poll.invalidate()
        XCTAssertEqual(host.model.error, RelayErrorMessage.localSentences["identity_leave_pending"])
        XCTAssertFalse(host.model.configured)
        XCTAssertTrue(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir) + ".pending-destroy"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir) + ".in-keychain"), "the marker stays until everything is gone")
        shutdown(r)
        // the next agent: it retries before anything else, and what is left is never used meanwhile
        let next = runner()
        evaluate(next)
        XCTAssertFalse(next.runsRelay)
        XCTAssertNotEqual(next.state, .owner)
        keychain.failRemove = false
        next.evaluateEvery = 0
        XCTAssertNotNil(try? keychain.read("config"), "still there until the retry")
        // the retry is throttled to every 30 s: a fresh runner retries at once
        let later = runner()
        evaluate(later)
        XCTAssertEqual(try keychain.names(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir) + ".pending-destroy"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir) + ".in-keychain"))
        XCTAssertEqual(later.state, .standalone)
        shutdown(later); shutdown(next)
    }

    /// A clean leave is a success: no error, nothing pending.
    func testACleanLeaveReportsNothingAndLeavesNothing() throws {
        try writeIdentityFile()
        let r = runner()
        evaluate(r)
        let host = try XCTUnwrap(r.relayHostForTests)
        host.model.leave()
        let gone = expectation(description: "left")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in if !host.model.configured, (try? self.keychain.names())?.isEmpty == true { gone.fulfill() } }
        wait(for: [gone], timeout: 20)
        poll.invalidate()
        XCTAssertNil(host.model.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir) + ".pending-destroy"))
        shutdown(r)
    }

    /// A Keychain that cannot be used (locked, an ssh session) refuses everything and writes nothing anywhere else.
    func testALockedKeychainWithAnEnrolledRelayWaitsWithAnErrorAndNeverWritesAFile() throws {
        try Data("{\"mode\":\"relay\",\"owner\":\"agent\"}".utf8).write(to: URL(fileURLWithPath: RelayPaths.relayJSON(supportDir: dir)))
        keychain.down = true
        let r = runner()
        evaluate(r)
        XCTAssertEqual(r.state, .waiting)
        XCTAssertFalse(r.runsRelay)
        XCTAssertFalse(r.isPollingStandalone, "a relay is enrolled somewhere: polling alone would double the GitHub quota")
        XCTAssertFalse(AgentLock.isRelayOwned(supportDir: dir), "a failed start gives the owner lock back")
        XCTAssertFalse(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir)), "no plaintext fallback")
        XCTAssertTrue(logLines.contains { $0.contains("could not be used") })
        // the Keychain is back and the app hands the identity over: the next start runs the relay
        keychain.down = false
        try writeIdentityFile()
        let later = runner()
        evaluate(later)
        XCTAssertEqual(later.state, .owner)
        shutdown(later)
    }

    /// The hand-over file is moved even while the Keychain says no for a moment: the relay runs on the file, the move happens at a later start.
    func testAHandOverFileKeepsRunningWhileTheKeychainIsLockedAndMovesLater() throws {
        try writeIdentityFile()
        keychain.down = true
        let r = runner()
        evaluate(r)
        XCTAssertEqual(r.state, .owner, "the relay is not stopped by a locked Keychain when the file is still there")
        XCTAssertTrue(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir)))
        shutdown(r)
        keychain.down = false
        let again = runner()
        evaluate(again)
        XCTAssertEqual(again.state, .owner)
        XCTAssertFalse(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir)))
        XCTAssertNotNil(try keychain.read("config"))
        shutdown(again)
    }

    /// The relay that fell back to the identity file does not stay there: as soon as the Keychain answers again the same agent restarts the relay on it, and the file is gone.
    func testARelayOnTheFileMovesIntoTheKeychainWithoutARestartOfTheAgent() throws {
        try writeIdentityFile()
        keychain.down = true
        let r = runner()
        r.fileMoveRetryEvery = 0
        evaluate(r)
        XCTAssertEqual(r.state, .owner)
        let first = try XCTUnwrap(r.relayHostForTests)
        evaluate(r)
        XCTAssertTrue(r.relayHostForTests === first, "the Keychain is still away: the relay is left alone")
        XCTAssertTrue(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir)))
        keychain.down = false
        evaluate(r)
        XCTAssertEqual(r.state, .owner)
        XCTAssertFalse(r.relayHostForTests === first, "restarted on the Keychain")
        XCTAssertFalse(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir)), "the plaintext file is gone")
        XCTAssertNotNil(try keychain.read("config"))
        evaluate(r)
        XCTAssertTrue(r.relayHostForTests != nil && r.state == .owner)
        shutdown(r)
    }

    /// The control socket says why the agent waits: the page shows it instead of "not running".
    func testAWaitingAgentTellsTheAppWhy() throws {
        try Data("{\"mode\":\"relay\",\"owner\":\"agent\"}".utf8).write(to: URL(fileURLWithPath: RelayPaths.relayJSON(supportDir: dir)))
        keychain.down = true
        let r = runner()
        evaluate(r)
        let hello = r.controlService.handle(RelayControlRequest(op: "hello"))
        XCTAssertEqual(hello.state, .waiting)
        XCTAssertEqual(hello.reason, RelayErrorMessage.localSentences["keychain_unavailable"])
        // waiting for the owner lock (the app holds it) is not a Keychain problem: no reason
        keychain.down = false
        try writeIdentityFile()
        let appLock = try XCTUnwrap(AgentLock.tryAcquireRelayOwner(supportDir: dir))
        let later = runner()
        evaluate(later)
        let other = later.controlService.handle(RelayControlRequest(op: "hello"))
        XCTAssertEqual(other.state, .waiting)
        XCTAssertNil(other.reason)
        appLock.release()
        evaluate(later)
        XCTAssertNil(later.controlService.handle(RelayControlRequest(op: "hello")).reason)
        shutdown(later)
    }

    /// A Keychain that is locked is asked again in 30 s; one that refuses for good, in ten minutes.
    func testTheAgentAsksAgainSoonOfALockedKeychainAndRarelyOfOneThatRefusesForGood() throws {
        try Data("{\"mode\":\"relay\",\"owner\":\"agent\"}".utf8).write(to: URL(fileURLWithPath: RelayPaths.relayJSON(supportDir: dir)))
        keychain.down = true
        let locked = runner()
        evaluate(locked)
        XCTAssertEqual(locked.state, .waiting)
        XCTAssertLessThan(locked.relayRetryAtForTests.timeIntervalSinceNow, 31)
        keychain.refuseForGood = true
        let refusing = runner()
        evaluate(refusing)
        XCTAssertEqual(refusing.state, .waiting)
        XCTAssertGreaterThan(refusing.relayRetryAtForTests.timeIntervalSinceNow, 500)
    }

    /// The retry is not a restart storm: it waits `fileMoveRetryEvery` between looks.
    func testTheMoveIsOnlyRetriedWhenItIsDue() throws {
        try writeIdentityFile()
        keychain.down = true
        let r = runner()
        r.fileMoveRetryEvery = 3600
        evaluate(r)
        let first = try XCTUnwrap(r.relayHostForTests)
        keychain.down = false
        evaluate(r)
        XCTAssertTrue(r.relayHostForTests === first, "not due yet")
        shutdown(r)
    }

    private func answer(_ r: MacHostRunner, _ q: RelayControlRequest) -> RelayControlReply {
        var out: RelayControlReply?
        let done = expectation(description: "answer")
        DispatchQueue.global().async { out = r.controlService.handle(q); done.fulfill() }
        wait(for: [done], timeout: 20)
        return out ?? RelayControlReply(ok: false)
    }

    /// Stops what `evaluate` started, as the agent's own loop does when it is told to quit.
    private func shutdown(_ r: MacHostRunner) {
        let done = expectation(description: "stop")
        DispatchQueue.global().async { r.stopForTests(); done.fulfill() }
        wait(for: [done], timeout: 20)
    }

    /// SIGTERM and SIGINT land on the main queue while the loop owns the runner's own queue: the request must not be queued behind the loop (it never ran there).
    func testAStopRequestTakesEffectWhileTheRunnersQueueIsBusy() {
        let r = runner()
        r.stopGrace = 3600      // the watchdog exits the process; not in a test
        XCTAssertFalse(r.stopRequestedForTests)
        let done = expectation(description: "requested from the main queue")
        DispatchQueue.main.async { r.requestStop(); done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertTrue(r.stopRequestedForTests)
        r.stopForTests()
    }
}

/// An in-memory key store that can be switched off, as a locked Keychain is.
final class DownableKeyStore: KeyStore {
    private let inner = MemoryKeyStore()
    var down = false
    /// Removing an item fails (an item that will not go).
    var failRemove = false
    /// With `down`: the answer is one that waiting does not change (`errSecMissingEntitlement`).
    var refuseForGood = false
    private func check() throws { if down { throw KeychainError.status(refuseForGood ? -34018 : -25308) } }
    func read(_ name: String) throws -> Data? { try check(); return try inner.read(name) }
    func write(_ name: String, _ data: Data) throws { try check(); try inner.write(name, data) }
    func remove(_ name: String) throws { try check(); if failRemove { throw KeychainError.status(-25244) }; try inner.remove(name) }
    func names() throws -> [String] { try check(); return try inner.names() }
}
#endif
