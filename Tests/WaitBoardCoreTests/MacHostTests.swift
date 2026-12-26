// Mac host mode: one poller at a time, the LaunchAgent commands, and the refusal to reach the real launchctl under test.
import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import WaitBoardCore
@testable import WaitBoardHost

final class MacHostTests: XCTestCase {
    private var dir = ""

    override func setUpWithError() throws {
        setenv("WB_TEST", "1", 1)   // the explicit test flag: DaemonCLI then wants stand-ins for launchctl and the LaunchAgents directory
        dir = NSTemporaryDirectory() + "wb-machost-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    /// A launchctl stand-in that logs its arguments and exits with `status`.
    private func fakeLaunchctl(status: Int32 = 0) throws -> (path: String, log: String) {
        let path = dir + "/fake-launchctl", log = dir + "/launchctl.log"
        try "#!/bin/sh\necho \"$@\" >> '\(log)'\nexit \(status)\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return (path, log)
    }

    private func fakeAgent() throws -> String {
        let p = dir + "/waitboard-agent"
        try "#!/bin/sh\nexit 0\n".write(toFile: p, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: p)
        return p
    }

    private func env(launchctl: String?, test: Bool = true) -> DaemonCLI.Environment {
        DaemonCLI.Environment(launchctlOverride: launchctl, launchAgentsDir: dir + "/LaunchAgents", uid: 501, underTest: test, agentBinary: nil, logDir: dir + "/logs", presencePath: dir + "/agent-alive.json", lockPath: dir + "/agent.lock", supportDir: dir + "/support")
    }

    // MARK: single poller

    func testSinglePollerWhenAgentAlive() throws {
        let path = dir + "/agent.lock"
        XCTAssertFalse(AgentLock.isHeld(path: path), "no lock file: the app polls")
        let lock = try XCTUnwrap(AgentLock.tryAcquire(path: path))
        XCTAssertTrue(AgentLock.isHeld(path: path), "the agent holds the lock: the app yields")
        XCTAssertNil(AgentLock.tryAcquire(path: path), "a second agent cannot take it")
        lock.release()
        XCTAssertFalse(AgentLock.isHeld(path: path), "a stopped agent frees the lock: the app polls again")
        XCTAssertNotNil(AgentLock.tryAcquire(path: path))
    }

    /// A child process (`gh`, `launchctl`) that inherited the descriptor would keep the flock after the agent is gone.
    func testLockDescriptorsAreNotInheritedByChildren() throws {
        let path = dir + "/cloexec.lock"
        let lock = try XCTUnwrap(AgentLock.tryAcquire(path: path))
        let flags = fcntl(lock.descriptorForTests, F_GETFD)
        XCTAssertGreaterThanOrEqual(flags, 0)
        XCTAssertNotEqual(flags & FD_CLOEXEC, 0, "O_CLOEXEC is set")
        lock.release()
    }

    func testPresenceFileIsPrivateFromTheStart() throws {
        let path = dir + "/sub/agent-alive.json"
        try AgentPresence(pid: 4242, updatedAt: Date()).write(path: path)
        let mode = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode & 0o777, 0o600)
        XCTAssertEqual(AgentPresence.read(path: path)?.pid, 4242)
    }

    /// A poll that outlasts any heartbeat age: the lock stays held for all of it, so the app never polls beside the agent.
    func testLockStaysHeldThroughALongPoll() throws {
        final class BlockingTransport: HTTPTransport {
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            func send(_ request: URLRequest) throws -> HTTPReply {
                entered.signal(); release.wait()
                return HTTPReply(status: 500, headers: [:], body: Data())
            }
        }
        let transport = BlockingTransport()
        var prefs = Prefs(); prefs.extraRepos = ["Acme/Widget"]
        let client = GitHubClient(transport: transport, tokenSource: { "fake" }, baseURL: "http://127.0.0.1:1")
        let engine = Engine(client: client, history: History(path: dir + "/h.sqlite"), prefs: prefs, source: ManifestWatchSource(manifests: []))
        let loop = MacHostLoop(engine: engine, supportDir: dir, pid: 4242)
        let finished = expectation(description: "poll finished")
        DispatchQueue.global().async { loop.step(now: Date()); finished.fulfill() }
        XCTAssertEqual(transport.entered.wait(timeout: .now() + 10), .success, "the poll reached GitHub")
        XCTAssertTrue(AgentLock.isHeld(path: dir + "/agent.lock"), "held while the poll is in flight")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(AgentLock.isHeld(path: dir + "/agent.lock"), "still held a while later")
        for _ in 0..<50 { transport.release.signal() }   // every request of the poll goes through
        wait(for: [finished], timeout: 20)
        XCTAssertTrue(AgentLock.isHeld(path: dir + "/agent.lock"), "an idle agent keeps the lock between polls")
        loop.stop()
        XCTAssertFalse(AgentLock.isHeld(path: dir + "/agent.lock"))
    }

    func testAgentLoopPollsOnceAndPublishesFilesAndHeartbeat() throws {
        let transport = MockTransport()
        let client = GitHubClient(transport: transport, tokenSource: { "fake" }, baseURL: "http://127.0.0.1:1")
        let engine = Engine(client: client, history: History(path: dir + "/h.sqlite"), source: ManifestWatchSource(manifests: []))
        let loop = MacHostLoop(engine: engine, supportDir: dir, pid: 4242)
        let t = Date()
        XCTAssertTrue(loop.step(now: t), "the first step polls")
        XCTAssertFalse(loop.step(now: t.addingTimeInterval(1)), "the next one is not due yet")
        XCTAssertEqual(loop.pollCount, 1)
        XCTAssertTrue(AgentLock.isHeld(path: dir + "/agent.lock"))
        XCTAssertNotNil(AgentPresence.read(path: dir + "/agent-alive.json"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/state.json"))
        let st = try WaitJSON.decoder.decode(MacHostStatus.self, from: try XCTUnwrap(FileManager.default.contents(atPath: dir + "/agent/agent-status.json")))
        XCTAssertEqual(st.pollCount, 1)
        XCTAssertNotNil(st.lastPollAt)
        loop.stop()
        XCTAssertNil(AgentPresence.read(path: dir + "/agent-alive.json"), "stopping removes the presence file")
        XCTAssertFalse(AgentLock.isHeld(path: dir + "/agent.lock"), "and frees the lock")
    }

    // MARK: request files

    func testAgentLoopAppliesAckAndWatchRequestsWithoutPolling() throws {
        let client = GitHubClient(transport: MockTransport(), tokenSource: { "fake" }, baseURL: "http://127.0.0.1:1")
        let engine = Engine(client: client, history: History(path: dir + "/h.sqlite"), source: ManifestWatchSource(manifests: []))
        var saved = Prefs()
        saved.removedRepos = ["Acme/Widget", "acme/other"]
        let loop = MacHostLoop(engine: engine, supportDir: dir, pid: 4242, loadPrefs: { saved }, savePrefs: { saved = $0 })
        let t = Date()
        XCTAssertTrue(loop.step(now: t))
        let notices = CLIRequestQueue<SessionNotice>(directory: dir + "/notice-requests")
        try notices.enqueue(SessionNotice(session: "s", title: "t", message: "m"), now: t)
        try CLIRequestQueue<AckRequest>(directory: dir + "/ack-requests").enqueue(AckRequest(keys: ["acme/widget#7:abc"]), now: t)
        try CLIRequestQueue<WatchRequest>(directory: dir + "/watch-requests").enqueue(WatchRequest(op: .add, repo: "acme/widget"), now: t)
        XCTAssertTrue(loop.step(now: t.addingTimeInterval(1)), "a watched repo is looked at now")
        XCTAssertEqual(saved.extraRepos, ["acme/widget"])
        XCTAssertEqual(saved.removedRepos, ["acme/other"])
        XCTAssertEqual(notices.drain(now: t).count, 1, "left for the app")
        XCTAssertEqual(engine.seenFailures, ["acme/widget#7:abc"])
        XCTAssertEqual(engine.prefs.extraRepos, ["acme/widget"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir + "/ack-requests"), [])
        // an ack alone rewrites the summary at once and asks GitHub nothing
        try CLIRequestQueue<AckRequest>(directory: dir + "/ack-requests").enqueue(AckRequest(keys: ["acme/widget#8:def"]), now: t)
        XCTAssertFalse(loop.step(now: t.addingTimeInterval(2)))
        XCTAssertEqual(BoardSummary.read(path: dir + "/board-summary.json")?.updatedAt.timeIntervalSince1970.rounded(.down), t.addingTimeInterval(2).timeIntervalSince1970.rounded(.down))
        loop.stop()
    }

    func testRequestsAreLeftAloneWhileAnotherProcessPolls() throws {
        let engine = Engine(client: GitHubClient(transport: MockTransport(), tokenSource: { "fake" }), history: History(path: dir + "/h.sqlite"), source: ManifestWatchSource(manifests: []))
        let other = try XCTUnwrap(AgentLock.tryAcquire(path: dir + "/agent.lock"))
        try CLIRequestQueue<AckRequest>(directory: dir + "/ack-requests").enqueue(AckRequest(keys: ["k"]))
        XCTAssertFalse(MacHostLoop(engine: engine, supportDir: dir).step())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir + "/ack-requests").count, 1)
        other.release()
    }

    // MARK: launchctl guard

    func testInstallRefusesWithoutWBLaunchctlUnderTest() throws {
        let e = env(launchctl: nil)
        XCTAssertThrowsError(try DaemonCLI.launchctlPath(e)) { XCTAssertEqual($0 as? DaemonCLI.Failure, .launchctlRefused) }
        XCTAssertThrowsError(try DaemonCLI.install(e, agent: try fakeAgent())) { XCTAssertEqual($0 as? DaemonCLI.Failure, .launchctlRefused) }
        XCTAssertThrowsError(try DaemonCLI.uninstall(e))
        XCTAssertThrowsError(try DaemonCLI.status(e))
        XCTAssertFalse(FileManager.default.fileExists(atPath: e.plistPath), "nothing was written")
        XCTAssertEqual(DaemonCLI.main(["install", "--agent", try fakeAgent()], environment: e), 1)
        // outside a test the system launchctl is the default; the override always wins
        XCTAssertEqual(try DaemonCLI.launchctlPath(env(launchctl: nil, test: false)), "/bin/launchctl")
        XCTAssertEqual(try DaemonCLI.launchctlPath(env(launchctl: "/x/fake")), "/x/fake")
        XCTAssertTrue(DaemonCLI.Environment.isUnderTest(ProcessInfo.processInfo.environment), "this process is recognised as a test")
    }

    func testWBTestWithoutLaunchAgentsDirRefusesInstall() throws {
        let lc = try fakeLaunchctl()
        // WB_TEST=1 and a stand-in launchctl, but no WB_LAUNCH_AGENTS_DIR: the real ~/Library/LaunchAgents must not be touched
        let e = DaemonCLI.Environment.current(["WB_TEST": "1", "WB_LAUNCHCTL": lc.path, "WB_AGENT_BIN": try fakeAgent()])
        XCTAssertTrue(e.underTest)
        XCTAssertFalse(e.launchAgentsDirExplicit)
        XCTAssertThrowsError(try DaemonCLI.install(e, agent: nil)) { XCTAssertEqual($0 as? DaemonCLI.Failure, .launchctlRefused) }
        XCTAssertEqual(DaemonCLI.main(["install"], environment: e), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lc.log), "launchctl was not run")
        // the real directory spelled out, or the real launchctl, is refused as well
        var real = env(launchctl: lc.path); real.launchAgentsDir = DaemonCLI.realLaunchAgentsDir
        XCTAssertThrowsError(try DaemonCLI.launchctlPath(real))
        XCTAssertThrowsError(try DaemonCLI.launchctlPath(env(launchctl: "/bin/launchctl")))
        // a user without WB_TEST and outside XCTest-like flags keeps the default
        XCTAssertFalse(DaemonCLI.Environment.current(["HOME": "/x"]).launchAgentsDirExplicit)
    }

    func testInstallWritesPlistAndBootstrapsThroughTheStandIn() throws {
        let lc = try fakeLaunchctl()
        let e = env(launchctl: lc.path)
        let agent = try fakeAgent()
        try DaemonCLI.install(e, agent: agent)
        let plist = try String(contentsOfFile: e.plistPath, encoding: .utf8)
        XCTAssertTrue(plist.contains("<string>\(DaemonCLI.label)</string>"))
        XCTAssertTrue(plist.contains("<string>\(agent)</string><string>run</string><string>--mac-host</string>"))
        XCTAssertTrue(plist.contains("<key>KeepAlive</key><true/>"))
        let calls = try String(contentsOfFile: lc.log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(calls, ["bootout gui/501/com.waitboard.agent", "bootstrap gui/501 \(e.plistPath)"])
        XCTAssertNoThrow(try PropertyListSerialization.propertyList(from: Data(plist.utf8), format: nil), "the plist parses")

        let s = try DaemonCLI.status(e)
        XCTAssertTrue(s.installed); XCTAssertTrue(s.loaded)

        try DaemonCLI.uninstall(e)
        XCTAssertFalse(FileManager.default.fileExists(atPath: e.plistPath))
        XCTAssertTrue(try String(contentsOfFile: lc.log, encoding: .utf8).hasSuffix("bootout gui/501/com.waitboard.agent\n"))
    }

    /// An agent that holds this Mac's relay identity leaves it behind when it is uninstalled: the command says so and says how to leave, and still does what it was asked.
    func testUninstallWarnsWhenTheAgentHoldsTheRelayIdentity() throws {
        let lc = try fakeLaunchctl()
        var e = env(launchctl: lc.path)
        var said: [String] = []
        e.warn = { said.append($0) }
        try DaemonCLI.install(e, agent: try fakeAgent())
        try DaemonCLI.uninstall(e)
        XCTAssertEqual(said, [], "no relay identity of the agent: nothing to warn about")
        XCTAssertNil(DaemonCLI.identityWarning(e))

        try FileManager.default.createDirectory(atPath: e.supportDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: e.supportDir + "/relay-identity.json.in-keychain", contents: Data("{}".utf8))
        try DaemonCLI.install(e, agent: try fakeAgent())
        XCTAssertEqual(DaemonCLI.main(["uninstall"], environment: e), 0, "the uninstall still happens")
        XCTAssertFalse(FileManager.default.fileExists(atPath: e.plistPath))
        let text = try XCTUnwrap(said.first)
        XCTAssertEqual(said.count, 1)
        for part in ["com.waitboard.relay.identity", "does not remove it", "Settings > Devices > Leave", "relay reset", "brew uninstall --zap"] {
            XCTAssertTrue(text.contains(part), part)
        }
        // an identity whose leave is still being removed counts as held as well
        try FileManager.default.removeItem(atPath: e.supportDir + "/relay-identity.json.in-keychain")
        XCTAssertNil(DaemonCLI.identityWarning(e))
        FileManager.default.createFile(atPath: e.supportDir + "/relay-identity.json.pending-destroy", contents: Data("{}".utf8))
        XCTAssertNotNil(DaemonCLI.identityWarning(e))
    }

    func testRestartKickstartsALoadedAgentAndRefusesWithoutAPlist() throws {
        let lc = try fakeLaunchctl()
        let e = env(launchctl: lc.path)
        XCTAssertThrowsError(try DaemonCLI.restart(e)) { XCTAssertEqual($0 as? DaemonCLI.Failure, .agentNotFound(DaemonCLI.label)) }
        try DaemonCLI.install(e, agent: try fakeAgent())
        try? FileManager.default.removeItem(atPath: lc.log)
        try DaemonCLI.restart(e)
        let calls = try String(contentsOfFile: lc.log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(calls, ["print gui/501/com.waitboard.agent", "kickstart -k gui/501/com.waitboard.agent"])
        XCTAssertEqual(DaemonCLI.main(["restart"], environment: e), 0)
        XCTAssertThrowsError(try DaemonCLI.restart(env(launchctl: nil))) { XCTAssertEqual($0 as? DaemonCLI.Failure, .launchctlRefused) }
    }

    func testRestartReportsALaunchctlFailure() throws {
        let e = env(launchctl: try fakeLaunchctl().path)
        try DaemonCLI.install(e, agent: try fakeAgent())
        let failing = env(launchctl: try fakeLaunchctl(status: 5).path)
        XCTAssertThrowsError(try DaemonCLI.restart(failing)) { guard case .launchctlFailed = $0 as? DaemonCLI.Failure else { return XCTFail("\($0)") } }
    }

    func testInstallReportsALaunchctlFailureAndMissingAgent() throws {
        let lc = try fakeLaunchctl(status: 5)
        XCTAssertThrowsError(try DaemonCLI.install(env(launchctl: lc.path), agent: try fakeAgent())) {
            guard case .launchctlFailed = $0 as? DaemonCLI.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try DaemonCLI.install(env(launchctl: lc.path), agent: dir + "/nope")) {
            guard case .agentNotFound = $0 as? DaemonCLI.Failure else { return XCTFail("\($0)") }
        }
    }
}
