import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardRelay

final class RelayControlPureTests: XCTestCase {
    func testNoticeRingFirstReadSkipsHistoryAndLaterReadsGetTheRest() {
        var ring = NoticeRing()
        let n: (String) -> Notice = { Notice(id: $0, kind: .ciFailed, title: "t", body: "b", actionTitle: nil, actionURL: nil, rowKey: nil, passCount: 0, failCount: 1) }
        ring.append([n("a"), n("b")])
        let first = ring.since(nil)
        XCTAssertEqual(first.notices, [], "a first read does not replay what happened before the app looked")
        XCTAssertEqual(first.last, 2)
        ring.append([n("c")])
        XCTAssertEqual(ring.since(first.last).notices.map(\.id), ["c"])
        XCTAssertEqual(ring.since(0).notices.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(ring.since(3).notices, [])
    }

    func testNoticeRingIsBounded() {
        var ring = NoticeRing()
        for i in 0..<(NoticeRing.capacity + 20) {
            ring.append([Notice(id: "n\(i)", kind: .summary, title: "", body: "", actionTitle: nil, actionURL: nil, rowKey: nil, passCount: 0, failCount: 0)])
        }
        let all = ring.since(0).notices
        XCTAssertEqual(all.count, NoticeRing.capacity)
        XCTAssertEqual(all.last?.id, "n\(NoticeRing.capacity + 19)")
        XCTAssertEqual(all.first?.id, "n20")
    }

    func testNoticesSurviveTheWire() throws {
        let n = Notice(id: "x", kind: .trainStalled, title: "T", body: "B", actionTitle: "Open", actionURL: "https://example.com", rowKey: "r", passCount: 1, failCount: 2)
        let back = try JSONDecoder().decode(RemoteNotice.self, from: JSONEncoder().encode(RemoteNotice(n)))
        XCTAssertEqual(back.notice, n)
        var unknown = RemoteNotice(n); unknown.kind = "from-the-future"
        XCTAssertNil(unknown.notice, "a kind this build does not know is dropped, not shown wrongly")
    }

    func testIntentTable() {
        typealias I = AgentRelayIntent
        XCTAssertEqual(I.decide(identityEnrolled: true, enrolledElsewhere: false, noRelay: false), .runRelay)
        XCTAssertEqual(I.decide(identityEnrolled: true, enrolledElsewhere: true, noRelay: false), .runRelay)
        XCTAssertEqual(I.decide(identityEnrolled: false, enrolledElsewhere: true, noRelay: false), .idleUnmigrated, "never poll beside an app that may be the holder")
        XCTAssertEqual(I.decide(identityEnrolled: false, enrolledElsewhere: false, noRelay: false), .standalone)
        XCTAssertEqual(I.decide(identityEnrolled: true, enrolledElsewhere: true, noRelay: true), .standalone, "--no-relay always wins")
    }

    /// A `relay.json` nobody has written to for a long time is a leftover, not an app that runs the relay: it must not keep the agent in `unmigrated` for ever.
    func testAStaleRelayJSONDoesNotKeepTheAgentIdle() throws {
        let dir = NSTemporaryDirectory() + "wb-stale-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        XCTAssertFalse(AgentRelayIntent.enrolledElsewhere(supportDir: dir), "no file")
        try Data("{\"mode\":\"relay\"}".utf8).write(to: URL(fileURLWithPath: RelayPaths.relayJSON(supportDir: dir)))
        XCTAssertTrue(AgentRelayIntent.enrolledElsewhere(supportDir: dir), "fresh and relay")
        XCTAssertTrue(AgentRelayIntent.enrolledElsewhere(supportDir: dir, now: Date().addingTimeInterval(AgentRelayIntent.enrolledElsewhereFreshness - 30)))
        XCTAssertFalse(AgentRelayIntent.enrolledElsewhere(supportDir: dir, now: Date().addingTimeInterval(AgentRelayIntent.enrolledElsewhereFreshness + 30)), "left over")
        try Data("{\"mode\":\"standalone\"}".utf8).write(to: URL(fileURLWithPath: RelayPaths.relayJSON(supportDir: dir)))
        XCTAssertFalse(AgentRelayIntent.enrolledElsewhere(supportDir: dir), "fresh but not a relay")
    }

    func testTheAppCountsAsPresentOnlyWhileItFetchesNotices() {
        var t = NoticeConsumerTracker()
        let now = Date()
        XCTAssertFalse(t.isPresent(now: now), "nobody has fetched yet")
        t.fetched(at: now)
        XCTAssertTrue(t.isPresent(now: now.addingTimeInterval(NoticeConsumerTracker.window - 1)))
        XCTAssertFalse(t.isPresent(now: now.addingTimeInterval(NoticeConsumerTracker.window + 1)), "the app quit: the Mac stops taking notices")
    }

    /// The app polls for itself whenever the agent does not: `unmigrated` and `waiting` look at nothing.
    func testWhichAgentStatesPollForThisMac() {
        XCTAssertTrue(AgentRelayState.agentPolls(.owner))
        XCTAssertTrue(AgentRelayState.agentPolls(.standalone))
        XCTAssertTrue(AgentRelayState.agentPolls(nil), "an agent without a control answer is an older one that polls on its own")
        XCTAssertFalse(AgentRelayState.agentPolls(.unmigrated))
        XCTAssertFalse(AgentRelayState.agentPolls(.waiting))
    }

    func testRelayJSONHints() throws {
        let dir = NSTemporaryDirectory() + "wb-hint-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        XCTAssertFalse(AgentRelayIntent.relayJSONSaysRelay(supportDir: dir))
        XCTAssertFalse(AgentRelayIntent.relayJSONIsFresh(supportDir: dir))
        try Data("{\"mode\":\"relay\",\"device\":\"d\"}".utf8).write(to: URL(fileURLWithPath: RelayPaths.relayJSON(supportDir: dir)))
        XCTAssertTrue(AgentRelayIntent.relayJSONSaysRelay(supportDir: dir))
        XCTAssertTrue(AgentRelayIntent.relayJSONIsFresh(supportDir: dir))
        XCTAssertFalse(AgentRelayIntent.relayJSONIsFresh(supportDir: dir, now: Date().addingTimeInterval(120)))
        try Data("{\"mode\":\"standalone\"}".utf8).write(to: URL(fileURLWithPath: RelayPaths.relayJSON(supportDir: dir)))
        XCTAssertFalse(AgentRelayIntent.relayJSONSaysRelay(supportDir: dir))
    }

    func testServiceOnlyActsForTheOwner() {
        var performed: [String] = []
        var state = AgentRelayState.waiting
        let service = RelayControlService(RelayControlService.Hooks(
            state: { state }, model: { RelayModelSnapshot(RelayModel()) }, perform: { n, _ in performed.append(n); return n != "bogus" },
            setViewing: { _ in }, adopt: {}, notices: { _ in ([], 0) }, prefsRevision: { 7 }))
        XCTAssertEqual(service.handle(RelayControlRequest(op: "hello")).state, .waiting)
        XCTAssertFalse(service.handle(RelayControlRequest(op: "model")).ok)
        XCTAssertFalse(service.handle(RelayControlRequest(op: "act", name: "leave")).ok)
        XCTAssertEqual(performed, [], "a non-owner never runs an action")
        state = .owner
        XCTAssertTrue(service.handle(RelayControlRequest(op: "act", name: "leave")).ok)
        XCTAssertFalse(service.handle(RelayControlRequest(op: "act", name: "bogus")).ok)
        XCTAssertEqual(service.handle(RelayControlRequest(op: "model")).prefsRevision, 7)
        XCTAssertFalse(service.handle(RelayControlRequest(op: "nonsense")).ok)
    }

    func testSnapshotRoundTripAndOnlyChangesAreApplied() throws {
        let m = RelayModel()
        m.configured = true; m.statusLine = "Polling GitHub: this Mac"; m.pollHere = false; m.notifyOn = .allDevices; m.busy = true; m.error = "e"
        m.devices = [RelayDeviceRow(id: "d1", name: "Mac", kind: "mac", state: "Polling", isSelf: true, canRevoke: false)]
        m.pendingClaim = PendingClaim(name: "iPhone", kind: "ios", fingerprint: "ab")
        m.pairingExpires = Date(timeIntervalSince1970: 1_800_000_000)
        m.cloud = CloudAgentRow(offered: true, enabled: true, state: .unknown("weird"))
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let snap = try dec.decode(RelayModelSnapshot.self, from: try enc.encode(RelayModelSnapshot(m)))
        let other = RelayModel()
        var changes = 0
        other.onWillChange = { changes += 1 }
        snap.apply(to: other)
        XCTAssertEqual(RelayModelSnapshot(other), RelayModelSnapshot(m))
        XCTAssertEqual(other.cloud?.state, .unknown("weird"))
        let first = changes
        XCTAssertGreaterThan(first, 0)
        snap.apply(to: other)
        XCTAssertEqual(changes, first, "applying the same snapshot again announces nothing to SwiftUI")
    }

    func testEveryPageActionHasAName() {
        let m = RelayModel()
        var got: [String] = []
        m.setUp = { u, s, n in got.append("setUp:\(u):\(s):\(n)") }
        m.join = { l, n in got.append("join:\(l):\(n)") }
        m.setSyncing = { got.append("syncing:\($0)") }
        m.setPollHere = { got.append("pollHere:\($0)") }
        m.setNotifyOn = { got.append("notifyOn:\($0.rawValue)") }
        m.revoke = { got.append("revoke:\($0)") }
        m.confirmRevocation = { got.append("confirm:\($0)") }
        m.leave = { got.append("leave") }
        m.startPairing = { got.append("start") }
        m.cancelPairing = { got.append("cancel") }
        m.approvePairing = { got.append("approve:\($0)") }
        m.rejectPairing = { got.append("reject") }
        m.enableCloudAgent = { got.append("enable:\($0)") }
        m.disableCloudAgent = { got.append("disable") }
        let calls: [(String, [String: String])] = [
            ("setUp", ["url": "u", "secret": "s", "name": "n"]), ("join", ["link": "l", "name": "n"]), ("setSyncing", ["on": "1"]), ("setPollHere", ["on": "0"]),
            ("setNotifyOn", ["value": "allDevices"]), ("revoke", ["id": "x"]), ("confirmRevocation", ["id": "y"]), ("leave", [:]), ("startPairing", [:]),
            ("cancelPairing", [:]), ("approvePairing", ["fingerprint": "fp"]), ("rejectPairing", [:]), ("enableCloudAgent", ["token": "t"]), ("disableCloudAgent", [:]),
        ]
        for (name, args) in calls { XCTAssertTrue(RelayModelActions.invoke(name, args: args, on: m), name) }
        XCTAssertEqual(got, ["setUp:u:s:n", "join:l:n", "syncing:true", "pollHere:false", "notifyOn:allDevices", "revoke:x", "confirm:y", "leave", "start", "cancel", "approve:fp", "reject", "enable:t", "disable"])
        XCTAssertFalse(RelayModelActions.invoke("setNotifyOn", args: ["value": "nope"], on: m))
        XCTAssertFalse(RelayModelActions.invoke("approvePairing", args: [:], on: m), "an approval that names no fingerprint is refused")
        XCTAssertFalse(RelayModelActions.invoke("rm -rf", args: [:], on: m))
    }
}

#if canImport(Darwin)
final class RelayControlSocketTests: XCTestCase {
    private var dir = ""
    override func setUp() {
        dir = NSTemporaryDirectory() + "wbc-" + String(UUID().uuidString.prefix(8))
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }
    private var path: String { dir + "/c.sock" }

    private func service(epoch: String = "e1", state: @escaping () -> AgentRelayState = { .owner }, model: RelayModel = RelayModel(), notices: @escaping (Int?) -> ([RemoteNotice], Int) = { _ in ([], 0) },
                         revision: @escaping () -> Int = { 0 }, perform: @escaping (String, [String: String]) -> Bool = { _, _ in true }, viewing: @escaping (Bool) -> Void = { _ in },
                         adopt: @escaping () -> Void = {}) -> RelayControlService {
        RelayControlService(RelayControlService.Hooks(state: state, model: { RelayModelSnapshot(model) }, perform: perform, setViewing: viewing, adopt: adopt, notices: notices, prefsRevision: revision), epoch: epoch)
    }

    func testRoundTripOverTheSocket() throws {
        var adopted = 0
        let server = RelayControlServer(path: path, handler: service(adopt: { adopted += 1 }).handle)
        try server.start()
        defer { server.stop() }
        let client = RelayControlClient(path: path)
        XCTAssertEqual(client.hello()?.state, .owner)
        XCTAssertEqual(try client.send(RelayControlRequest(op: "adopt")).state, .owner)
        XCTAssertEqual(adopted, 1)
        // several requests, one connection each, from several threads
        DispatchQueue.concurrentPerform(iterations: 20) { _ in XCTAssertEqual(client.hello()?.pid, ProcessInfo.processInfo.processIdentifier) }
    }

    func testTheSocketIsPrivate() throws {
        let server = RelayControlServer(path: path, handler: service().handle)
        try server.start()
        defer { server.stop() }
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testNoAgentIsAnOrdinaryAnswer() {
        XCTAssertNil(RelayControlClient(path: path).hello())
        XCTAssertThrowsError(try RelayControlClient(path: path).send(RelayControlRequest(op: "hello")))
    }

    func testAStaleSocketFileIsReplacedAndALiveOneIsNot() throws {
        FileManager.default.createFile(atPath: path, contents: nil)       // a leftover nobody listens on
        let first = RelayControlServer(path: path, handler: service().handle)
        try first.start()
        let second = RelayControlServer(path: path, handler: service().handle)
        XCTAssertThrowsError(try second.start()) { XCTAssertEqual($0 as? RelayControlError, .alreadyServing) }
        XCTAssertNotNil(RelayControlClient(path: path).hello(), "the first server is untouched")
        first.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testGarbageIsAnsweredWithoutHurtingTheServer() throws {
        let server = RelayControlServer(path: path, handler: service().handle)
        try server.start()
        defer { server.stop() }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in for (i, b) in bytes.enumerated() { raw[i] = b } }
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        XCTAssertEqual(rc, 0)
        let junk = Array("this is not json\n".utf8)
        XCTAssertEqual(send(fd, junk, junk.count, 0), junk.count)
        var buf = [UInt8](repeating: 0, count: 512)
        let n = recv(fd, &buf, buf.count, 0)
        XCTAssertGreaterThan(n, 0)
        XCTAssertTrue(String(decoding: buf[0..<n], as: UTF8.self).contains("bad request"))
        XCTAssertNotNil(RelayControlClient(path: path).hello())
    }

    func testTooLongAPathIsRefused() {
        let server = RelayControlServer(path: dir + "/" + String(repeating: "x", count: 120) + ".sock", handler: service().handle)
        XCTAssertThrowsError(try server.start()) { XCTAssertEqual($0 as? RelayControlError, .socketPathTooLong) }
    }

    // MARK: RelayRemote against a live server

    private func spin(_ seconds: TimeInterval, until done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    func testRemoteMirrorsTheAgentsPageAndForwardsActions() throws {
        let agentModel = RelayModel()
        agentModel.configured = true; agentModel.statusLine = "Polling GitHub: Studio"
        agentModel.devices = [RelayDeviceRow(id: "d", name: "Studio", kind: "mac", state: "Polling", isSelf: true, canRevoke: false)]
        var performed: [(String, [String: String])] = []
        var viewingSeen: [Bool] = []
        var revision = 3
        let notice = Notice(id: "n1", kind: .ciFailed, title: "Build failed", body: "x", actionTitle: nil, actionURL: nil, rowKey: nil, passCount: 0, failCount: 1)
        // the first read (no cursor) only learns where the ring is; the next one gets the notice that arrived since
        let server = RelayControlServer(path: path, handler: service(model: agentModel, notices: { after in
            guard let after else { return ([], 1) }
            return (after < 2 ? [RemoteNotice(notice)] : [], 2)
        }, revision: { revision }, perform: { performed.append(($0, $1)); return true }, viewing: { viewingSeen.append($0) }).handle)
        try server.start()
        defer { server.stop() }

        let page = RelayModel()
        let remote = RelayRemote(client: RelayControlClient(path: path), model: page)
        remote.interval = 0.2
        var prefsReloads = 0
        var delivered: [Notice] = []
        remote.onPrefsChanged = { prefsReloads += 1 }
        remote.onNotices = { delivered += $0 }
        remote.start()
        defer { remote.stop() }
        spin(5) { page.configured && page.managedByAgent }
        XCTAssertTrue(page.configured)
        XCTAssertTrue(page.managedByAgent)
        XCTAssertEqual(page.statusLine, "Polling GitHub: Studio")
        XCTAssertEqual(page.devices.map(\.name), ["Studio"])
        XCTAssertEqual(prefsReloads, 0, "the first read only learns the revision")
        spin(5) { !delivered.isEmpty }
        XCTAssertEqual(delivered.map(\.id), ["n1"], "a notice is handed over once")

        // an action on the page reaches the agent by name
        page.revoke("phone")
        page.setPollHere(false)
        spin(5) { performed.count >= 2 }
        XCTAssertEqual(performed.map(\.0), ["revoke", "setPollHere"])
        XCTAssertEqual(performed.first?.1, ["id": "phone"])
        XCTAssertEqual(performed.last?.1, ["on": "0"])

        // the agent changed its preferences: the app reloads; new notices are handed over once
        revision = 4
        spin(5) { prefsReloads == 1 }
        XCTAssertEqual(prefsReloads, 1)
        remote.setViewing(true)
        spin(5) { viewingSeen.contains(true) }
        XCTAssertTrue(viewingSeen.contains(true))
        remote.stop()
        spin(2) { !page.managedByAgent }
        XCTAssertFalse(page.managedByAgent)
    }

    /// After a hand over the first read starts at the agent's first entry; a ring that starts over (the agent restarted) is read from its beginning again.
    func testNoticesAreReadFromTheCursorTheCoordinatorGaveAndFromZeroAfterARestart() throws {
        var asked: [Int?] = []
        var last = 5
        let server = RelayControlServer(path: path, handler: service(notices: { after in asked.append(after); return ([], last) }).handle)
        try server.start()
        defer { server.stop() }
        let remote = RelayRemote(client: RelayControlClient(path: path), model: RelayModel())
        remote.interval = 0.1
        remote.start(noticesAfter: 0)
        defer { remote.stop() }
        spin(5) { asked.count >= 2 }
        XCTAssertEqual(asked.first, .some(0), "a hand over reads the new owner's ring from its first entry")
        XCTAssertEqual(asked[1], .some(5), "then from where the last read ended")
        last = 1                                    // the agent restarted: its ring starts again
        let before = asked.count
        spin(5) { asked.count >= before + 3 }
        XCTAssertTrue(asked.dropFirst(before).contains(0), "the app starts over instead of waiting for the new ring to pass the old cursor")
    }

    /// A restarted agent has a new epoch. Its ring may already be longer than the old cursor, so the sequence numbers alone cannot show the restart; the epoch does.
    func testANewEpochRestartsTheReadEvenWhenTheNewRingIsLonger() throws {
        var asked: [Int?] = []
        var current = service(epoch: "run-1", notices: { after in asked.append(after); return ([], 5) })
        let server = RelayControlServer(path: path, handler: { current.handle($0) })
        try server.start()
        defer { server.stop() }
        let remote = RelayRemote(client: RelayControlClient(path: path), model: RelayModel())
        remote.interval = 0.1
        remote.start(noticesAfter: 0)
        defer { remote.stop() }
        spin(5) { asked.count >= 3 }
        XCTAssertEqual(Array(asked.prefix(2)), [0, 5], "the cursor follows the ring")
        let before = asked.count
        current = service(epoch: "run-2", notices: { after in asked.append(after); return ([], 9) })      // restarted, and already past the old cursor
        spin(5) { asked.dropFirst(before).contains(0) }
        XCTAssertTrue(asked.dropFirst(before).contains(0), "a new epoch means read from 0 although 9 is not below 5")
        spin(5) { asked.last == 9 }
        XCTAssertEqual(asked.last, .some(9), "and then on from the new ring's end")
    }

    /// Mirroring the agent keeps App Nap away from the read loop, and lets go when it stops.
    func testTheReadLoopHoldsAnActivityWhileItRuns() throws {
        let remote = RelayRemote(client: RelayControlClient(path: path), model: RelayModel())
        XCTAssertFalse(remote.holdsActivity)
        remote.interval = 5
        remote.start()
        XCTAssertTrue(remote.holdsActivity)
        remote.start()
        XCTAssertTrue(remote.holdsActivity, "a second start does not stack another one")
        remote.stop()
        XCTAssertFalse(remote.holdsActivity)
    }

    /// A folder that already exists (older build, or somebody else's mkdir) is tightened to 0700, not trusted.
    func testTheSocketFolderIsForcedToOwnerOnly() throws {
        let folder = dir + "/agent"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let server = RelayControlServer(path: folder + "/c.sock", handler: service().handle)
        try server.start()
        defer { server.stop() }
        let mode = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? Int)
        XCTAssertEqual(mode & 0o777, 0o700)
        let sockMode = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: folder + "/c.sock")[.posixPermissions] as? Int)
        XCTAssertEqual(sockMode & 0o777, 0o600)
    }

    func testARefusedActionShowsTheAgentsReasonAndAMissingAgentShowsOurOwnSentence() throws {
        let page = RelayModel()
        let owner = service(state: { .waiting })
        let server = RelayControlServer(path: path, handler: owner.handle)
        try server.start()
        let remote = RelayRemote(client: RelayControlClient(path: path), model: page)
        remote.interval = 5
        remote.start()
        defer { remote.stop() }
        spin(5) { page.managedByAgent }
        page.leave()
        spin(5) { page.error != nil }
        XCTAssertEqual(page.error, "the agent does not run the relay")
        server.stop()
        page.error = nil
        page.leave()
        spin(5) { page.error != nil }
        XCTAssertEqual(page.error, L("The background service did not answer."))
    }
}
#endif
