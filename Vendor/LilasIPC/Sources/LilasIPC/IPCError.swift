import Foundation

/// Why the daemon cannot be used right now. The request was never sent.
public enum IPCUnavailableReason: Equatable, Sendable {
    case noSocket
    /// Something other than a socket (a symlink included) sits at the path.
    case notASocket
    /// The socket or its directory belongs to another user, or the directory
    /// is not a real directory.
    case foreignOwner
    /// The directory grants group or other any permission (expected 0700).
    case insecureDirectory
    case pathTooLong
    /// Nobody listens (a stale socket file).
    case refused
    case connectTimedOut
    case connectFailed(errno: Int32)
    /// Something answered, but its code is not the server the client expects
    /// (see `IPCServerVerifier`); nothing was sent to it.
    case untrustedServer
}

public enum IPCError: Error, Equatable, Sendable {
    case unavailable(IPCUnavailableReason)
    case timedOut(afterMs: Int)
    case connectionLost(String)
    case malformedResponse
    case responseTooLarge(limit: Int)
    /// The peer answered with a JSON-RPC error.
    case remote(code: Int, message: String)
    case decodingFailed(String)
    /// The peer speaks another protocol major; the client is degraded and
    /// refuses every method except `hello`.
    case incompatibleProtocol(server: String?)
    /// A read-level result carried `body`, `text` or `token`.
    case forbiddenField(String)

    public var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }
}
