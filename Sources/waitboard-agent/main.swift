// waitboard-agent: a headless device that polls GitHub for the other devices (relay DESIGN 8.1).
//   waitboard-agent leave                       revoke this agent and forget its identity
//   waitboard-agent run [--simulate mac|ios] [--github-api <url>]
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

func log(_ s: String) {
    let line = ISO8601DateFormatter().string(from: Date()) + " " + s + "\n"
    FileHandle.standardError.write(Data(line.utf8))
}

struct AgentConfig {
    var dataDir: String
    var name: String
    var githubAPI: String
    var pairingLink: String?
    var kind: DeviceKind
    var debug: Bool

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
            case "--simulate": if let v = it.next() { kind = v == "ios" ? .ios : .mac }
            default: break
            }
        }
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

func run(_ c: AgentConfig) throws {
    let store = try openStore(c)
    var enrolled = try Enrollment.restore(store: store)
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

    var lastState = ""
    let statusPath = c.dataDir + "/agent-status.json"
    // everything runs on this one serial queue; the main queue only listens for signals
    let queue = DispatchQueue(label: "waitboard.agent")
    let done = DispatchSemaphore(value: 0)
    queue.async {
        var lastPoll: Date?
        var lastPolledAt: Date?
        while !stop {
            runtime.tick()
            let st = runtime.status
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
        runtime.shutdown()
        done.signal()
    }
    DispatchQueue.global().async { done.wait(); exit(0) }
    dispatchMain()
}

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "run"
let config = AgentConfig(arguments: args)
do {
    switch command {
    case "run": try run(config)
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
    case "status":
        let path = config.dataDir + "/agent-status.json"
        if let d = FileManager.default.contents(atPath: path), let s = try? JSONDecoder().decode(AgentStatus.self, from: d) {
            print("device \(s.deviceId) (\(s.kind))\nlease \(s.leaseState) epoch \(s.leaseEpoch) holder \(LogSafe.clean(s.holder ?? "-"))\nlast poll \(s.lastPollAt.map { "\($0)" } ?? "never"), requests this hour \(s.githubRequestsThisHour)")
        } else { print("no status yet (the agent has not run)") }
    default: log("unknown command \(command)"); exit(64)
    }
} catch {
    log("error: \((error as? RelayAPIError)?.logText ?? LogSafe.clean("\(error)"))")
    exit(1)
}
