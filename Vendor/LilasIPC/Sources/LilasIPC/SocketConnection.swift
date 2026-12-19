import Darwin
import Foundation

/// A point in time on the monotonic clock.
struct Deadline {
    private let end: UInt64

    init(milliseconds: Int) {
        end = DispatchTime.now().uptimeNanoseconds + UInt64(max(milliseconds, 0)) * 1_000_000
    }

    var remainingMs: Int {
        let now = DispatchTime.now().uptimeNanoseconds
        guard end > now else { return 0 }
        return Int((end - now + 999_999) / 1_000_000)
    }
}

/// Vets the peer of a freshly connected socket (its descriptor) before the first byte is sent: `nil`
/// accepts, a code refuses. Meant for the one request that carries a secret.
public typealias IPCPeerGate = @Sendable (_ descriptor: Int32) -> String?

/// One blocking, line-framed connection. Only its owner thread reads and
/// closes; `shutdownWrite` is the one call safe from another thread.
final class SocketConnection: @unchecked Sendable {
    private let fd: Int32
    private var buffer: NdjsonLineBuffer
    private var queued: [Data] = []
    private var closed = false

    /// Security-checks the path, then connects.
    /// `peerGate` runs on the connected descriptor before this initializer returns, so before any byte
    /// can be sent: whoever it vets is the peer of the very connection the caller then writes to.
    init(path: String, uid: uid_t, maxLineBytes: Int, timeoutMs: Int, peerGate: IPCPeerGate? = nil) throws {
        try SocketSecurity.check(path: path, uid: uid)
        let connected = try Self.connect(path: path, deadline: Deadline(milliseconds: timeoutMs))
        if let code = peerGate?(connected) {
            Darwin.close(connected)
            throw IPCError.unavailable(.peerRejected(code))
        }
        fd = connected
        buffer = NdjsonLineBuffer(maxLineBytes: maxLineBytes)
    }

    deinit { close() }

    func close() {
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }

    /// Wakes a reader blocked in `readLine`: it sees EOF.
    func interrupt() {
        shutdown(fd, SHUT_RDWR)
    }

    func send(_ data: Data, timeoutMs: Int) throws {
        let deadline = Deadline(milliseconds: timeoutMs)
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { raw in
                write(fd, raw.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if written > 0 {
                offset += written
                continue
            }
            let code = errno
            if written < 0 && (code == EAGAIN || code == EINTR) {
                guard try Self.wait(fd: fd, events: Int16(POLLOUT), deadline: deadline) else {
                    throw IPCError.timedOut(afterMs: timeoutMs)
                }
                continue
            }
            throw offset == 0
                ? IPCError.unavailable(.connectFailed(errno: code))
                : IPCError.connectionLost(String(cString: strerror(code)))
        }
    }

    /// The next line, or nil when the peer closed. `pollMs` bounds one wait;
    /// a nil `timeoutMs` waits without limit, waking every `pollMs` to call
    /// `shouldStop`.
    func readLine(timeoutMs: Int?, pollMs: Int = 200, shouldStop: () -> Bool = { false }) throws -> Data? {
        if !queued.isEmpty { return queued.removeFirst() }
        let deadline = timeoutMs.map { Deadline(milliseconds: $0) }
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if shouldStop() { return nil }
            let slice = min(pollMs, deadline?.remainingMs ?? pollMs)
            if try Self.wait(fd: fd, events: Int16(POLLIN), deadline: Deadline(milliseconds: slice)) {
                let count = read(fd, &chunk, chunk.count)
                if count == 0 { return nil }
                if count < 0 {
                    let code = errno
                    if code == EAGAIN || code == EINTR { continue }
                    throw IPCError.connectionLost(String(cString: strerror(code)))
                }
                queued.append(contentsOf: try buffer.append(Data(chunk[0..<count])))
                if !queued.isEmpty { return queued.removeFirst() }
            } else if let deadline, deadline.remainingMs == 0 {
                throw IPCError.timedOut(afterMs: timeoutMs ?? 0)
            }
        }
    }

    // MARK: - Socket helpers

    private static func connect(path: String, deadline: Deadline) throws -> Int32 {
        var address = sockaddr_un()
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw IPCError.unavailable(.pathTooLong)
        }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.unavailable(.connectFailed(errno: errno)) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 { return fd }
        let code = errno
        guard code == EINPROGRESS || code == EINTR else {
            Darwin.close(fd)
            throw IPCError.unavailable(reason(errno: code))
        }
        guard try wait(fd: fd, events: Int16(POLLOUT), deadline: deadline) else {
            Darwin.close(fd)
            throw IPCError.unavailable(.connectTimedOut)
        }
        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
        guard soError == 0 else {
            Darwin.close(fd)
            throw IPCError.unavailable(reason(errno: soError))
        }
        return fd
    }

    private static func reason(errno code: Int32) -> IPCUnavailableReason {
        switch code {
        case ENOENT: return .noSocket
        case ECONNREFUSED: return .refused
        case ENOTSOCK: return .notASocket
        default: return .connectFailed(errno: code)
        }
    }

    /// Wait until `fd` is ready; false when the deadline passed first.
    private static func wait(fd: Int32, events: Int16, deadline: Deadline) throws -> Bool {
        while true {
            let remaining = deadline.remainingMs
            guard remaining > 0 else { return false }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(remaining, Int(Int32.max))))
            if ready > 0 { return true }
            if ready == 0 { return false }
            if errno == EINTR { continue }
            throw IPCError.connectionLost(String(cString: strerror(errno)))
        }
    }
}
