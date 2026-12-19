/// What a method is, for the audit trail. `invoke` of a high-risk action is
/// `highRisk`; `invoke` and `config.set` are `write`; the rest are `read`.
///
/// Every caller that reaches the socket is the same macOS user (socket 0600,
/// directory 0700, `getpeereid` checked at accept) and is trusted at every
/// level. High-risk actions are gated by a human confirmation instead of by
/// who the caller is: see `ConfirmationStore`.
public enum AuthLevel: String, Sendable, Equatable {
    case read
    case write
    case highRisk = "high-risk"
}
