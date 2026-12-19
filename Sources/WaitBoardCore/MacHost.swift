// The Mac host mode of waitboard-agent: a LaunchAgent that polls GitHub for the Mac, so the app does not have to.
// One poller at a time: while the agent's heartbeat file is fresh and its process is alive, the app only reads and draws.
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum MacHost {
    /// Where the app's files live (honours `WB_DATA_DIR`, like the app); the agent keeps its own identity and history one level below.
    public static var supportDir: String { Paths.dataDir }
    public static var agentDir: String { supportDir + "/agent" }
    public static var presencePath: String { supportDir + "/agent-alive.json" }
    public static var lockPath: String { supportDir + "/agent.lock" }
}

/// "I am the poller": the agent holds an exclusive flock on this file while it polls (the whole run unpaired, only as lease holder paired).
/// The kernel drops the lock when the process dies, SIGKILL included, so the app takes the polling back at once; a poll of any length keeps it held.
public final class AgentLock {
    private var fd: Int32
    private init(fd: Int32) { self.fd = fd }
    deinit { release() }

    /// nil when another process holds it.
    public static func tryAcquire(path: String = MacHost.lockPath) -> AgentLock? {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return AgentLock(fd: fd)
    }

    /// The descriptor that holds the flock: a test checks that it is not inherited by child processes (`gh`, `launchctl`), which would keep the lock after the agent died.
    var descriptorForTests: Int32 { fd }

    public func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN); close(fd); fd = -1
    }

    /// True while some process holds the lock. The app asks this before every poll: it takes the lock for an instant and gives it back.
    public static func isHeld(path: String = MacHost.lockPath) -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }
        let fd = open(path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return errno == EWOULDBLOCK
    }
}

/// Who the poller is (pid, last turn). Informational: whether it polls is decided by `AgentLock`.
public struct AgentPresence: Codable, Equatable {
    public var pid: Int32
    public var updatedAt: Date
    public var version: String
    public init(pid: Int32, updatedAt: Date, version: String = waitBoardVersion) { self.pid = pid; self.updatedAt = updatedAt; self.version = version }

    public func write(path: String = MacHost.presencePath) throws {
        try WaitJSON.writeAtomically(try WaitJSON.encoder.encode(self), to: path, privateToOwner: true)
    }

    public static func read(path: String = MacHost.presencePath) -> AgentPresence? {
        guard let d = FileManager.default.contents(atPath: path) else { return nil }
        return try? WaitJSON.decoder.decode(AgentPresence.self, from: d)
    }

    public static func remove(path: String = MacHost.presencePath) { try? FileManager.default.removeItem(atPath: path) }
}
