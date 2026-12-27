// waitboard-agent: a headless device that polls GitHub for the other devices (relay DESIGN 8.1).
//   waitboard-agent leave                       revoke this agent and forget its identity
//   waitboard-agent run [--simulate mac|ios] [--github-api <url>] [--mac-host [--no-relay]]
//     --mac-host: run as the Mac's LaunchAgent (see `waitboard daemon install`): data under ~/Library/Application Support/WaitBoard/agent,
//     polls GitHub for the Mac and, once the app (or `relay import-keychain`) has handed the Mac's relay identity over in relay-identity.json (which the agent moves into its own Keychain item), runs the Mac's relay
//     (lease, views, pairing, shared preferences; docs/design/relay-in-agent.md). --no-relay forces the single-Mac poller.
//   waitboard-agent relay status | import-keychain
//   waitboard-agent pair '<link>'
//   waitboard-agent status
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif
import WaitBoardCore
import WaitBoardRelay
import WaitBoardHost
#if os(macOS)
import WaitBoardAgentIPC
import WaitBoardAgentRelay
#endif

func log(_ s: String) {
    let line = ISO8601DateFormatter().string(from: Date()) + " " + s + "\n"
    // `write(contentsOf:)` throws on a broken pipe; `write(_:)` raises an exception nothing can catch.
    try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
}

struct AgentConfig {
    var dataDir: String
    var name: String
    var githubAPI: String
    var pairingLink: String?
    var kind: DeviceKind
    var debug: Bool
    var macHost = false
    var noRelay = false

    init(arguments: [String], env: [String: String] = ProcessInfo.processInfo.environment) {
        dataDir = env["WB_DATA_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/data"
        name = env["WB_AGENT_NAME"].flatMap { $0.isEmpty ? nil : $0 } ?? ProcessInfo.processInfo.hostName
        githubAPI = env["WB_GITHUB_API"].flatMap { $0.isEmpty ? nil : $0 } ?? "https://api.github.com"
        pairingLink = env["WB_PAIRING_LINK"].flatMap { $0.isEmpty ? nil : $0 }
        debug = env["WB_LOG"] == "debug"
        kind = .agentVM
        var it = arguments.makeIterator()
        while let a = it.next() {
            switch a {
            case "--github-api": if let v = it.next() { githubAPI = v }
            case "--mac-host": macHost = true
            case "--no-relay": noRelay = true
            case "--simulate": if let v = it.next() { kind = v == "ios" ? .ios : .mac }
            default: break
            }
        }
        if macHost { dataDir = MacHost.agentDir }
    }
}

struct AgentStatus: Codable {
    var updatedAt: Date
    var deviceId: String
    var kind: String
    var leaseState: String
    var leaseEpoch: UInt64
    var holder: String?
    var degraded: Bool
    var lastPollAt: Date?
    var githubRequestsThisHour: Int
}

final class AgentDelegate: RelayRuntimeDelegate {
    func runtime(_ r: RelayRuntime, didApply view: EngineView, receivedAt: Date) {}
    func runtime(_ r: RelayRuntime, deliver event: NoticeEvent) {}   // an agent is never a target
    func runtime(_ r: RelayRuntime, awaySummary pass: Int, fail: Int) {}
}

func openStore(_ c: AgentConfig) throws -> FileKeyStore {
    try FileManager.default.createDirectory(atPath: c.dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let store = FileKeyStore(path: c.dataDir + "/identity.json")
    try store.secureDirectory()      // an existing directory keeps whatever mode it had otherwise
    return store
}

func pair(_ c: AgentConfig, link text: String, store: KeyStore) throws -> EnrolledDevice {
    let link = try PairingLink.parse(text)
    log("pairing with \(link.relayURL) (approve this agent on an owner device within 5 minutes; fingerprint \(try store.identity().fingerprint))")
    let model = c.kind == .agentVM ? "waitboard-agent" : "simulated"
    return try Enrollment.join(link: link, kind: c.kind, meta: DeviceMeta(name: c.name, model: model), store: store)
}

#if !os(macOS)
/// `--mac-host` on a platform without the Mac host runner: the unpaired single-machine poller, without IPC.
func runStandalone(_ c: AgentConfig) -> Never {
    try? FileManager.default.createDirectory(atPath: c.dataDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let history = History(path: c.dataDir + "/history.sqlite")
    let client = GitHubClient(tokens: GhCLIToken(), usage: UsageMeter(history: history), baseURL: c.githubAPI)
    let engine = Engine(client: client, history: history, prefs: PrefsStore.load(), source: LocalWatchSource())
    let loop = MacHostLoop(engine: engine)
    log("mac-host agent polling for this Mac against \(c.githubAPI) (no relay)")
    var stop = false
    signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main), intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    term.setEventHandler { stop = true }; intr.setEventHandler { stop = true }
    term.resume(); intr.resume()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue(label: "waitboard.agent").async {
        while !stop {
            if loop.step() { log("poll: requests this hour=\(engine.usedThisHour) interval=\(Int(engine.nextInterval())) s") }
            Thread.sleep(forTimeInterval: 1)
        }
        log("stopping")
        loop.stop()
        done.signal()
    }
    DispatchQueue.global().async { done.wait(); exit(0) }
    dispatchMain()
}
#endif

#if os(macOS)
/// The IPC endpoint of the 0.7.0 style paired agent (an agent-vm identity enrolled through `--mac-host`); the relay host of docs/design/relay-in-agent.md has its own.
func startPairedIPC(_ c: AgentConfig) -> AgentIPCService? {
    let statusPath = MacHostStatus.path(agentDir: c.dataDir)
    let facts: @Sendable () -> AgentFacts = {
        let m = FileManager.default.contents(atPath: statusPath).flatMap { try? WaitJSON.decoder.decode(MacHostStatus.self, from: $0) }
        return AgentFacts(pollCount: m?.pollCount, githubRequestsThisHour: m?.githubRequestsThisHour, relayPaired: true)
    }
    do {
        let service = try AgentIPCService(socketPath: AgentIPCPaths.socketPath(agentDir: c.dataDir), supportDir: MacHost.supportDir, facts: facts)
        try service.start()
        log("ipc: listening on \(service.socketPath)")
        return service
    } catch {
        log("ipc: not started (\(LogSafe.clean("\(error)")))")
        return nil
    }
}

func identityDescription(_ p: AgentIdentityStore.Presence) -> String {
    switch p {
    case .enrolled: return "enrolled (Keychain item \(AgentIdentityStore.service), or the hand-over file not yet moved into it)"
    case .none: return "none"
    case .unknown: return "unknown (the Keychain cannot be asked from this session)"
    }
}

/// `waitboard-agent relay status | import-keychain | reset`.
func relayCommand(_ args: [String]) -> Int32 {
    switch args.first {
    case "status":
        guard let reply = RelayControlClient().hello() else { print("the agent does not answer on \(RelayPaths.controlSocket())"); return 1 }
        print("relay: \(reply.state?.rawValue ?? "unknown"), agent pid \(reply.pid ?? 0), version \(reply.version ?? "?")")
        print("relay identity: \(identityDescription(AgentIdentityStore.standard(supportDir: MacHost.supportDir, log: { _ in }).presence()))")
        return 0
    case "import-keychain":
        // For a Mac whose relay was enrolled by an app that never moved it to the identity file. This is the one place the agent touches the Keychain, and only because
        // the user ran this command; macOS may ask once for the Keychain password. Refused while anything could still be running the relay from the old copy.
        if AgentLock.isRelayOwned() { print("a process holds the relay of this Mac (relay-owner.lock); quit WaitBoard.app or stop the agent first"); return 1 }
        if AgentRelayIntent.relayJSONIsFresh() { print("relay.json was written within the last minute: an app is still running the relay from the Keychain. Quit it first."); return 1 }
        if AgentIdentityStore.standard(supportDir: MacHost.supportDir, log: { _ in }).presence() == .enrolled { print("the agent already holds a relay identity for this Mac; nothing to import"); return 1 }
        guard let lock = AgentLock.tryAcquireRelayOwner() else { print("could not take relay-owner.lock"); return 1 }
        defer { lock.release() }
        do {
            switch try RelayMigration.run(from: KeychainKeyStore(service: Defaults.keychainPrefix() + "WaitBoard Relay", interaction: .allowed), identityPath: RelayPaths.identity()) {
            case .nothingToMigrate: print("the Keychain holds no relay enrollment for this Mac"); return 1
            case .migrated(let n): print("moved \(n) items to \(RelayPaths.identity()); the agent picks the relay up within a few seconds and moves the file into its own Keychain item"); return 0
            case .alreadyMigrated(let n): print("the identity file was already there (removed \(n) leftover Keychain items)"); return 0
            }
        } catch { print("could not import: \(LogSafe.clean("\(error)"))"); return 1 }
    case "reset":
        // The way out of an identity the agent refuses to open (a planted Keychain item, an incomplete one, a leave that could not finish): removes every trace of this Mac's
        // relay identity from the agent's Keychain items and files. It does not tell the relay: an owner device revokes this Mac by hand. A foreground command, so macOS may ask.
        guard let lock = AgentLock.tryAcquireRelayOwner() else { print("a process runs the relay of this Mac (relay-owner.lock); stop the background service and quit WaitBoard.app first"); return 1 }
        defer { lock.release() }
        let store = AgentIdentityStore.standard(supportDir: MacHost.supportDir, interaction: .allowed, log: { print($0) })
        guard store.destroyAll() else { print("not everything could be removed (see above); run this again, or remove the Keychain items of service \(AgentIdentityStore.service) in Keychain Access"); return 1 }
        RelayOwnerInfo.remove()
        try? FileManager.default.removeItem(atPath: RelayPaths.relayJSON())
        print("the relay identity of this Mac is removed; set the relay up again in Settings > Devices. An owner device should revoke the old entry of this Mac")
        return 0
    default:
        print("usage: waitboard-agent relay status | import-keychain | reset"); return 64
    }
}
#endif

func run(_ c: AgentConfig) throws {
    let store = try openStore(c)
    var enrolled = try Enrollment.restore(store: store)
    if enrolled == nil, c.macHost, c.pairingLink == nil {
        #if os(macOS)
        MacHostRunner(MacHostConfig(githubAPI: c.githubAPI, noRelay: c.noRelay, log: { log($0) })).run()
        #else
        runStandalone(c)
        #endif
    }
    if enrolled == nil {
        guard let link = c.pairingLink else { log("not paired: set WB_PAIRING_LINK or run `waitboard-agent pair <link>`"); exit(2) }
        enrolled = try pair(c, link: link, store: store)
        log("paired as \(enrolled!.config.deviceId)")
    }
    guard let device = enrolled else { exit(2) }
    let session = try device.session(store: store)
    let tokens = PATTokenProvider()
    if tokens.token() == nil { log("warning: no GH_TOKEN or GH_TOKEN_FILE; GitHub requests will fail") }
    let client = GitHubClient(tokens: tokens, baseURL: c.githubAPI)
    let engine = Engine(client: client, history: History(path: c.dataDir + "/history.sqlite"), source: ManifestWatchSource(manifests: []))
    engine.mode = .follower
    let delegate = AgentDelegate()
    let runtime = RelayRuntime(session: session, engine: engine, kind: device.config.kind, conditions: { DeviceConditions.agent })
    runtime.delegate = delegate
    runtime.log = { log($0) }
    runtime.start()
    log("agent \(device.config.deviceId) (\(device.config.kind.rawValue)) running against \(device.config.relayURL)")

    var stop = false
    signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main), intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    term.setEventHandler { stop = true }; intr.setEventHandler { stop = true }
    term.resume(); intr.resume()

    #if os(macOS)
    let ipc = c.macHost ? startPairedIPC(c) : nil
    #endif
    var lastState = ""
    let statusPath = c.dataDir + "/agent-status.json"
    // everything runs on this one serial queue; the main queue only listens for signals
    let queue = DispatchQueue(label: "waitboard.agent")
    let done = DispatchSemaphore(value: 0)
    queue.async {
        var lastPoll: Date?
        var lastPolledAt: Date?
        var hostLock: AgentLock?
        var hostStateAt: Date?
        while !stop {
            runtime.tick()
            let st = runtime.status
            if c.macHost {
                // paired: the app yields only while this agent is the lease holder AND has published a state it polled itself
                if st.state == .holder {
                    if let p = engine.polledAtDate, p != hostStateAt {
                        hostStateAt = p
                        try? engine.waitState().write(path: MacHost.supportDir + "/state.json")
                        try? engine.boardSummary(previous: BoardSummary.read(path: MacHost.supportDir + "/board-summary.json")).write(path: MacHost.supportDir + "/board-summary.json")
                        #if os(macOS)
                        ipc?.tick()
                        #endif
                    }
                    if hostStateAt != nil, hostLock == nil { hostLock = AgentLock.tryAcquire() }
                    if hostLock != nil { try? AgentPresence(pid: ProcessInfo.processInfo.processIdentifier, updatedAt: Date()).write() }
                } else if hostLock != nil || hostStateAt != nil {
                    hostLock?.release(); hostLock = nil; hostStateAt = nil
                    AgentPresence.remove()
                }
            }
            let line = "\(st.state.rawValue) epoch=\(st.leaseEpoch) holder=\(LogSafe.clean(st.holder ?? "-"))"
            if line != lastState { log("lease: \(line)"); lastState = line }
            if let p = engine.polledAtDate, p != lastPolledAt {
                lastPolledAt = p; lastPoll = p
                let used = engine.usedThisHour
                log("poll: requests this hour=\(used) interval=\(Int(engine.nextInterval())) s mode=\(engine.mode.rawValue)")
            }
            let s = AgentStatus(updatedAt: Date(), deviceId: device.config.deviceId, kind: device.config.kind.rawValue, leaseState: st.state.rawValue, leaseEpoch: st.leaseEpoch,
                                holder: st.holder, degraded: st.degraded, lastPollAt: lastPoll, githubRequestsThisHour: engine.usedThisHour)
            if let d = try? JSONEncoder().encode(s) { try? d.write(to: URL(fileURLWithPath: statusPath), options: .atomic) }
            Thread.sleep(forTimeInterval: 1)
        }
        log("stopping: releasing the lease")
        if c.macHost { hostLock?.release(); AgentPresence.remove() }
        #if os(macOS)
        ipc?.stop()
        #endif
        runtime.shutdown()
        done.signal()
    }
    DispatchQueue.global().async { done.wait(); exit(0) }
    dispatchMain()
}

// A client that hung up (before it was accepted, or before its answer) must cost a failed write, never the
// process. A handler, not SIG_IGN: child processes start with the default again.
signal(SIGPIPE) { _ in }

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "run"
let config = AgentConfig(arguments: args)
KeychainAccessLog.sink = { log($0) }      // one line before every Keychain call that may prompt (only `relay import-keychain` and `relay reset` make any)
do {
    switch command {
    case "run":
        #if os(macOS)
        KeychainUI.forbidForThisProcess()      // the background service never puts up a Keychain dialog (`relay import-keychain` is the one command that may)
        #endif
        try run(config)
    case "pair":
        guard args.count >= 2 else { log("usage: waitboard-agent pair '<link>'"); exit(64) }
        let store = try openStore(config)
        if let existing = try Enrollment.restore(store: store) { log("already paired as \(existing.config.deviceId)"); exit(0) }
        let device = try pair(config, link: args[1], store: store)
        log("paired as \(device.config.deviceId)")
    case "leave":
        // revoke this agent on the relay (the relay then asks an owner to rotate the vault key) and forget the identity
        let store = try openStore(config)
        guard let device = try Enrollment.restore(store: store) else { log("not paired"); exit(0) }
        let session = try device.session(store: store)
        // the identity is forgotten whether or not the relay took the declaration (a signed one left behind could revoke an honest agent later)
        let failure = try session.leaveRelay(client: RelayHTTPClient(baseURL: device.config.relayURL, identity: session.identity), store: store)
        if let failure {
            log("could not sign out at the relay (\((failure as? RelayAPIError)?.logText ?? LogSafe.clean("\(failure)"))); the local identity of \(device.config.deviceId) is removed anyway. An owner device revokes it by hand")
            exit(1)
        }
        log("revoked \(device.config.deviceId) and removed the local identity; an owner device rotates the vault key")
    case "relay":
        #if os(macOS)
        exit(relayCommand(Array(args.dropFirst())))
        #else
        log("relay commands are for the Mac host agent"); exit(64)
        #endif
    case "status":
        // without --mac-host the Mac host agent's own status file is the fallback
        var path = config.dataDir + "/agent-status.json"
        if !FileManager.default.fileExists(atPath: path) { path = MacHost.agentDir + "/agent-status.json" }
        if let d = FileManager.default.contents(atPath: path), let m = try? WaitJSON.decoder.decode(MacHostStatus.self, from: d), m.mode == "standalone" {
            print("mac-host agent pid \(m.pid), no relay\nlast poll \(m.lastPollAt.map { "\($0)" } ?? "never"), polls \(m.pollCount), requests this hour \(m.githubRequestsThisHour)")
        } else if let d = FileManager.default.contents(atPath: path), let s = try? JSONDecoder().decode(AgentStatus.self, from: d) {
            print("device \(s.deviceId) (\(s.kind))\nlease \(s.leaseState) epoch \(s.leaseEpoch) holder \(LogSafe.clean(s.holder ?? "-"))\nlast poll \(s.lastPollAt.map { "\($0)" } ?? "never"), requests this hour \(s.githubRequestsThisHour)")
        } else { print("no status yet (the agent has not run)") }
    default: log("unknown command \(command)"); exit(64)
    }
} catch {
    log("error: \((error as? RelayAPIError)?.logText ?? LogSafe.clean("\(error)"))")
    exit(1)
}
