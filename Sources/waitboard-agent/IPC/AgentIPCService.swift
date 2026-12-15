// The agent's local IPC endpoint: LilasIPC protocol 1.0 on a Unix socket in the agent's own 0700 directory.
// Read level (hello, capabilities, status, subscribe, config.get) is served to the owner's processes; the write actions need a verified
// peer or a pairing token, and with the default policy below nobody has either, so they stay closed until a peer gate is wired in.
#if os(macOS)
import Foundation
import LilasIPC
import LilasIPCServer
import WaitBoardCore
import WaitBoardHost

public enum AgentIPCPaths {
    #if DEBUG
    public static let isDebugBuild = true
    #else
    public static let isDebugBuild = false
    #endif

    /// `<agent dir>/waitboard-agent.sock`. `WB_IPC_SOCKET` replaces it in debug builds only (the directory must still be 0700); a release build ignores it.
    public static func socketPath(agentDir: String = MacHost.agentDir, env: [String: String] = ProcessInfo.processInfo.environment, isDebug: Bool = isDebugBuild) -> String {
        if isDebug, let o = env["WB_IPC_SOCKET"], !o.isEmpty { return o }
        return agentDir + "/waitboard-agent.sock"
    }
}

/// Read-only settings the agent reports. Nothing can be written over IPC yet, so config.set refuses every key.
struct AgentConfigProvider: ConfigProvider {
    let state: @Sendable () -> WaitState?
    let facts: @Sendable () -> AgentFacts

    func get(keys: [String]?) throws -> [String: IPCScalar] {
        var all: [String: IPCScalar] = ["relay.paired": .bool(facts().relayPaired)]
        if let s = state() { all["poll.intervalSeconds"] = .number(s.pollInterval) }
        guard let keys else { return all }
        return all.filter { keys.contains($0.key) }
    }

    func set(values: [String: IPCScalar]) throws -> [String: IPCScalar] {
        throw IPCServerError(code: IPCErrorCode.invalidParams, message: "No writable config key")
    }
}

public final class AgentIPCService: @unchecked Sendable {
    public let socketPath: String
    public let supportDir: String
    private let server: IPCServer
    private let lock = NSLock()
    private var previous: WaitState?

    public init(
        socketPath: String, supportDir: String = MacHost.supportDir, version: String = waitBoardVersion,
        facts: @escaping @Sendable () -> AgentFacts = { AgentFacts() },
        authorizer: Authorizer = ReadOnlyAuthorizer(), peerVerifier: PeerVerifier = DenyAllPeerVerifier(),
        audit: AuditLog? = nil, wake: @escaping @Sendable () -> Void = { AckCLI.postWakeup() }
    ) throws {
        self.socketPath = socketPath
        self.supportDir = supportDir
        let statePath = supportDir + "/state.json", summaryPath = supportDir + "/board-summary.json"
        let readState: @Sendable () -> WaitState? = { WaitState.read(path: statePath) }
        let readSummary: @Sendable () -> BoardSummary? = { BoardSummary.read(path: summaryPath) }

        let registry = ActionRegistry()
        AgentIPCSnapshot.metricNames.forEach(registry.registerMetric)
        AgentIPCSnapshot.itemKinds.forEach(registry.registerItem)
        AgentIPCSnapshot.eventTypes.forEach(registry.registerEventType)
        try Self.registerActions(registry, supportDir: supportDir, summary: readSummary, wake: wake)

        server = IPCServer(configuration: IPCServerConfiguration(
            tool: "waitboard-agent", version: version, registry: registry, authorizer: authorizer, peerVerifier: peerVerifier,
            status: { AgentIPCSnapshot.status(state: readState(), summary: readSummary(), facts: facts()) },
            config: AgentConfigProvider(state: readState, facts: facts), audit: audit))
        previous = readState()
    }

    /// Creates the socket's directory (0700) when missing, then listens.
    public func start() throws {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try server.listen(path: socketPath)
    }

    public func stop() { server.stop() }

    /// Call after each poll: pushes the events that happened since the last look. Returns how many subscriptions received something.
    @discardableResult
    public func tick(now: Date = Date()) -> Int {
        guard let current = WaitState.read(path: supportDir + "/state.json") else { return 0 }
        let events = lock.withLock { () -> [Event] in
            defer { previous = current }
            return AgentIPCSnapshot.events(previous: previous, current: current, now: now)
        }
        return events.reduce(0) { $0 + server.publish($1) }
    }

    // MARK: - Actions (the app applies the request files, exactly as for the command line)

    static func registerActions(_ registry: ActionRegistry, supportDir: String, summary: @escaping @Sendable () -> BoardSummary?, wake: @escaping @Sendable () -> Void) throws {
        try registry.registerAction(CapabilityAction(id: "ack", title: "Mark failures as seen")) { args in
            guard args["all"] == .bool(true) else { throw IPCServerError(code: IPCErrorCode.invalidParams, message: "ack needs all=true") }
            guard let s = summary() else { return ActionOutcome(ok: false, summary: "No board summary yet") }
            let keys = s.failures.filter { !$0.seen }.map(\.key)
            guard !keys.isEmpty else { return ActionOutcome(ok: true, summary: "No unseen failure") }
            try CLIRequestQueue<AckRequest>(directory: supportDir + "/ack-requests").enqueue(AckRequest(keys: keys))
            wake()
            return ActionOutcome(ok: true, summary: "Acknowledged \(keys.count) failure\(keys.count == 1 ? "" : "s")")
        }
        try registry.registerAction(CapabilityAction(id: "watch", title: "Watch or unwatch a repo")) { args in
            guard case let .string(opText)? = args["op"], let op = WatchRequest.Op(rawValue: opText),
                  case let .string(slug)? = args["repo"], let repo = WatchCLI.validRepo(slug)
            else { throw IPCServerError(code: IPCErrorCode.invalidParams, message: "watch needs op=add|remove and repo=owner/name") }
            try CLIRequestQueue<WatchRequest>(directory: supportDir + "/watch-requests").enqueue(WatchRequest(op: op, repo: repo))
            wake()
            return ActionOutcome(ok: true, summary: op == .add ? "Watch request sent" : "Unwatch request sent")
        }
        try registry.registerAction(CapabilityAction(id: "notify-session", title: "Show a notification for a Claude Code session")) { args in
            guard case let .string(session)? = args["session"], !session.isEmpty, session.count <= 128,
                  case let .string(message)? = args["message"], !message.isEmpty, message.count <= 500
            else { throw IPCServerError(code: IPCErrorCode.invalidParams, message: "notify-session needs session and message (at most 500 characters)") }
            var title = "Claude Code"
            if case let .string(t)? = args["title"], !t.isEmpty, t.count <= 80 { title = t }
            try CLIRequestQueue<SessionNotice>(directory: supportDir + "/notice-requests").enqueue(SessionNotice(session: session, title: title, message: message), ttl: 600)
            wake()
            return ActionOutcome(ok: true, summary: "Notice sent")
        }
    }
}
#endif
