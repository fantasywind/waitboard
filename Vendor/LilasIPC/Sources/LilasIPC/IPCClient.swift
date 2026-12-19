import Darwin
import Foundation

/// Outcome of the `hello` handshake.
public enum IPCCompatibility: Equatable, Sendable {
    case compatible(HelloResult)
    /// The peer speaks another protocol major (or refused ours). The client
    /// keeps working for `hello` only; callers show a degraded view.
    case degraded(HelloResult?)

    public var isCompatible: Bool {
        if case .compatible = self { return true }
        return false
    }
}

/// A live subscription. `events` ends when the peer disconnects or the
/// consumer stops iterating.
public struct IPCSubscription: Sendable {
    public let id: String
    public let events: AsyncStream<Event>
}

/// Client for one local IPC socket (lilas, lilas-line, heavy, waitboard).
///
/// Every call but `subscribe` uses its own short connection, sent at most
/// once; nothing retries. Methods other than `hello` run the handshake first
/// and refuse with `.incompatibleProtocol` when the protocol major differs.
public final class IPCClient: @unchecked Sendable {
    public static let defaultTimeoutMs = 30_000
    public static let defaultMaxLineBytes = 16 * 1024 * 1024

    public let socketPath: String
    public let clientName: String
    public let clientVersion: String?
    public let timeoutMs: Int
    public let maxLineBytes: Int
    public let uid: uid_t

    private let lock = NSLock()
    private var compatibility: IPCCompatibility?
    private var nextId = 0

    public init(
        socketPath: String,
        clientName: String,
        clientVersion: String? = nil,
        timeoutMs: Int = IPCClient.defaultTimeoutMs,
        maxLineBytes: Int = IPCClient.defaultMaxLineBytes,
        uid: uid_t = getuid()
    ) {
        self.socketPath = socketPath
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.timeoutMs = timeoutMs
        self.maxLineBytes = maxLineBytes
        self.uid = uid
    }

    // MARK: - Methods

    /// Runs `hello`, caches a definite answer and reports compatibility.
    /// Transport failures are thrown and not cached.
    @discardableResult
    public func handshake() async throws -> IPCCompatibility {
        if let cached = lock.withLock({ compatibility }) { return cached }
        let params = HelloParams(
            client: .init(name: clientName, version: clientVersion), protocolVersion: IPCProtocol.version
        )
        let outcome: IPCCompatibility
        do {
            let hello: HelloResult = try await roundTrip(IPCProtocol.Method.hello, params: params, readLevel: true)
            if let version = hello.parsedProtocol, version.major == IPCProtocol.major {
                outcome = .compatible(hello)
            } else {
                outcome = .degraded(hello)
            }
        } catch IPCError.remote(IPCErrorCode.unsupportedProtocol, _) {
            outcome = .degraded(nil)
        }
        lock.withLock { compatibility = outcome }
        return outcome
    }

    public func hello() async throws -> HelloResult {
        let outcome = try await handshake()
        switch outcome {
        case let .compatible(hello): return hello
        case let .degraded(hello):
            throw IPCError.incompatibleProtocol(server: hello?.protocolVersion)
        }
    }

    public func capabilities() async throws -> CapabilitiesResult {
        try await call(IPCProtocol.Method.capabilities, params: EmptyParams(), readLevel: true)
    }

    public func status() async throws -> StatusResult {
        try await call(IPCProtocol.Method.status, params: EmptyParams(), readLevel: true)
    }

    /// Read-level: one telemetry chart as metrics with series
    /// (`status {view: "telemetry", chart, range, loop}`).
    public func telemetry(chart: String, range: String? = nil, loop: String? = nil) async throws -> StatusResult {
        try await call(
            IPCProtocol.Method.status,
            params: StatusParams(view: "telemetry", chart: chart, range: range, loop: loop), readLevel: true
        )
    }

    /// Read-level: the daemon's chat list as items (`status {view: "chats"}`). A daemon
    /// that does not serve the view refuses it with `invalid-params`.
    public func chats() async throws -> StatusResult {
        try await call(IPCProtocol.Method.status, params: StatusParams(view: "chats"), readLevel: true)
    }

    /// Read-level: the paired local tools as items (`status {view: "pairings"}`): id, name and
    /// pairing time only, never token data.
    public func pairings() async throws -> StatusResult {
        try await call(IPCProtocol.Method.status, params: StatusParams(view: "pairings"), readLevel: true)
    }

    /// Write-level: any caller of the same macOS account may run a normal
    /// action. A high-risk action first throws `IPCError.confirmationRequired`;
    /// after a human confirmed, repeat the call with `confirm: true` and the
    /// `confirmation` (id and nonce) taken from the `confirmation.requested` event.
    public func invoke(
        action: String, args: [String: IPCScalar]? = nil, confirm: Bool? = nil,
        confirmation: ConfirmationProof? = nil,
        peerGate: IPCPeerGate? = nil
    ) async throws -> InvokeResult {
        try await call(
            IPCProtocol.Method.invoke,
            params: InvokeParams(action: action, args: args, confirm: confirm, confirmation: confirmation),
            readLevel: false, peerGate: peerGate
        )
    }

    public func configGet(keys: [String]? = nil) async throws -> ConfigGetResult {
        try await call(IPCProtocol.Method.configGet, params: ConfigGetParams(keys: keys), readLevel: false)
    }

    /// Write-level.
    public func configSet(values: [String: IPCScalar]) async throws -> ConfigSetResult {
        try await call(IPCProtocol.Method.configSet, params: ConfigSetParams(values: values), readLevel: false)
    }

    /// Opens a dedicated connection and streams `event` notifications. Events
    /// that do not decode or break the body rule are skipped. The stream ends
    /// on disconnect; stopping iteration closes the connection.
    public func subscribe(types: [String]? = nil, minSeverity: Severity? = nil) async throws -> IPCSubscription {
        try await requireCompatible()
        let id = allocateId()
        let line = try Self.encode(
            IPCRequest(id: id, method: IPCProtocol.Method.subscribe, params: SubscribeParams(types: types, minSeverity: minSeverity))
        )
        let (path, uid, maxLine, timeout) = (socketPath, self.uid, maxLineBytes, timeoutMs)
        let (connection, ack): (SocketConnection, SubscribeResult) = try await Self.blocking {
            let connection = try SocketConnection(path: path, uid: uid, maxLineBytes: maxLine, timeoutMs: timeout)
            do {
                try connection.send(line, timeoutMs: timeout)
                let result: SubscribeResult = try Self.awaitResult(
                    on: connection, id: id, timeoutMs: timeout, readLevel: true
                )
                return (connection, result)
            } catch {
                connection.close()
                throw error
            }
        }

        let stopFlag = StopFlag()
        let stream = AsyncStream<Event> { continuation in
            continuation.onTermination = { _ in
                stopFlag.stop()
                connection.interrupt()
            }
            DispatchQueue.global(qos: .utility).async {
                defer {
                    connection.close()
                    continuation.finish()
                }
                while let line = try? connection.readLine(timeoutMs: nil, shouldStop: { stopFlag.isStopped }) {
                    guard let event = Self.decodeEvent(line: line, subscription: ack.subscription) else { continue }
                    continuation.yield(event)
                }
            }
        }
        return IPCSubscription(id: ack.subscription, events: stream)
    }

    // MARK: - Plumbing

    private func call<Params: Codable & Sendable, Payload: Codable & Sendable>(
        _ method: String, params: Params, readLevel: Bool, peerGate: IPCPeerGate? = nil
    ) async throws -> Payload {
        try await requireCompatible()
        return try await roundTrip(method, params: params, readLevel: readLevel, peerGate: peerGate)
    }

    private func requireCompatible() async throws {
        let outcome = try await handshake()
        if case let .degraded(hello) = outcome {
            throw IPCError.incompatibleProtocol(server: hello?.protocolVersion)
        }
    }

    private func allocateId() -> RequestID {
        lock.withLock {
            nextId += 1
            return .int(nextId)
        }
    }

    private func roundTrip<Params: Codable & Sendable, Payload: Codable & Sendable>(
        _ method: String, params: Params, readLevel: Bool, peerGate: IPCPeerGate? = nil
    ) async throws -> Payload {
        let id = allocateId()
        let line = try Self.encode(IPCRequest(id: id, method: method, params: params))
        let (path, uid, maxLine, timeout) = (socketPath, self.uid, maxLineBytes, timeoutMs)
        return try await Self.blocking {
            let connection = try SocketConnection(
                path: path, uid: uid, maxLineBytes: maxLine, timeoutMs: timeout, peerGate: peerGate
            )
            defer { connection.close() }
            try connection.send(line, timeoutMs: timeout)
            return try Self.awaitResult(on: connection, id: id, timeoutMs: timeout, readLevel: readLevel)
        }
    }

    private static func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    private static func encode<Params: Codable & Sendable>(_ request: IPCRequest<Params>) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(request) + Data([UInt8(ascii: "\n")])
    }

    /// Reads lines until the response to `id` arrives and decodes its result.
    private static func awaitResult<Payload: Codable & Sendable>(
        on connection: SocketConnection, id: RequestID, timeoutMs: Int, readLevel: Bool
    ) throws -> Payload {
        let deadline = Deadline(milliseconds: timeoutMs)
        while true {
            let remaining = deadline.remainingMs
            guard remaining > 0 else { throw IPCError.timedOut(afterMs: timeoutMs) }
            guard let line = try connection.readLine(timeoutMs: remaining) else {
                throw IPCError.connectionLost("the peer closed the connection without a response")
            }
            guard let probe = try? JSONDecoder().decode(Probe.self, from: line) else {
                if line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) { continue }
                throw IPCError.malformedResponse
            }
            // A connection-level error (null id) answers every request.
            if probe.id == nil, let error = probe.error {
                throw IPCError.remote(code: error.code, message: error.message)
            }
            guard probe.method == nil, probe.id == id else { continue }
            if let error = probe.error {
                if error.code == IPCErrorCode.confirmationRequired, let pending = error.data?.confirmationId {
                    throw IPCError.confirmationRequired(id: pending)
                }
                throw IPCError.remote(code: error.code, message: error.message)
            }
            if readLevel, let key = forbiddenResultKey(in: line) {
                throw IPCError.forbiddenField(key)
            }
            do {
                let response = try JSONDecoder().decode(IPCResponse<Payload>.self, from: line)
                guard let result = response.result else {
                    throw IPCError.decodingFailed("response has neither result nor error")
                }
                return result
            } catch let error as IPCError {
                throw error
            } catch {
                throw IPCError.decodingFailed(String(describing: error))
            }
        }
    }

    private struct Probe: Decodable {
        let id: RequestID?
        let method: String?
        let error: RpcErrorBody?
    }

    /// Read-level results must never carry these (hard rule 5).
    private static let forbiddenKeys: Set<String> = ["body", "text", "token"]

    private static func forbiddenResultKey(in line: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let result = object["result"] as? [String: Any]
        else { return nil }
        return result.keys.sorted().first(where: forbiddenKeys.contains)
    }

    private static func decodeEvent(line: Data, subscription: String) -> Event? {
        guard let notification = try? JSONDecoder().decode(EventNotification.self, from: line),
              notification.method == IPCProtocol.eventNotificationMethod,
              notification.params.subscription == subscription,
              notification.params.event.hasValidBody
        else { return nil }
        return notification.params.event
    }
}

private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    var isStopped: Bool { lock.withLock { stopped } }
    func stop() { lock.withLock { stopped = true } }
}
