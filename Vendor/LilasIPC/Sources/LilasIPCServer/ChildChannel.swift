import Darwin
import Foundation

enum FileDescriptors {
    /// Marks `descriptor` close-on-exec. `socket` and `accept` on macOS have no
    /// atomic flag for it, so this runs right after the call; a `fork`+`exec`
    /// on another thread in that gap is the only way a descriptor could leak,
    /// which is why servers are started before any child is spawned.
    static func setCloseOnExec(_ descriptor: Int32) {
        let flags = fcntl(descriptor, F_GETFD)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) }
    }

    static func hasCloseOnExec(_ descriptor: Int32) -> Bool {
        let flags = fcntl(descriptor, F_GETFD)
        return flags >= 0 && flags & FD_CLOEXEC != 0
    }
}

/// A connected `socketpair` for handing a connection to a child process
/// without any path on the file system that another program could connect to
/// (the hole spike l5-ipc-peer-verify found in a front-program design).
///
/// `serverEnd` stays with this process and is close-on-exec, so no child ever
/// gets it. `childEnd` is the only descriptor meant for inheritance: it is
/// not close-on-exec. Spawn the child, then call `closeChildEnd()` here.
///
///     let channel = try ChildChannel.make()
///     process.standardInput = FileHandle(fileDescriptor: channel.childEnd, closeOnDealloc: false)
///     try process.run()
///     channel.closeChildEnd()
///     server.serve(adoptedDescriptor: channel.serverEnd, verifiedPeer: peer)
public struct ChildChannel: Sendable, Equatable {
    public let serverEnd: Int32
    public let childEnd: Int32

    public static func make() throws -> ChildChannel {
        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        FileDescriptors.setCloseOnExec(pair[0])
        FileDescriptors.setCloseOnExec(pair[1])
        // Only the child's end is released for inheritance.
        let flags = fcntl(pair[1], F_GETFD)
        _ = fcntl(pair[1], F_SETFD, flags & ~FD_CLOEXEC)
        return ChildChannel(serverEnd: pair[0], childEnd: pair[1])
    }

    /// Closes the child's end in this process once the child holds its copy.
    public func closeChildEnd() { Darwin.close(childEnd) }
}
