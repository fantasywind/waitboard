import Foundation
import LilasIPC

/// What a method needs from the caller. `invoke` of a high-risk action is
/// `highRisk`; `invoke` and `config.set` are `write`; the rest are `read`.
public enum AuthLevel: String, Sendable, Equatable {
    case read
    case write
    case highRisk = "high-risk"
}

public enum AuthSource: String, Sendable, Equatable {
    case verifiedPeer = "verified-peer"
    case pairingToken = "pairing-token"
}

/// What one connection presented. The peer is set only after the injected
/// verifier accepted the caller's code signature; the token is whatever the
/// request carried in `params.auth.token` (not yet checked).
public struct ConnectionCredentials: Sendable, Equatable {
    public let peer: VerifiedPeer?
    public let pairingToken: String?

    public init(peer: VerifiedPeer? = nil, pairingToken: String? = nil) {
        self.peer = peer
        self.pairingToken = pairingToken
    }
}

public struct AuthRequest: Sendable, Equatable {
    public let connectionId: Int
    public let method: String
    public let level: AuthLevel
    /// Action id for `invoke`.
    public let action: String?
    public let credentials: ConnectionCredentials

    public init(connectionId: Int, method: String, level: AuthLevel, action: String?, credentials: ConnectionCredentials) {
        self.connectionId = connectionId
        self.method = method
        self.level = level
        self.action = action
        self.credentials = credentials
    }
}

public enum AuthDecision: Sendable, Equatable {
    case allowed(AuthSource)
    case denied(reason: String)
}

public protocol Authorizer: Sendable {
    func authorize(_ request: AuthRequest) -> AuthDecision
}

/// Read level for anyone who can reach the (0600) socket; nothing else.
public struct ReadOnlyAuthorizer: Authorizer {
    public init() {}

    public func authorize(_ request: AuthRequest) -> AuthDecision {
        request.level == .read
            ? .allowed(.verifiedPeer)
            : .denied(reason: "write access needs a verified peer or token")
    }
}

/// The default policy of the server, in order:
///
/// 1. A connection that presents a token is judged by the token alone (an
///    unknown, expired or revoked token is denied even for read level).
/// 2. Otherwise a code-signature-verified peer may do everything.
/// 3. Otherwise only read level.
///
/// Nothing is ever allowed on a failed or missing verification: the peer is
/// only set after the verifier said yes.
public struct DefaultAuthorizer: Authorizer {
    private let pairing: PairingAuthorizer

    public init(pairing: PairingAuthorizer) {
        self.pairing = pairing
    }

    public func authorize(_ request: AuthRequest) -> AuthDecision {
        if request.credentials.pairingToken != nil {
            return pairing.authorize(request)
        }
        if request.credentials.peer != nil {
            return .allowed(.verifiedPeer)
        }
        return ReadOnlyAuthorizer().authorize(request)
    }
}
