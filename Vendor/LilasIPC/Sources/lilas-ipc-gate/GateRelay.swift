import Darwin
import Foundation
import LilasIPCServer

/// Serves one caller: decides who it is, connects to the daemon, and relays
/// bytes both ways.
///
/// - Verified caller: the daemon is told who it is (a record on the announce
///   channel, then `gate.bind` on the connection)
///   before any byte of the caller's reaches it. If the daemon does not
///   accept, the caller is dropped; it never falls back to an unverified
///   connection that looks verified.
/// - Caller whose signature check failed: relayed as-is, with no attach, so
///   the daemon treats it as read-only (or by pairing token, if it presents
///   one). The gate never sends an identity it did not verify.
/// - Caller the kernel cannot name any more: dropped.
final class GateRelay: @unchecked Sendable {
    let verifier: PeerVerifier
    let key: Data
    /// Writes one line to the announce channel (descriptor 4).
    let announce: @Sendable (Data) -> Bool
    let connectUpstream: @Sendable () -> Int32?
    let log: @Sendable (String) -> Void
    let attachTimeoutMs: Int32

    private let lock = NSLock()
    private var active = 0
    private let maxConnections: Int

    init(
        verifier: PeerVerifier,
        key: Data,
        maxConnections: Int = 64,
        attachTimeoutMs: Int32 = 5_000,
        announce: @escaping @Sendable (Data) -> Bool,
        connectUpstream: @escaping @Sendable () -> Int32?,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.verifier = verifier
        self.key = key
        self.maxConnections = maxConnections
        self.attachTimeoutMs = attachTimeoutMs
        self.announce = announce
        self.connectUpstream = connectUpstream
        self.log = log
    }

    /// Takes ownership of `client`; returns once the connection has ended.
    func serve(client: Int32, evidence: PeerEvidence?) {
        let admitted = lock.withLock { () -> Bool in
            guard active < maxConnections else { return false }
            active += 1
            return true
        }
        defer { if admitted { lock.withLock { active -= 1 } } }
        guard admitted, let evidence else {
            Darwin.close(client)
            return
        }
        let verdict = verifier.verify(evidence)
        guard let upstream = connectUpstream() else {
            writeAll(client, Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32002,\"message\":\"Daemon unavailable\"}}\n".utf8))
            Darwin.close(client)
            return
        }
        switch verdict {
        case .verified(let peer):
            guard attach(upstream: upstream, peer: peer, pid: evidence.pid ?? 0) else {
                log("attach refused for \(peer.identifier)")
                Darwin.close(upstream)
                Darwin.close(client)
                return
            }
        case .rejected(let reason):
            log("unverified caller pid=\(evidence.pid ?? 0): \(reason)")
        }
        relay(client: client, upstream: upstream)
    }

    /// Sends the attach line and waits for the daemon's one-line answer.
    private func attach(upstream: Int32, peer: VerifiedPeer, pid: Int32) -> Bool {
        let token = GateProof.makeNonce()
        guard announce(GateProof.record(key: key, peer: peer, pid: pid, token: token)),
              writeAll(upstream, GateProof.bindLine(token: token))
        else { return false }
        var answer = Data()
        var byte = [UInt8](repeating: 0, count: 1)
        while answer.count < 4096 {
            var poller = pollfd(fd: upstream, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, attachTimeoutMs) > 0 else { return false }
            guard Darwin.read(upstream, &byte, 1) == 1 else { return false }
            if byte[0] == 0x0A { return GateProof.isAccepted(answer) }
            answer.append(byte[0])
        }
        return false
    }

    private func relay(client: Int32, upstream: Int32) {
        for descriptor in [client, upstream] {
            var noSigPipe: Int32 = 1
            _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        }
        let done = DispatchGroup()
        for (source, sink) in [(client, upstream), (upstream, client)] {
            done.enter()
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 16 * 1024)
                while true {
                    let count = Darwin.read(source, &buffer, buffer.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { break }
                    guard Self.writeAll(sink, Data(buffer[0..<count])) else { break }
                }
                // The other side gets end-of-stream; a half-closed caller still
                // receives the answer to what it already sent.
                Darwin.shutdown(sink, SHUT_WR)
                done.leave()
            }
        }
        done.wait()
        Darwin.close(client)
        Darwin.close(upstream)
    }

    @discardableResult
    private func writeAll(_ descriptor: Int32, _ data: Data) -> Bool { Self.writeAll(descriptor, data) }

    static func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
        var sent = 0
        let bytes = [UInt8](data)
        while sent < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + sent, bytes.count - sent) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return false }
            sent += count
        }
        return true
    }
}

func connectUnix(path: String) -> Int32? {
    var address = sockaddr_un()
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    let result = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard result == 0 else {
        Darwin.close(descriptor)
        return nil
    }
    return descriptor
}
