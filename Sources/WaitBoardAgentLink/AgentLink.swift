// The app's connection to waitboard-agent. While the agent's socket answers (and says it is the agent), the app reads from it and
// only it; when it does not, `snapshot` is nil and the app does what it always did.
#if os(macOS)
import Foundation
import LilasIPC
import WaitBoardAgentIPC
import WaitBoardCore

public final class AgentLink: @unchecked Sendable {
    public let socketPath: String
    private let client: IPCClient
    private let backoff: ReconnectBackoff
    private let lock = NSLock()
    private var current: AgentSnapshot?
    private var task: Task<Void, Never>?
    private let onChange: @Sendable (AgentSnapshot?) -> Void
    /// How often the counts are read while connected; events trigger an extra read at once.
    public var statusInterval: TimeInterval = 5

    public init(socketPath: String = AgentIPCPaths.socketPath(), version: String = waitBoardVersion, backoff: ReconnectBackoff = ReconnectBackoff(),
                timeoutMs: Int = 3000, serverVerifier: IPCServerVerifier? = AgentServerTrust.verifier(), onChange: @escaping @Sendable (AgentSnapshot?) -> Void) {
        self.socketPath = socketPath
        self.client = IPCClient(socketPath: socketPath, clientName: "waitboard-app", clientVersion: version, timeoutMs: timeoutMs, serverVerifier: serverVerifier)
        self.backoff = backoff
        self.onChange = onChange
    }

    /// The agent's board right now; nil when there is no agent to listen to.
    public var snapshot: AgentSnapshot? { lock.withLock { current } }

    public func start() {
        lock.withLock {
            guard task == nil else { return }
            task = Task.detached { [self] in await run() }
        }
    }

    public func stop() {
        lock.withLock { task?.cancel(); task = nil }
    }

    /// One read, for `--probe` and snapshots: connects, checks the server, reads the status. Throws when there is no trustworthy agent.
    public static func fetchOnce(socketPath: String = AgentIPCPaths.socketPath(), timeoutMs: Int = 3000, serverVerifier: IPCServerVerifier? = AgentServerTrust.verifier()) async throws -> AgentSnapshot {
        let c = IPCClient(socketPath: socketPath, clientName: "waitboard-app", clientVersion: waitBoardVersion, timeoutMs: timeoutMs, serverVerifier: serverVerifier)
        guard AgentBoardMapping.isExpectedServer(try await c.hello()) else { throw IPCError.incompatibleProtocol(server: nil) }
        return AgentBoardMapping.snapshot(from: try await c.status())
    }

    /// Write: mark every unseen failure as seen. Never throws; the outcome says what happened, including "not allowed".
    public func ack() async -> AgentWriteOutcome { await invoke("ack", ["all": .bool(true)]) }

    public func invoke(_ action: String, _ args: [String: IPCScalar]) async -> AgentWriteOutcome {
        do {
            let r = try await client.invoke(action: action, args: args)
            if r.ok { await refresh() }
            return AgentBoardMapping.outcome(for: r)
        } catch { return AgentBoardMapping.outcome(for: error) }
    }

    /// Reads the status now (an event, or the user asked).
    public func refresh() async {
        if let s = try? await client.status() { set(AgentBoardMapping.snapshot(from: s)) }
    }

    private func set(_ s: AgentSnapshot?) {
        let changed = lock.withLock { () -> Bool in
            defer { current = s }
            return current != s
        }
        if changed { onChange(s) }
    }

    private func run() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                guard AgentBoardMapping.isExpectedServer(try await client.hello()) else { throw IPCError.incompatibleProtocol(server: nil) }
                let first = AgentBoardMapping.snapshot(from: try await client.status())
                let sub = try await client.subscribe()
                failures = 0
                set(first)
                await serve(sub)
            } catch {
                // an unreachable agent is the normal "no agent" case
            }
            set(nil)
            if Task.isCancelled { return }
            let wait = backoff.delay(afterFailures: failures)
            failures += 1
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }

    /// Returns when the connection ends or a status read fails.
    private func serve(_ sub: IPCSubscription) async {
        let ended = EndFlag()
        let reader = Task { [self] in
            for await _ in sub.events { await refresh() }
            ended.set()
        }
        defer { reader.cancel() }
        while !Task.isCancelled, !ended.isSet {
            try? await Task.sleep(nanoseconds: UInt64(statusInterval * 1_000_000_000))
            if Task.isCancelled || ended.isSet { return }
            do { set(AgentBoardMapping.snapshot(from: try await client.status())) } catch { return }
        }
    }
}

private final class EndFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
#endif

#if os(macOS)
/// Owns the one `AgentLink` of the app. The link is a `let` built in `init`, so any queue or thread that reads it sees the same instance
/// (a lazily built one could be created twice by two first readers). The change handler is set once the owner is fully built.
public final class AgentLinkHub: @unchecked Sendable {
    public let link: AgentLink
    private let lock = NSLock()
    private var handler: @Sendable (AgentSnapshot?) -> Void = { _ in }

    public init(socketPath: String = AgentIPCPaths.socketPath(), serverVerifier: IPCServerVerifier? = AgentServerTrust.verifier()) {
        let box = HandlerBox()
        link = AgentLink(socketPath: socketPath, serverVerifier: serverVerifier) { box.call($0) }
        box.hub = self
    }

    public func onChange(_ f: @escaping @Sendable (AgentSnapshot?) -> Void) { lock.withLock { handler = f } }
    fileprivate func fire(_ s: AgentSnapshot?) { lock.withLock { handler }(s) }

    private final class HandlerBox: @unchecked Sendable {
        weak var hub: AgentLinkHub?
        func call(_ s: AgentSnapshot?) { hub?.fire(s) }
    }
}
#endif
