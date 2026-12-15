import Darwin
import Foundation

/// Client-side connection checks: the socket must exist, be a socket (not a
/// symlink), belong to the current user, and sit in a real directory of the
/// current user that grants group and other nothing. A socket another user
/// planted is never trusted.
public enum SocketSecurity {
    /// - Parameter uid: the expected owner; the process's uid by default.
    public static func check(path: String, uid: uid_t = getuid()) throws {
        var socketStat = stat()
        guard lstat(path, &socketStat) == 0 else {
            throw IPCError.unavailable(errno == ENOENT ? .noSocket : .connectFailed(errno: errno))
        }
        guard socketStat.st_mode & S_IFMT == S_IFSOCK else {
            throw IPCError.unavailable(.notASocket)
        }
        guard socketStat.st_uid == uid else {
            throw IPCError.unavailable(.foreignOwner)
        }
        let directory = (path as NSString).deletingLastPathComponent
        var dirStat = stat()
        guard lstat(directory.isEmpty ? "." : directory, &dirStat) == 0 else {
            throw IPCError.unavailable(.connectFailed(errno: errno))
        }
        guard dirStat.st_mode & S_IFMT == S_IFDIR, dirStat.st_uid == uid else {
            throw IPCError.unavailable(.foreignOwner)
        }
        guard dirStat.st_mode & 0o077 == 0 else {
            throw IPCError.unavailable(.insecureDirectory)
        }
    }
}
