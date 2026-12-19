#if canImport(Darwin)
import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardRelay

/// The relay this app can run, with the real owner lock on a temporary directory.
private final class FakeLocal: LocalRelay {
    let supportDir: String
    var lock: AgentLock?
    var enrolled = true
    var starts = 0, stops = 0, actionsInstalled = 0
    init(supportDir: String) { self.supportDir = supportDir }
    var isRunning: Bool { lock != nil }
    func startLocal() -> LocalStart {
        if lock != nil { return .started }
        guard let l = AgentLock.tryAcquireRelayOwner(supportDir: supportDir) else { return .lockedElsewhere }
        lock = l; starts += 1
        return enrolled ? .started : .notEnrolled
    }
    func stopLocal() { lock?.release(); lock = nil; stops += 1 }
    func installModelActions() { actionsInstalled += 1 }
}

private final class FakeRemote: RemoteRelayControl {
    var starts = 0, stops = 0
    var startedAfter: [Int?] = []
    var viewing: [Bool] = []
    func start(noticesAfter: Int?) { starts += 1; startedAfter.append(noticesAfter) }
    func stop() { stops += 1 }
    func setViewing(_ on: Bool) { viewing.append(on) }
}

/// What the agent does on its side of the hand over: it answers `hello`, and `adopt` makes it take the owner lock when the identity file is there and the lock is free.
private final class FakeAgent {
    let supportDir: String
    var up = true
    var state: AgentRelayState = .standalone
    var reason: String?
    var lock: AgentLock?
    var adoptCalls = 0
    var adoptWorks = true
    /// What happens when the app asks the agent to take over (the agent moves the hand over file into its own Keychain items before it answers).
    var onAdopt: () -> Void = {}
    var lockWasFreeAtAdopt: [Bool] = []
    init(supportDir: String) { self.supportDir = supportDir }

    func hello() -> RelayControlReply? { up ? RelayControlReply(ok: true, state: lock != nil ? .owner : state, reason: lock == nil && state == .waiting ? reason : nil) : nil }

    func adopt() -> RelayControlReply? {
        adoptCalls += 1
        onAdopt()
        lockWasFreeAtAdopt.append(!AgentLock.isRelayOwned(supportDir: supportDir))
        guard up, adoptWorks, RelayKeyStoreChoice.fileHoldsEnrollment(identityPath: RelayPaths.identity(supportDir: supportDir)) else { return hello() }
        lock = AgentLock.tryAcquireRelayOwner(supportDir: supportDir)
        return hello()
    }

    func die() { up = false; lock?.release(); lock = nil }
}

final class RelayCoordinatorTests: XCTestCase {
    private var dir = ""
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var local: FakeLocal!
    private var remote: FakeRemote!
    private var agent: FakeAgent!
    private var keychain: MemoryKeyStore!
    private var coordinator: RelayCoordinator!
    private var log: [String] = []
    /// The identity is in the agent's Keychain items (the app cannot read it).
    private var held = false
    private var unavailable: [AgentUnavailability?] = []

    override func setUp() {
        dir = NSTemporaryDirectory() + "wb-coord-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        local = FakeLocal(supportDir: dir); remote = FakeRemote(); agent = FakeAgent(supportDir: dir); keychain = MemoryKeyStore()
        coordinator = RelayCoordinator(local: local, remote: remote, probe: { [agent] in agent!.hello() }, adopt: { [agent] in agent!.adopt() }, keychain: { [keychain] in keychain! }, agentHoldsIdentity: { [unowned self] in held },
                                       identityPath: RelayPaths.identity(supportDir: dir), clock: { [unowned self] in now }, pause: { _ in })
        coordinator.log = { [unowned self] in log.append($0) }
        coordinator.retryDelay = 60
        coordinator.onAgentUnavailable = { [unowned self] in unavailable.append($0) }
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private var keychainItems = 0

    private func enrollInKeychain() throws {
        _ = try keychain.identity()
        try keychain.write("config", Data("{\"deviceId\":\"x\"}".utf8))
        try keychain.write("vault.current", u32beBytes(1))
        try keychain.write("vault.key.1", Data(repeating: 5, count: 32))
        keychainItems = try keychain.names().count
    }

    /// The one rule: never the app and the agent at once.
    private func assertSingleOwner(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(local.isRunning && agent.lock != nil, "the app and the agent both own the relay", file: file, line: line)
    }

    private func tick(_ times: Int = 1) { for _ in 0..<times { coordinator.tick(); assertSingleOwner() } }

    // MARK: start-up

    func testTheAppSeesWhatTheAgentSaysAboutItself() {
        var seen: [AgentRelayState?] = []
        coordinator.onAgentState = { seen.append($0) }
        agent.state = .unmigrated
        tick(2)
        XCTAssertEqual(coordinator.agentState, .unmigrated)
        agent.up = false
        tick()
        XCTAssertNil(coordinator.agentState)
        agent.up = true; agent.state = .standalone
        tick()
        XCTAssertEqual(seen, [.unmigrated, nil, .standalone], "told once per change, not per look")
    }

    func testAnAgentThatOwnsTheRelayMakesTheAppAPureUI() {
        agent.lock = AgentLock.tryAcquireRelayOwner(supportDir: dir)
        tick()
        XCTAssertEqual(coordinator.mode, .remote)
        XCTAssertEqual(remote.starts, 1)
        XCTAssertEqual(local.starts, 0, "the app never opens the identity while the agent owns it")
        tick(3)
        XCTAssertEqual(remote.starts, 1)
        XCTAssertEqual(local.starts, 0)
    }

    func testWithoutAnAgentTheAppRunsTheRelayAsBefore() throws {
        try enrollInKeychain()
        agent.up = false
        tick(3)
        XCTAssertEqual(coordinator.mode, .local)
        XCTAssertTrue(local.isRunning)
        XCTAssertEqual(local.starts, 1)
        XCTAssertEqual(remote.starts, 0)
        XCTAssertEqual(try keychain.names().count, keychainItems, "nothing moves without an agent")
        XCTAssertFalse(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir)))
    }

    func testAnAgentWithNothingToTakeLeavesTheAppAlone() {
        local.enrolled = false
        tick(3)
        XCTAssertEqual(agent.adoptCalls, 0)
        XCTAssertEqual(coordinator.mode, .local)
    }

    // MARK: hand over

    func testHandOverMovesTheIdentityAndTheLockToTheAgent() throws {
        try enrollInKeychain()
        agent.up = false
        tick()                                          // the app runs the relay on its own first
        XCTAssertTrue(local.isRunning)
        agent.up = true; agent.state = .unmigrated      // then the agent shows up
        tick()
        XCTAssertEqual(coordinator.mode, .remote)
        XCTAssertFalse(local.isRunning, "the app let go of the owner lock")
        XCTAssertNotNil(agent.lock)
        XCTAssertEqual(agent.lockWasFreeAtAdopt, [true], "the lock was released before the agent was asked to take it")
        XCTAssertEqual(try keychain.names(), [], "the Keychain copy is gone")
        XCTAssertTrue(RelayKeyStoreChoice.fileHoldsEnrollment(identityPath: RelayPaths.identity(supportDir: dir)))
        XCTAssertEqual(remote.starts, 1)
        XCTAssertEqual(local.stops, 1)
    }

    func testHandOverAlsoWorksWhenTheAppWasStillLookingForTheLock() throws {
        try enrollInKeychain()
        agent.state = .unmigrated
        tick()                                          // first look: the agent is already there
        XCTAssertEqual(coordinator.mode, .remote)
        XCTAssertEqual(agent.adoptCalls, 1)
        XCTAssertEqual(local.starts, 1, "the app took the lock to start, then gave it up before adopt")
    }

    /// `--no-relay` (or an agent with nothing to run) answers `standalone`: it will never take the relay, so the app must not move the identity or ask it every minute.
    func testAStandaloneAgentIsNeverAskedToTakeTheRelay() throws {
        try enrollInKeychain()
        agent.state = .standalone
        for _ in 0..<5 { tick(2); now = now.addingTimeInterval(61) }
        XCTAssertEqual(agent.adoptCalls, 0)
        XCTAssertEqual(coordinator.mode, .local)
        XCTAssertTrue(local.isRunning)
        XCTAssertEqual(local.stops, 0, "the app never let go of the relay")
        XCTAssertEqual(try keychain.names().count, keychainItems, "the identity stayed in the Keychain")
        XCTAssertFalse(FileManager.default.fileExists(atPath: RelayPaths.identity(supportDir: dir)))
    }

    /// An agent that cannot open the identity keeps saying `waiting`; every failed hand over doubles the pause instead of flipping the lease every minute.
    func testFailedHandOversBackOffExponentially() throws {
        try enrollInKeychain()
        agent.state = .waiting; agent.adoptWorks = false
        tick()
        XCTAssertEqual(agent.adoptCalls, 1)
        var gaps: [TimeInterval] = []
        for _ in 0..<3 {
            let before = agent.adoptCalls
            var waited: TimeInterval = 0
            while agent.adoptCalls == before && waited < 4000 { now = now.addingTimeInterval(10); waited += 10; tick() }
            gaps.append(waited)
        }
        XCTAssertEqual(gaps, [60, 120, 240], "each failure doubles the pause")
    }

    /// The doubling stops at `maxRetryDelay`: an agent that never takes the relay is still tried about once per cap, not once per day.
    func testTheBackOffNeverExceedsMaxRetryDelay() throws {
        try enrollInKeychain()
        coordinator.maxRetryDelay = 100
        agent.state = .waiting; agent.adoptWorks = false
        tick()
        var gaps: [TimeInterval] = []
        for _ in 0..<4 {
            let before = agent.adoptCalls
            var waited: TimeInterval = 0
            while agent.adoptCalls == before && waited < 4000 { now = now.addingTimeInterval(10); waited += 10; tick() }
            gaps.append(waited)
        }
        XCTAssertEqual(gaps, [60, 100, 100, 100], "60, then 120 is cut to 100, and stays there")
    }

    /// An agent that has owned the relay for `healthyAfter` is forgiven: when it later dies the next hand over waits `retryDelay` again, not the doubled pause.
    func testAHealthyAgentWipesTheFailureCount() throws {
        try enrollInKeychain()
        agent.state = .waiting; agent.adoptWorks = false
        tick()                                      // failure 1: the next try is 60 s away
        XCTAssertEqual(agent.adoptCalls, 1)
        now = now.addingTimeInterval(61)
        agent.adoptWorks = true
        tick()
        XCTAssertEqual(coordinator.mode, .remote)
        now = now.addingTimeInterval(coordinator.healthyAfter + 1)
        tick()                                      // a healthy look: the count starts from zero
        agent.die()
        tick(3)
        XCTAssertEqual(coordinator.mode, .local)
        agent.up = true; agent.state = .waiting
        let calls = agent.adoptCalls
        now = now.addingTimeInterval(61)
        tick()
        XCTAssertEqual(agent.adoptCalls, calls + 1, "retryDelay (60 s), not 120 s as the earlier failure would have made it")
        XCTAssertEqual(coordinator.mode, .remote)
    }

    func testAHandOverReadsTheAgentsNoticesFromTheStart() throws {
        try enrollInKeychain()
        agent.state = .unmigrated
        tick()
        XCTAssertEqual(coordinator.mode, .remote)
        XCTAssertEqual(remote.startedAfter.count, 1)
        XCTAssertEqual(remote.startedAfter.first, .some(0), "what the new owner produced before the first read is not skipped")
    }

    func testAnAgentThatWasAlreadyTheOwnerIsReadFromNow() {
        agent.lock = AgentLock.tryAcquireRelayOwner(supportDir: dir)
        tick()
        XCTAssertEqual(remote.startedAfter.count, 1)
        XCTAssertEqual(remote.startedAfter.first, .some(nil), "the app does not replay what happened before it looked")
    }

    func testAFailedHandOverFallsBackToTheAppWithTheIdentityInTheFile() throws {
        try enrollInKeychain()
        agent.state = .waiting; agent.adoptWorks = false
        tick()
        XCTAssertEqual(coordinator.mode, .local)
        XCTAssertTrue(local.isRunning, "the app runs the relay again")
        XCTAssertNil(agent.lock)
        XCTAssertTrue(RelayKeyStoreChoice.fileHoldsEnrollment(identityPath: RelayPaths.identity(supportDir: dir)), "the identity is already in the file: no Keychain needed to fall back")
        XCTAssertEqual(agent.adoptCalls, 1)
        // not asked again before the retry delay
        tick(5)
        XCTAssertEqual(agent.adoptCalls, 1)
        now = now.addingTimeInterval(61)
        agent.adoptWorks = true
        tick()
        XCTAssertEqual(agent.adoptCalls, 2)
        XCTAssertEqual(coordinator.mode, .remote)
        XCTAssertNotNil(agent.lock)
    }

    func testAMigrationThatFailsKeepsTheRelayWithTheApp() throws {
        try enrollInKeychain()
        // an identity file without an enrollment next to a full Keychain: the migration refuses to guess
        let file = FileKeyStore(path: RelayPaths.identity(supportDir: dir))
        try file.secureDirectory()
        try file.write("signKey", Data(repeating: 1, count: 32))
        agent.state = .unmigrated
        tick()
        XCTAssertEqual(coordinator.mode, .local)
        XCTAssertTrue(local.isRunning)
        XCTAssertEqual(agent.adoptCalls, 0)
        XCTAssertEqual(try keychain.names().count, keychainItems, "nothing was deleted")
    }

    // MARK: the agent holds the identity (docs/design/relay-in-agent.md 4)

    func testWithTheIdentityInTheAgentsKeychainAnAbsentAgentLeavesTheAppIdle() {
        held = true
        agent.up = false
        tick(4)
        XCTAssertEqual(coordinator.mode, .agentDown)
        XCTAssertEqual(local.starts, 0, "the app never starts a relay it cannot open")
        XCTAssertFalse(local.isRunning)
        XCTAssertEqual(remote.starts, 0)
        XCTAssertEqual(unavailable.first, .some(.notRunning))
        XCTAssertEqual(agent.adoptCalls, 0)
    }

    func testAnAgentThatIsUpButNotOwnerIsWaitedForNotHandedOverTo() {
        held = true
        agent.state = .waiting
        tick(3)
        XCTAssertEqual(coordinator.mode, .agentDown)
        XCTAssertEqual(local.starts, 0)
        XCTAssertEqual(agent.adoptCalls, 0, "there is nothing to hand over: the agent has the keys")
    }

    /// A service that answers is not "not running": it says why it does not own the relay, and the page offers no restart.
    func testAnAgentThatAnswersButWaitsIsReportedWithItsOwnReasonNotAsNotRunning() {
        held = true
        agent.state = .waiting
        agent.reason = "The Keychain is not available right now. Unlock it or sign in to this Mac's session; the background service tries again by itself."
        tick(3)
        XCTAssertEqual(coordinator.mode, .agentDown)
        XCTAssertEqual(unavailable, [.some(.waiting(reason: agent.reason))], "told once, not per look")
        // it stops answering: now it is not running
        agent.up = false
        tick()
        XCTAssertEqual(unavailable.last, .some(.notRunning))
        // it comes back, waiting for the owner lock only: no reason of its own
        agent.up = true; agent.reason = nil
        tick()
        XCTAssertEqual(unavailable.last, .some(.waiting(reason: nil)))
        XCTAssertEqual(local.starts, 0)
        // and then it owns the relay
        agent.lock = AgentLock.tryAcquireRelayOwner(supportDir: dir)
        tick()
        XCTAssertEqual(unavailable.last, .some(nil))
        XCTAssertEqual(coordinator.mode, .remote)
    }

    func testThePageSaysNotRunningOnlyForAServiceThatDoesNotAnswer() {
        let model = RelayModel()
        model.apply(.notRunning)
        XCTAssertTrue(model.agentUnavailable)
        XCTAssertNil(model.agentWaitingReason, "no reason: the page says not running and offers the restart")
        model.apply(.waiting(reason: "The Keychain is not available right now. Unlock it or sign in to this Mac's session; the background service tries again by itself."))
        XCTAssertTrue(model.agentUnavailable)
        XCTAssertEqual(model.agentWaitingReason, "The Keychain is not available right now. Unlock it or sign in to this Mac's session; the background service tries again by itself.")
        model.apply(.waiting(reason: nil))
        XCTAssertEqual(model.agentWaitingReason, AgentUnavailability.defaultWaitingReason)
        model.apply(nil)
        XCTAssertFalse(model.agentUnavailable)
        XCTAssertNil(model.agentWaitingReason)
    }

    /// The agent moved the hand over file into its Keychain items and then did not become the owner: the app cannot open that identity, so it waits instead of
    /// starting a runtime on an empty store.
    func testAHandOverThatFailsAfterTheAgentTookTheIdentityLeavesTheAppWaiting() throws {
        try enrollInKeychain()
        agent.state = .waiting; agent.adoptWorks = false
        agent.onAdopt = { [unowned self] in
            try? FileManager.default.removeItem(atPath: RelayPaths.identity(supportDir: dir))      // the agent moved the file into its own items
            held = true
        }
        tick()
        XCTAssertEqual(coordinator.mode, .agentDown, "not .local: nothing could be opened")
        XCTAssertEqual(local.starts, 1, "the app started once, before the hand over, and never again")
        XCTAssertFalse(local.isRunning)
        XCTAssertEqual(unavailable.last, .some(.waiting(reason: nil)))
        XCTAssertTrue(log.contains { $0.contains("holds the identity in its own Keychain items now") })
        // the agent takes the relay after all
        agent.lock = AgentLock.tryAcquireRelayOwner(supportDir: dir)
        tick()
        XCTAssertEqual(coordinator.mode, .remote)
    }

    /// A hand over that failed with the identity still where the app can open it is what it always was: the app carries on.
    func testAHandOverThatFailsWithTheIdentityStillTheAppsKeepsTheRelayWithTheApp() throws {
        try enrollInKeychain()
        agent.state = .waiting; agent.adoptWorks = false
        tick()
        XCTAssertEqual(coordinator.mode, .local)
        XCTAssertEqual(local.starts, 2)
        XCTAssertTrue(local.isRunning)
    }

    func testWhenTheAgentThatHoldsTheIdentityDiesTheAppDoesNotTakeTheRelay() {
        held = true
        agent.lock = AgentLock.tryAcquireRelayOwner(supportDir: dir)
        tick()
        XCTAssertEqual(coordinator.mode, .remote)
        agent.die()
        tick(2)
        XCTAssertEqual(coordinator.mode, .remote, "two missed answers are not enough")
        tick()
        XCTAssertEqual(coordinator.mode, .agentDown)
        XCTAssertEqual(local.starts, 0, "no local runtime, so no second identity can be made")
        XCTAssertGreaterThanOrEqual(remote.stops, 1)
        XCTAssertEqual(unavailable.last, .some(.notRunning))
    }

    func testTheAppFollowsTheAgentBackAndKeepsProbingWhileItIsGone() {
        held = true
        agent.up = false
        tick(3)
        XCTAssertEqual(coordinator.mode, .agentDown)
        agent.up = true
        agent.lock = AgentLock.tryAcquireRelayOwner(supportDir: dir)
        tick()
        XCTAssertEqual(coordinator.mode, .remote)
        XCTAssertEqual(remote.starts, 1)
        XCTAssertEqual(unavailable.last, .some(nil), "the page's warning goes away")
        XCTAssertEqual(local.starts, 0)
    }

    func testARelayThatTheAppWasRunningStopsWhenTheAgentTurnsOutToHoldTheIdentity() throws {
        try enrollInKeychain()
        agent.up = false
        tick()
        XCTAssertTrue(local.isRunning)
        held = true
        tick()
        XCTAssertEqual(coordinator.mode, .agentDown)
        XCTAssertFalse(local.isRunning, "the lease is released before the agent is waited for")
    }

    func testWithoutAHeldIdentityTheAppBehavesAsBefore() throws {
        try enrollInKeychain()
        agent.up = false
        tick(2)
        XCTAssertEqual(coordinator.mode, .local)
        XCTAssertTrue(local.isRunning)
        XCTAssertTrue(unavailable.isEmpty)
    }

    // MARK: the agent goes away

    func testWhenTheAgentDiesTheAppTakesTheRelayBack() throws {
        try enrollInKeychain()
        agent.state = .unmigrated
        tick()
        XCTAssertEqual(coordinator.mode, .remote)
        let installedBefore = local.actionsInstalled
        agent.die()
        tick(2)
        XCTAssertEqual(coordinator.mode, .remote, "two missed answers are not enough")
        tick()
        XCTAssertEqual(coordinator.mode, .local)
        XCTAssertTrue(local.isRunning)
        XCTAssertGreaterThanOrEqual(remote.stops, 1, "the page stops mirroring the agent")
        XCTAssertEqual(local.actionsInstalled, installedBefore + 1, "the page's actions point at the local manager again")
        // launchd brings the agent back and it finds the app holding the lock: the app does not hand over at once
        agent.up = true; agent.state = .waiting
        tick(3)
        XCTAssertEqual(agent.adoptCalls, 1, "only the first hand over")
        XCTAssertEqual(coordinator.mode, .local)
        now = now.addingTimeInterval(61)
        tick()
        XCTAssertEqual(coordinator.mode, .remote, "handed back after the delay")
    }

    func testTheViewingFlagReachesTheAgentOnlyInRemoteMode() {
        coordinator.setViewing(true)
        agent.lock = AgentLock.tryAcquireRelayOwner(supportDir: dir)
        tick()
        XCTAssertEqual(remote.viewing, [true], "the panel was already open when the app went remote")
        coordinator.setViewing(false)
        tick()
        XCTAssertEqual(remote.viewing, [true, false])
    }

    func testViewingIsNotSentWhileTheAppRunsTheRelayItself() {
        agent.up = false
        tick()
        coordinator.setViewing(true)
        tick()
        XCTAssertEqual(remote.viewing, [])
    }
}
#endif
