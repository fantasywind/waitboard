// The private control channel between the app (UI) and the agent that runs the relay (docs/design/relay-in-agent.md 3, 4).
// Newline-delimited JSON over a Unix socket (0600, in the agent's 0700 directory, peer uid checked). It is not the LilasIPC contract: only the app speaks it.
// Secrets that travel over it (setup secret, a typed GitHub token, the pairing link) are never written to disk by either side.
import Foundation
import WaitBoardCore
#if canImport(Darwin)
import Darwin
#endif

/// What the agent says about the relay of this Mac.
public enum AgentRelayState: String, Codable, Equatable {
    /// The agent runs the relay (it holds `relay-owner.lock`).
    case owner
    /// The identity file is there but another process (the app) owns the relay; the agent takes it over when that process lets go.
    case waiting
    /// An app enrolled a relay and the identity is still in the Keychain: the agent cannot read it and stays idle on purpose.
    case unmigrated
    /// No relay: the agent polls for this Mac alone.
    case standalone
}

public extension AgentRelayState {
    /// Whether an agent in this state is looking at GitHub for this Mac. `nil` is an agent that did not answer the control socket (an older one, or one whose socket
    /// did not start): it polls on its own, as before. `waiting` and `unmigrated` agents poll nothing, so the app has to.
    static func agentPolls(_ s: AgentRelayState?) -> Bool { s == nil || s == .owner || s == .standalone }
}

public struct RemoteNotice: Codable, Equatable {
    public var id: String
    public var kind: String
    public var title: String
    public var body: String
    public var actionTitle: String?
    public var actionURL: String?
    public var rowKey: String?
    public var passCount: Int
    public var failCount: Int

    public init(_ n: Notice) {
        id = n.id; kind = n.kind.rawValue; title = n.title; body = n.body; actionTitle = n.actionTitle; actionURL = n.actionURL
        rowKey = n.rowKey; passCount = n.passCount; failCount = n.failCount
    }

    public var notice: Notice? {
        Notice.Kind(rawValue: kind).map { Notice(id: id, kind: $0, title: title, body: body, actionTitle: actionTitle, actionURL: actionURL, rowKey: rowKey, passCount: passCount, failCount: failCount) }
    }
}

/// Everything the Devices page reads from `RelayModel`, as plain data.
public struct RelayModelSnapshot: Codable, Equatable {
    public var configured: Bool
    public var syncing: Bool
    public var statusLine: String
    public var devices: [RelayDeviceRow]
    public var unconfirmed: [RelayDeviceRow]
    public var vaultLine: String
    public var missedRotation: Bool
    public var pollHere: Bool
    public var notifyOn: String
    public var error: String?
    public var busy: Bool
    public var pairingLink: String?
    public var pairingFingerprint: String
    public var pairingExpires: Date?
    public var pendingClaim: PendingClaim?
    public var isOwner: Bool
    public var cloudOffered: Bool?
    public var cloudEnabled: Bool?
    public var cloudState: String?

    public init(_ m: RelayModel) {
        configured = m.configured; syncing = m.syncing; statusLine = m.statusLine; devices = m.devices; unconfirmed = m.unconfirmed; vaultLine = m.vaultLine
        missedRotation = m.missedRotation; pollHere = m.pollHere; notifyOn = m.notifyOn.rawValue; error = m.error; busy = m.busy; pairingLink = m.pairingLink
        pairingFingerprint = m.pairingFingerprint; pairingExpires = m.pairingExpires; pendingClaim = m.pendingClaim; isOwner = m.isOwner
        cloudOffered = m.cloud?.offered; cloudEnabled = m.cloud?.enabled; cloudState = m.cloud.map { RelayModelSnapshot.code(of: $0.state) }
    }

    static func code(of s: CloudAgentState) -> String {
        switch s {
        case .off: return "off"
        case .starting: return "starting"
        case .running: return "running"
        case .linger: return "linger"
        case .stopping: return "stopping"
        case .failed: return "failed"
        case .unknown(let c): return c
        }
    }

    /// Sets only what differs: every set of a property announces a change to SwiftUI, and the page is polled every two seconds.
    public func apply(to m: RelayModel) {
        func set<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<RelayModel, T>, _ value: T) { if m[keyPath: keyPath] != value { m[keyPath: keyPath] = value } }
        set(\.configured, configured); set(\.syncing, syncing); set(\.statusLine, statusLine); set(\.devices, devices); set(\.unconfirmed, unconfirmed)
        set(\.vaultLine, vaultLine); set(\.missedRotation, missedRotation); set(\.pollHere, pollHere); set(\.notifyOn, NotifyOn(rawValue: notifyOn) ?? .activeDevice)
        set(\.error, error); set(\.busy, busy); set(\.pairingLink, pairingLink); set(\.pairingFingerprint, pairingFingerprint); set(\.pairingExpires, pairingExpires)
        set(\.pendingClaim, pendingClaim); set(\.isOwner, isOwner)
        let cloud = cloudOffered.map { CloudAgentRow(offered: $0, enabled: cloudEnabled ?? false, state: CloudAgentState(code: cloudState ?? "off")) }
        set(\.cloud, cloud)
    }
}

public struct RelayControlRequest: Codable, Equatable {
    /// `hello` (state only), `model` (state, model, notices after `after`), `act` (a model action by `name`), `viewing`, `adopt` (re-evaluate who owns the relay now).
    public var op: String
    public var name: String?
    public var args: [String: String]?
    public var after: Int?
    public var flag: Bool?
    public init(op: String, name: String? = nil, args: [String: String]? = nil, after: Int? = nil, flag: Bool? = nil) {
        self.op = op; self.name = name; self.args = args; self.after = after; self.flag = flag
    }
}

public struct RelayControlReply: Codable, Equatable {
    public var ok: Bool
    public var error: String?
    public var state: AgentRelayState?
    public var version: String?
    public var pid: Int32?
    public var model: RelayModelSnapshot?
    public var notices: [RemoteNotice]?
    /// The sequence number of the newest notice in the agent's ring; the next `model` call passes it as `after`.
    public var noticeSeq: Int?
    /// Counts how often the agent saved the preferences itself (shared preferences from another device): the app reloads when it moves.
    public var prefsRevision: Int?
    /// Names one run of the agent (new at every start): a different value means the notice ring began again, whatever its sequence numbers say. Absent from older agents.
    public var epoch: String?
    /// Why a `waiting` agent is not running the relay yet, as one of our own sentences (a localization key, `RelayErrorMessage`): a locked Keychain, say. Absent when it has
    /// no reason to give (it is only waiting for the app to let go of the owner lock) and from older agents.
    public var reason: String?
    public init(ok: Bool, error: String? = nil, state: AgentRelayState? = nil, version: String? = nil, pid: Int32? = nil, model: RelayModelSnapshot? = nil,
                notices: [RemoteNotice]? = nil, noticeSeq: Int? = nil, prefsRevision: Int? = nil, epoch: String? = nil, reason: String? = nil) {
        self.epoch = epoch; self.reason = reason
        self.ok = ok; self.error = error; self.state = state; self.version = version; self.pid = pid; self.model = model
        self.notices = notices; self.noticeSeq = noticeSeq; self.prefsRevision = prefsRevision
    }
}

/// The actions of the Devices page, by name. The agent applies them to its `RelayModel`; the app's `RelayRemote` sends them.
public enum RelayModelActions {
    public static func invoke(_ name: String, args: [String: String], on m: RelayModel) -> Bool {
        let a: (String) -> String = { args[$0] ?? "" }
        switch name {
        case "setUp": m.setUp(a("url"), a("secret"), a("name"))
        case "join": m.join(a("link"), a("name"))
        case "setSyncing": m.setSyncing(a("on") == "1")
        // the page sets its own field before it calls the action; the agent's model has to follow, or the next snapshot would flip the switch back
        case "setPollHere": m.pollHere = a("on") == "1"; m.setPollHere(a("on") == "1")
        case "setNotifyOn": guard let v = NotifyOn(rawValue: a("value")) else { return false }; m.notifyOn = v; m.setNotifyOn(v)
        case "revoke": m.revoke(a("id"))
        case "confirmRevocation": m.confirmRevocation(a("id"))
        case "leave": m.leave()
        case "startPairing": m.startPairing()
        case "cancelPairing": m.cancelPairing()
        case "approvePairing": guard !a("fingerprint").isEmpty else { return false }; m.approvePairing(a("fingerprint"))
        case "rejectPairing": m.rejectPairing()
        case "enableCloudAgent": m.enableCloudAgent(a("token"))
        case "disableCloudAgent": m.disableCloudAgent()
        default: return false
        }
        return true
    }
}

public enum RelayControlError: Error, Equatable {
    case socketPathTooLong, cannotCreate(Int32), alreadyServing, cannotBind(Int32), unreachable(Int32), badReply, timedOut
}

#if canImport(Darwin)
private let maxLine = 1 << 20

private func makeSockaddr(_ path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw RelayControlError.socketPathTooLong }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in for (i, b) in bytes.enumerated() { raw[i] = b }; raw[bytes.count] = 0 }
    return addr
}

private func configure(_ fd: Int32, timeout: TimeInterval) {
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

private func connectTo(_ path: String, timeout: TimeInterval) throws -> Int32 {
    var addr = try makeSockaddr(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw RelayControlError.cannotCreate(errno) }
    configure(fd, timeout: timeout)
    let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard rc == 0 else { let e = errno; close(fd); throw RelayControlError.unreachable(e) }
    return fd
}

private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    var offset = 0
    return data.withUnsafeBytes { raw in
        while offset < raw.count {
            let n = send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
            if n <= 0 { return false }
            offset += n
        }
        return true
    }
}

/// Reads up to the next newline (the newline is dropped). nil at EOF before any byte, on a timeout or when the line is too long.
private func readLine(_ fd: Int32, carry: inout Data) -> Data? {
    while true {
        if let i = carry.firstIndex(of: 0x0a) {
            let line = carry.subdata(in: carry.startIndex..<i)
            carry.removeSubrange(carry.startIndex...i)
            return line
        }
        guard carry.count < maxLine else { return nil }
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = recv(fd, &buf, buf.count, 0)
        if n <= 0 { return nil }
        carry.append(contentsOf: buf[0..<n])
    }
}

/// The agent's end. One thread accepts, each connection is served on a global queue until it closes.
public final class RelayControlServer {
    public typealias Handler = (RelayControlRequest) -> RelayControlReply
    public let path: String
    private let handler: Handler
    private var listener: Int32 = -1
    private var running = false
    private let lock = NSLock()

    public init(path: String, handler: @escaping Handler) { self.path = path; self.handler = handler }

    public func start() throws {
        var addr = try makeSockaddr(path)
        // a socket file nobody listens on is a leftover of a crash; one that answers belongs to a live agent
        if FileManager.default.fileExists(atPath: path) {
            if let probe = try? connectTo(path, timeout: 1) { close(probe); throw RelayControlError.alreadyServing }
            unlink(path)
        }
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // `createDirectory` leaves a directory that already exists as it is (maybe 0755 from an older build, or made by somebody else): the socket's folder is always 0700
        chmod(dir, 0o700)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RelayControlError.cannotCreate(errno) }
        let umaskBefore = umask(0o177)          // the socket is created 0600
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(umaskBefore)
        guard rc == 0 else { let e = errno; close(fd); throw RelayControlError.cannotBind(e) }
        chmod(path, 0o600)
        guard listen(fd, 64) == 0 else { let e = errno; close(fd); unlink(path); throw RelayControlError.cannotBind(e) }
        lock.lock(); listener = fd; running = true; lock.unlock()
        let t = Thread { [weak self] in self?.acceptLoop(fd) }
        t.name = "waitboard.relay-control"
        t.start()
    }

    public func stop() {
        lock.lock(); let fd = listener; running = false; listener = -1; lock.unlock()
        guard fd >= 0 else { return }
        shutdown(fd, SHUT_RDWR); close(fd)
        unlink(path)
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func acceptLoop(_ fd: Int32) {
        while isRunning {
            let c = accept(fd, nil, nil)
            if c < 0 { if !isRunning { return }; if errno == EINTR { continue }; return }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(c, &uid, &gid) == 0, uid == geteuid() else { close(c); continue }
            configure(c, timeout: 10)
            DispatchQueue.global().async { [handler] in
                defer { close(c) }
                var carry = Data()
                while let line = readLine(c, carry: &carry) {
                    let reply: RelayControlReply
                    if let req = try? JSONDecoder().decode(RelayControlRequest.self, from: line) { reply = handler(req) } else { reply = RelayControlReply(ok: false, error: "bad request") }
                    guard var out = try? Self.encoder.encode(reply) else { return }
                    out.append(0x0a)
                    if !writeAll(c, out) { return }
                }
            }
        }
    }

    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
}

/// The app's end: one connection per request, short timeouts. Every failure is an error; "no agent" is the normal answer on a Mac without one.
public struct RelayControlClient {
    public let path: String
    public var timeout: TimeInterval
    public init(path: String = RelayPaths.controlSocket(), timeout: TimeInterval = 3) { self.path = path; self.timeout = timeout }

    public func send(_ request: RelayControlRequest) throws -> RelayControlReply {
        let fd = try connectTo(path, timeout: timeout)
        defer { close(fd) }
        var out = try RelayControlServer.encoder.encode(request)
        out.append(0x0a)
        guard writeAll(fd, out) else { throw RelayControlError.badReply }
        var carry = Data()
        guard let line = readLine(fd, carry: &carry) else { throw RelayControlError.timedOut }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        guard let reply = try? d.decode(RelayControlReply.self, from: line) else { throw RelayControlError.badReply }
        return reply
    }

    /// The agent's relay state, or nil when no agent answers.
    public func hello() -> RelayControlReply? { (try? send(RelayControlRequest(op: "hello"))).flatMap { $0.ok ? $0 : nil } }
}
#endif
