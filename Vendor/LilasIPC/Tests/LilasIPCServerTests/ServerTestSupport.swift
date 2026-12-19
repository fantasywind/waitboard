import Darwin
import Foundation
import LilasIPC
import XCTest
@testable import LilasIPCServer

final class RecordingAudit: AuditLog, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [AuditEntry] = []
    var entries: [AuditEntry] { lock.withLock { stored } }
    func record(_ entry: AuditEntry) { lock.withLock { stored.append(entry) } }
}

struct StubConfig: ConfigProvider {
    func get(keys: [String]?) throws -> [String: IPCScalar] { ["mode": "quiet"] }
    func set(values: [String: IPCScalar]) throws -> [String: IPCScalar] { values }
}

enum Frames {
    static func request(_ id: Int, _ method: String, _ params: [String: Any] = [:]) -> String {
        var object: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if !params.isEmpty { object["params"] = params }
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

/// One blocking test client over a raw socket (so it can send any bytes).
final class RawClient {
    private let fd: Int32
    private var buffer = Data()

    init(path: String) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var quiet: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &quiet, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw POSIXError(.ECONNREFUSED) }
    }

    deinit { close(fd) }

    /// Raw bytes, no newline added.
    func send(partial text: String) {
        let data = Array(text.utf8)
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress!, data.count) }
    }

    func send(_ text: String) {
        let data = Array((text + "\n").utf8)
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress!, data.count) }
    }

    /// Next response line as JSON, or nil on EOF or a 3 s stall.
    func readJSON(timeoutMs: Int = 3000) -> [String: Any]? {
        while true {
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
                return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
            }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, Int32(timeoutMs)) > 0 else { return nil }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }

    func call(_ id: Int, _ method: String, _ params: [String: Any] = [:]) -> [String: Any]? {
        send(Frames.request(id, method, params))
        return readJSON()
    }
}

func errorCode(_ response: [String: Any]?) -> Int? {
    ((response?["error"] as? [String: Any])?["code"]) as? Int
}

/// An IPC server on a private socket with a recording audit and a registry
/// holding normal actions and one high-risk one.
final class ServerFixture {
    let directory: String
    let socketPath: String
    let server: IPCServer
    let audit = RecordingAudit()
    let ran = Locked<[String]>([])

    init(
        rateLimiter: RateLimiter = RateLimiter(),
        audit extraAudit: AuditLog? = nil,
        requestDeadlineMs: Int = 10_000,
        confirmationClock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
        statusViews: [String: @Sendable () throws -> StatusResult] = [:]
    ) throws {
        directory = try makeSocketDirectory()
        socketPath = directory + "/s.sock"
        let registry = ActionRegistry()
        let ran = self.ran
        try registry.registerAction(CapabilityAction(id: "loop.pause", title: "Pause")) { args in
            ran.mutate { $0.append("loop.pause") }
            return ActionOutcome(ok: true, summary: "paused \(args.count) args")
        }
        try registry.registerAction(CapabilityAction(id: "loop.resume")) { _ in ActionOutcome(ok: true) }
        try registry.registerAction(CapabilityAction(id: "approval.approve", risk: .high)) { _ in
            ran.mutate { $0.append("approval.approve") }
            return ActionOutcome(ok: true)
        }
        try registry.registerAction(CapabilityAction(id: "loop.long")) { _ in
            ActionOutcome(ok: true, summary: String(repeating: "x", count: 200))
        }
        let sink = MultiAudit([audit] + (extraAudit.map { [$0] } ?? []))
        server = IPCServer(configuration: IPCServerConfiguration(
            tool: "test-daemon", version: "1.2.3", registry: registry,
            status: { StatusResult(health: .ok, summary: "all good") },
            statusViews: statusViews,
            config: StubConfig(), audit: sink, rateLimiter: rateLimiter,
            requestDeadlineMs: requestDeadlineMs, confirmationClock: confirmationClock
        ))
        try server.listen(path: socketPath)
    }

    func client() throws -> RawClient { try RawClient(path: socketPath) }

    func stop() {
        server.stop()
        try? FileManager.default.removeItem(atPath: directory)
    }

    /// Waits for the audit to reach `count` entries (the audit is written on the server thread).
    func waitForAudit(_ count: Int) -> [AuditEntry] {
        for _ in 0..<100 where audit.entries.count < count { usleep(20_000) }
        return audit.entries
    }
}

struct MultiAudit: AuditLog {
    let sinks: [AuditLog]
    init(_ sinks: [AuditLog]) { self.sinks = sinks }
    func record(_ entry: AuditEntry) { sinks.forEach { $0.record(entry) } }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    var current: Value { lock.withLock { value } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&value) } }
}

/// A private 0700 directory with a short path (sockaddr_un is 104 bytes).
func makeSocketDirectory() throws -> String {
    var template = Array((NSTemporaryDirectory() + "ipc-XXXXXX").utf8CString)
    guard mkdtemp(&template) != nil else { throw POSIXError(.EIO) }
    let path = String(cString: template)
    chmod(path, 0o700)
    return path
}
