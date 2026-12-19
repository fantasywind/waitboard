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
    /// A `PeerGate` refused the connected peer before anything was sent; the code is the gate's own.
    case peerRejected(String)
}

public enum IPCError: Error, Equatable, Sendable {
    case unavailable(IPCUnavailableReason)
    case timedOut(afterMs: Int)
    case connectionLost(String)
    case malformedResponse
    case responseTooLarge(limit: Int)
    /// The peer answered with a JSON-RPC error.
    case remote(code: Int, message: String)
    /// A high-risk `invoke` was not run: a human has to confirm it first. The
    /// id names the pending confirmation (the nonce travels only in the
    /// `confirmation.requested` event, never in this error).
    case confirmationRequired(id: String)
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
