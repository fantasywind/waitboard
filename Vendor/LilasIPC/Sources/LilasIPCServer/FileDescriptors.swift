import Darwin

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
