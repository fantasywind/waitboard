import Darwin
import Foundation
import LilasIPC

public struct IPCServerConfiguration: Sendable {
    public var tool: String
    public var version: String
    public var registry: ActionRegistry
    public var authorizer: Authorizer
    public var peerVerifier: PeerVerifier
    public var status: @Sendable () throws -> StatusResult
    public var config: ConfigProvider?
    public var audit: AuditLog?
    public var rateLimiter: RateLimiter
    public var maxRequestBytes: Int
    public var idleTimeoutMs: Int
    public var maxConnections: Int
    public var maxSubscriptionsPerConnection: Int
    public var writeTimeoutMs: Int

    public init(
        tool: String,
        version: String,
        registry: ActionRegistry = ActionRegistry(),
        authorizer: Authorizer = ReadOnlyAuthorizer(),
        peerVerifier: PeerVerifier = DenyAllPeerVerifier(),
        status: @escaping @Sendable () throws -> StatusResult,
        config: ConfigProvider? = nil,
        audit: AuditLog? = nil,
        rateLimiter: RateLimiter = RateLimiter(),
        maxRequestBytes: Int = 1024 * 1024,
        idleTimeoutMs: Int = 60_000,
        maxConnections: Int = 32,
        maxSubscriptionsPerConnection: Int = 4,
        writeTimeoutMs: Int = 5_000
    ) {
        self.tool = tool
        self.version = version
        self.registry = registry
        self.authorizer = authorizer
        self.peerVerifier = peerVerifier
        self.status = status
        self.config = config
        self.audit = audit
        self.rateLimiter = rateLimiter
        self.maxRequestBytes = maxRequestBytes
        self.idleTimeoutMs = idleTimeoutMs
        self.maxConnections = maxConnections
        self.maxSubscriptionsPerConnection = maxSubscriptionsPerConnection
        self.writeTimeoutMs = writeTimeoutMs
    }
}

public enum IPCServerStartError: Error, Equatable {
    case pathTooLong
    /// The directory is missing, not a real directory, not ours, or open to group or other.
    case insecureDirectory
    /// A live server already listens there.
    case addressInUse
    /// Something that is not a socket sits at the path (a symlink included).
    case notASocket
    case bindFailed(errno: Int32)
}

/// Server for local IPC protocol 1.0 on a Unix socket: the seven fixed
/// methods, per-connection rate limit, request validation, authorization at
/// the level the call needs, and an audit line for every request.
///
/// The server decides nothing about identity itself. A caller's identity comes
/// from the injected `PeerVerifier` (code signature, by audit token) or from a
/// pairing token checked by the `Authorizer`; with neither, only read level is
/// served. Every failure on the way denies.
public final class IPCServer: @unchecked Sendable {
    public let configuration: IPCServerConfiguration

    private let lock = NSLock()
    private var listenFd: Int32 = -1
    private var socketPath: String?
    private var stopped = false
    private var nextConnectionId = 0
    private var connections: [Int: ServerConnection] = [:]
    private var nextSubscription = 0

    public init(configuration: IPCServerConfiguration) {
        self.configuration = configuration
    }

    deinit { stop() }

    // MARK: - Listening

    /// Binds a 0600 socket at `path` and serves it on background threads. The
    /// directory must be a real directory of the current user with mode 0700.
    public func listen(path: String) throws {
        let directory = (path as NSString).deletingLastPathComponent
        var dirStat = stat()
        guard lstat(directory.isEmpty ? "." : directory, &dirStat) == 0,
              dirStat.st_mode & S_IFMT == S_IFDIR, dirStat.st_uid == getuid(), dirStat.st_mode & 0o077 == 0
        else { throw IPCServerStartError.insecureDirectory }
        try removeStaleSocket(at: path)

        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw IPCServerStartError.pathTooLong }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw IPCServerStartError.bindFailed(errno: errno) }
        FileDescriptors.setCloseOnExec(descriptor)
        let previousMask = umask(0o177)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let bindErrno = errno
        umask(previousMask)
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(descriptor, 16) == 0 else {
            Darwin.close(descriptor)
            unlink(path)
            throw IPCServerStartError.bindFailed(errno: bound == 0 ? errno : bindErrno)
        }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        lock.withLock {
            listenFd = descriptor
            socketPath = path
            stopped = false
        }
        Thread.detachNewThread { [self] in acceptLoop(descriptor) }
    }

    private func removeStaleSocket(at path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { throw IPCServerStartError.notASocket }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { return }
        FileDescriptors.setCloseOnExec(probe)
        defer { Darwin.close(probe) }
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw IPCServerStartError.pathTooLong }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 { throw IPCServerStartError.addressInUse }
        unlink(path)
    }

    private func acceptLoop(_ descriptor: Int32) {
        while !isStopped {
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 100) > 0 else { continue }
            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { continue }
            FileDescriptors.setCloseOnExec(client)
            var effective: uid_t = 0
            var group: gid_t = 0
            guard getpeereid(client, &effective, &group) == 0, effective == getuid() else {
                Darwin.close(client)
                continue
            }
            adopt(client, identity: .fromKernel(PeerEvidence.read(fd: client)))
        }
    }

    // MARK: - Connections

    /// How a connection's caller is identified.
    enum PeerIdentity {
        /// Evidence read from the socket the caller connected on.
        case fromKernel(PeerEvidence?)
        /// A front program that held the real connection already verified the
        /// caller (the socketpair-inherited descriptor case).
        case vouched(VerifiedPeer?)
    }

    /// Serves an already connected descriptor, for example one end of a
    /// `socketpair` inherited from a signed front program that verified the
    /// real caller. The server takes ownership of `descriptor`. `verifiedPeer`
    /// is that front program's verdict: nil serves read level only.
    ///
    /// Do not pass a descriptor whose peer is untrusted together with a
    /// non-nil `verifiedPeer`.
    @discardableResult
    public func serve(adoptedDescriptor descriptor: Int32, verifiedPeer: VerifiedPeer?) -> Bool {
        adopt(descriptor, identity: .vouched(verifiedPeer))
    }

    @discardableResult
    private func adopt(_ descriptor: Int32, identity: PeerIdentity) -> Bool {
        // Every descriptor the server serves stays out of any child process.
        FileDescriptors.setCloseOnExec(descriptor)
        var noSigPipe: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        let connection: ServerConnection? = lock.withLock {
            guard !stopped, connections.count < configuration.maxConnections else { return nil }
            nextConnectionId += 1
            let made = ServerConnection(id: nextConnectionId, fd: descriptor, identity: identity)
            connections[made.id] = made
            return made
        }
        guard let connection else {
            Darwin.close(descriptor)
            return false
        }
        Thread.detachNewThread { [self] in
            run(connection)
            lock.withLock { _ = connections.removeValue(forKey: connection.id) }
            connection.close()
        }
        return true
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    /// Stops accepting, disconnects everyone and removes the socket file.
    public func stop() {
        let (descriptor, path, open) = lock.withLock { () -> (Int32, String?, [ServerConnection]) in
            stopped = true
            let result = (listenFd, socketPath, Array(connections.values))
            listenFd = -1
            socketPath = nil
            return result
        }
        open.forEach { $0.interrupt() }
        if descriptor >= 0 { Darwin.close(descriptor) }
        if let path { unlink(path) }
    }

    /// The listening descriptor (-1 when not listening); for descriptor-hygiene tests.
    var listeningDescriptor: Int32 { lock.withLock { listenFd } }
    var connectionDescriptors: [Int32] { lock.withLock { connections.values.map(\.fd) } }

    /// Open connections right now.
    public var connectionCount: Int { lock.withLock { connections.count } }

    // MARK: - Subscriptions

    /// Offers an event to every matching subscription and returns how many
    /// received it. A subscriber that cannot keep up misses events and is told
    /// with one `gap` event before its next delivery.
    @discardableResult
    public func publish(_ event: Event) -> Int {
        guard event.hasValidBody else { return 0 }
        let open = lock.withLock { Array(connections.values) }
        return open.reduce(0) { total, connection in
            total + connection.deliver(event, timeoutMs: min(configuration.writeTimeoutMs, 250))
        }
    }

    // MARK: - Per-connection loop

    private func run(_ connection: ServerConnection) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        var idleSince = DispatchTime.now().uptimeNanoseconds
        while !isStopped {
            var poller = pollfd(fd: connection.fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, 200)
            if ready < 0 && errno != EINTR { return }
            if ready <= 0 {
                let idleMs = (DispatchTime.now().uptimeNanoseconds - idleSince) / 1_000_000
                if idleMs > UInt64(configuration.idleTimeoutMs), !connection.hasSubscriptions { return }
                continue
            }
            let count = read(connection.fd, &chunk, chunk.count)
            if count == 0 { return }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                return
            }
            idleSince = DispatchTime.now().uptimeNanoseconds
            buffer.append(contentsOf: chunk[0..<count])
            while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
                guard line.count <= configuration.maxRequestBytes else {
                    respondError(connection, id: nil, code: IPCErrorCode.invalidRequest, message: "Request too large")
                    return
                }
                if line.isEmpty { continue }
                handle(line, on: connection)
            }
            if buffer.count > configuration.maxRequestBytes {
                respondError(connection, id: nil, code: IPCErrorCode.invalidRequest, message: "Request too large")
                return
            }
        }
    }

    // MARK: - Request handling

    private func handle(_ line: Data, on connection: ServerConnection) {
        var entry = AuditEntry(connectionId: connection.id, method: "?", outcome: .ok)
        func fail(_ id: Any?, _ code: Int, _ message: String) {
            entry.outcome = Self.outcome(of: code)
            entry.code = code
            configuration.audit?.record(entry)
            respondError(connection, id: id, code: code, message: message)
        }

        // Identity first (cached per connection), so the limit follows the
        // caller and not the connection: reconnecting buys no fresh bucket.
        let peer = resolvePeer(connection)
        entry.peer = peer?.identifier
        guard configuration.rateLimiter.tryTake(key: Self.rateLimitKey(peer)) else {
            // Before parsing: a flood costs one bucket check, not a parse.
            fail(nil, IPCErrorCode.rateLimited, "Rate limit exceeded; slow down")
            return
        }
        let request: ParsedRequest
        do {
            request = try RequestParsing.parse(line)
        } catch RequestFailure.invalid(let id, let code, let message) {
            fail(id, code, message)
            return
        } catch {
            fail(nil, IPCErrorCode.internalError, "Internal error")
            return
        }
        entry.method = request.method

        let action = request.method == IPCProtocol.Method.invoke ? request.params["action"] as? String : nil
        let risk = action.flatMap { configuration.registry.risk(of: $0) }
        let level: AuthLevel = risk == .high ? .highRisk
            : (request.method == IPCProtocol.Method.invoke || request.method == IPCProtocol.Method.configSet) ? .write : .read
        entry.level = level
        entry.action = action

        let credentials = ConnectionCredentials(peer: peer, pairingToken: RequestParsing.presentedToken(request.params))
        let decision = configuration.authorizer.authorize(AuthRequest(
            connectionId: connection.id, method: request.method, level: level, action: action, credentials: credentials
        ))
        guard case let .allowed(source) = decision else {
            fail(request.id, IPCErrorCode.unauthorized, "Not authorized for this call")
            return
        }
        entry.source = source
        if level == .highRisk {
            guard source == .verifiedPeer else {
                fail(request.id, IPCErrorCode.unauthorized, "High-risk actions need a verified peer")
                return
            }
            guard request.params["confirm"] as? Bool == true else {
                fail(request.id, IPCErrorCode.confirmationRequired, "High-risk action: confirm and retry with confirm=true")
                return
            }
        }

        do {
            let result = try dispatch(request, connection: connection)
            configuration.audit?.record(entry)
            respond(connection, id: request.id, result: result)
        } catch let error as IPCServerError {
            fail(request.id, error.code, error.message)
        } catch {
            fail(request.id, IPCErrorCode.internalError, "Internal error")
        }
    }

    /// A verified caller is limited by signing identifier plus Team ID; every
    /// unverified caller by its uid (the accept check admits only our own
    /// uid, so they share one bucket).
    static func rateLimitKey(_ peer: VerifiedPeer?, uid: uid_t = getuid()) -> String {
        guard let peer else { return "uid:\(uid)" }
        return "peer:\(peer.teamId ?? "-"):\(peer.identifier)"
    }

    /// The verified caller, decided once per connection from the audit token
    /// captured at accept time. Nil (never "maybe") on any failure.
    private func resolvePeer(_ connection: ServerConnection) -> VerifiedPeer? {
        connection.resolvedPeer {
            switch connection.identity {
            case let .vouched(peer): return peer
            case let .fromKernel(evidence):
                if case let .verified(peer) = configuration.peerVerifier.verify(evidence) { return peer }
                return nil
            }
        }
    }

    private func dispatch(_ request: ParsedRequest, connection: ServerConnection) throws -> Encodable {
        switch request.method {
        case IPCProtocol.Method.hello:
            if let remote = request.params["protocol"] as? String,
               let version = ProtocolVersion(remote), version.major != IPCProtocol.major {
                throw IPCServerError(
                    code: IPCErrorCode.unsupportedProtocol,
                    message: "Unsupported protocol \(remote); this server speaks \(IPCProtocol.version)"
                )
            }
            return HelloResult(tool: configuration.tool, version: configuration.version, protocolVersion: IPCProtocol.version)
        case IPCProtocol.Method.capabilities:
            return configuration.registry.describe(methods: IPCProtocol.Method.all)
        case IPCProtocol.Method.status:
            return try configuration.status()
        case IPCProtocol.Method.subscribe:
            let types = (request.params["types"] as? [String]).map(Set.init)
            let minimum = (request.params["minSeverity"] as? String).flatMap(Severity.init(rawValue:)) ?? .info
            let identifier: String? = lock.withLock {
                nextSubscription += 1
                return "sub-\(nextSubscription)"
            }
            guard let identifier,
                  connection.addSubscription(
                      id: identifier, types: types, minimum: minimum, limit: configuration.maxSubscriptionsPerConnection
                  )
            else {
                throw IPCServerError(code: IPCErrorCode.rateLimited, message: "Too many subscriptions on this connection")
            }
            return SubscribeResult(subscription: identifier)
        case IPCProtocol.Method.invoke:
            let id = request.params["action"] as? String ?? ""
            guard configuration.registry.risk(of: id) != nil else {
                throw IPCServerError(code: IPCErrorCode.invalidParams, message: "Unknown action: \(id)")
            }
            let args = RequestParsing.scalars(request.params["args"]) ?? [:]
            let outcome = try configuration.registry.run(id, args: args)
            if let summary = outcome.summary,
               summary.count > IPCProtocol.eventBodyMaxLength || summary.contains(where: \.isNewline) {
                throw IPCServerError(code: IPCErrorCode.internalError, message: "Internal error: result violates the protocol schema")
            }
            return InvokeResult(ok: outcome.ok, summary: outcome.summary)
        case IPCProtocol.Method.configGet:
            guard let provider = configuration.config else { throw Self.notAvailable(request.method) }
            return ConfigGetResult(values: try provider.get(keys: request.params["keys"] as? [String]))
        case IPCProtocol.Method.configSet:
            guard let provider = configuration.config else { throw Self.notAvailable(request.method) }
            let values = RequestParsing.scalars(request.params["values"]) ?? [:]
            return ConfigSetResult(ok: true, values: try provider.set(values: values))
        default:
            throw Self.notAvailable(request.method)
        }
    }

    private static func notAvailable(_ method: String) -> IPCServerError {
        IPCServerError(code: IPCErrorCode.methodNotFound, message: "Method not found: \(method)")
    }

    private static func outcome(of code: Int) -> AuditOutcome {
        switch code {
        case IPCErrorCode.unauthorized: return .denied
        case IPCErrorCode.rateLimited: return .rateLimited
        case IPCErrorCode.confirmationRequired: return .confirmationRequired
        case IPCErrorCode.invalidParams, IPCErrorCode.invalidRequest, IPCErrorCode.parseError,
             IPCErrorCode.methodNotFound, IPCErrorCode.unsupportedProtocol:
            return .invalid
        default: return .error
        }
    }

    // MARK: - Responses

    private func respond(_ connection: ServerConnection, id: Any, result: Encodable) {
        guard let body = try? JSONEncoder().encode(AnyEncodable(result)),
              let idData = try? JSONSerialization.data(withJSONObject: [id]),
              idData.count > 2
        else {
            respondError(connection, id: id, code: IPCErrorCode.internalError, message: "Internal error")
            return
        }
        // idData is "[<id>]"; strip the brackets to splice the raw id.
        var line = Data(#"{"jsonrpc":"2.0","id":"#.utf8)
        line.append(idData.dropFirst().dropLast())
        line.append(Data(#","result":"#.utf8))
        line.append(body)
        line.append(Data("}".utf8))
        connection.sendLine(line, timeoutMs: configuration.writeTimeoutMs)
        if result is SubscribeResult { connection.markSubscriptionsReady() }
    }

    private func respondError(_ connection: ServerConnection, id: Any?, code: Int, message: String) {
        let object: [String: Any] = [
            "jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message],
        ]
        guard let line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        connection.sendLine(line, timeoutMs: configuration.writeTimeoutMs)
    }
}

private struct AnyEncodable: Encodable {
    let value: Encodable
    init(_ value: Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
