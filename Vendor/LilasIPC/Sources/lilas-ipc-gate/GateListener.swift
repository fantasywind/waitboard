import Darwin
import Foundation
import LilasIPCServer

enum GateListenError: Error, Equatable {
    case pathTooLong
    case insecureDirectory
    case addressInUse
    case notASocket
    case bindFailed(errno: Int32)
}

/// The public socket: 0600, in a 0700 directory of this user, replacing only
/// a stale socket nobody listens on.
enum GateListener {
    static func listen(path: String, replaceLive: Bool = false) throws -> Int32 {
        let directory = (path as NSString).deletingLastPathComponent
        var dirStat = stat()
        guard lstat(directory.isEmpty ? "." : directory, &dirStat) == 0,
              dirStat.st_mode & S_IFMT == S_IFDIR, dirStat.st_uid == getuid(), dirStat.st_mode & 0o077 == 0
        else { throw GateListenError.insecureDirectory }
        var existing = stat()
        if lstat(path, &existing) == 0 {
            guard existing.st_mode & S_IFMT == S_IFSOCK, existing.st_uid == getuid() else { throw GateListenError.notASocket }
            if !replaceLive, let probe = connectUnix(path: path) {
                Darwin.close(probe)
                throw GateListenError.addressInUse
            }
            unlink(path)
        }
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw GateListenError.pathTooLong }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw GateListenError.bindFailed(errno: errno) }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        let previous = umask(0o177)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let bindErrno = errno
        umask(previous)
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(descriptor, 16) == 0 else {
            Darwin.close(descriptor)
            unlink(path)
            throw GateListenError.bindFailed(errno: bound == 0 ? errno : bindErrno)
        }
        return descriptor
    }

}

/// The public socket plus a watch on it. Another program of this user can
/// unlink the socket file and bind its own in the same place; every
/// `watchInterval` the front checks that the path still names the inode it
/// bound and, if not, binds again (replacing whatever sits there) and says so.
final class GateFront: @unchecked Sendable {
    let path: String
    private let lock = NSLock()
    private var descriptor: Int32
    private var identity: (dev: dev_t, ino: ino_t)
    private let log: @Sendable (String) -> Void
    private(set) var rebinds = 0

    init(path: String, log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        self.path = path
        self.log = log
        descriptor = try GateListener.listen(path: path)
        identity = try Self.inode(of: path)
    }

    static func inode(of path: String) throws -> (dev: dev_t, ino: ino_t) {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw GateListenError.bindFailed(errno: errno) }
        return (info.st_dev, info.st_ino)
    }

    /// True when the path still names the socket this front bound.
    func isIntact() -> Bool {
        guard let now = try? Self.inode(of: path) else { return false }
        return lock.withLock { now.dev == identity.dev && now.ino == identity.ino }
    }

    /// Binds again when the path no longer names our socket. Returns whether it did.
    @discardableResult
    func rebindIfReplaced() -> Bool {
        guard !isIntact() else { return false }
        do {
            let fresh = try GateListener.listen(path: path, replaceLive: true)
            let bound = try Self.inode(of: path)
            let old = lock.withLock { () -> Int32 in
                let previous = descriptor
                descriptor = fresh
                identity = bound
                rebinds += 1
                return previous
            }
            Darwin.close(old)
            log("public socket was replaced; bound again")
            return true
        } catch {
            log("public socket was replaced and cannot be bound again: \(error)")
            return false
        }
    }

    /// Accepts until the process ends. Callers of another user are dropped.
    func acceptLoop(relay: GateRelay, watchInterval: TimeInterval = 2) {
        var lastCheck = Date()
        while true {
            if Date().timeIntervalSince(lastCheck) >= watchInterval {
                lastCheck = Date()
                rebindIfReplaced()
            }
            let current = lock.withLock { descriptor }
            var poller = pollfd(fd: current, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 200) > 0 else { continue }
            let client = accept(current, nil, nil)
            if client < 0 {
                if errno == EINTR || errno == ECONNABORTED || errno == EAGAIN || errno == EBADF { continue }
                return
            }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            var effective: uid_t = 0
            var group: gid_t = 0
            guard getpeereid(client, &effective, &group) == 0, effective == getuid() else {
                Darwin.close(client)
                continue
            }
            // Read before any thread hop: the token names this exact process.
            let evidence = PeerEvidence.read(fd: client)
            Thread.detachNewThread { relay.serve(client: client, evidence: evidence) }
        }
    }
}
