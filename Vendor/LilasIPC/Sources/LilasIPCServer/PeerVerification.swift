import Darwin
import Foundation
import LilasIPC
import Security

/// A caller whose code signature was verified.
public struct VerifiedPeer: Sendable, Equatable {
    /// Signing identifier (bundle id).
    public let identifier: String
    public let teamId: String?

    public init(identifier: String, teamId: String? = nil) {
        self.identifier = identifier
        self.teamId = teamId
    }
}

/// What the kernel says about the other end of a connection. The audit token
/// names one exact process instance (it carries the pid version), so a reused
/// pid is not mistaken for the original caller. A pid alone is never trusted.
public struct PeerEvidence: Sendable, Equatable {
    public let auditToken: Data
    public let pid: Int32?

    public init(auditToken: Data, pid: Int32? = nil) {
        self.auditToken = auditToken
        self.pid = pid
    }

    /// Reads `LOCAL_PEERTOKEN` (and `LOCAL_PEERPID` for logs) off a connected
    /// Unix socket. Nil when the kernel cannot say (the caller already left).
    public static func read(fd: Int32) -> PeerEvidence? {
        var token = Data(count: MemoryLayout<audit_token_t>.size)
        var length = socklen_t(token.count)
        let status = token.withUnsafeMutableBytes { raw in
            getsockopt(fd, Self.solLocal, Self.localPeerToken, raw.baseAddress, &length)
        }
        guard status == 0, Int(length) == MemoryLayout<audit_token_t>.size else { return nil }
        var pid: pid_t = 0
        var pidLength = socklen_t(MemoryLayout<pid_t>.size)
        let pidStatus = getsockopt(fd, Self.solLocal, Self.localPeerPid, &pid, &pidLength)
        return PeerEvidence(auditToken: token, pid: pidStatus == 0 ? pid : nil)
    }

    private static let solLocal: Int32 = 0
    private static let localPeerPid: Int32 = 0x002
    private static let localPeerToken: Int32 = 0x006
}

public enum PeerVerification: Sendable, Equatable {
    case verified(VerifiedPeer)
    /// Anything else is a rejection; the reason is for the audit and logs.
    case rejected(String)
}

/// Decides who a caller is from kernel evidence. Injected, so tests replace
/// the real code-signature check with a stand-in.
public protocol PeerVerifier: Sendable {
    func verify(_ evidence: PeerEvidence?) -> PeerVerification
}

/// Rejects every caller. The default when no verifier is configured.
public struct DenyAllPeerVerifier: PeerVerifier {
    public init() {}
    public func verify(_ evidence: PeerEvidence?) -> PeerVerification { .rejected("no verifier configured") }
}

/// Which signed programs count as first-party callers.
public struct PeerPolicy: Sendable, Equatable {
    /// Accepted signing identifiers (bundle ids).
    public let identifiers: Set<String>
    /// Developer ID team. Set for release builds: the caller must chain to
    /// Apple and carry this Team ID in its leaf certificate.
    public let teamId: String?
    /// Development only: accept an identifier-only requirement (ad-hoc builds
    /// have no certificate chain and no Team ID). Release builds leave it off.
    public let allowAdHoc: Bool
    /// The caller must run with the hardened runtime (blocks library
    /// injection). On whenever a Team ID is required.
    public let requireHardenedRuntime: Bool

    public init(
        identifiers: Set<String>,
        teamId: String? = nil,
        allowAdHoc: Bool = false,
        requireHardenedRuntime: Bool? = nil
    ) {
        self.identifiers = identifiers
        self.teamId = teamId
        self.allowAdHoc = allowAdHoc
        self.requireHardenedRuntime = requireHardenedRuntime ?? (teamId != nil)
    }

    /// Code requirements, one per accepted identifier. Empty (reject all) when
    /// the policy names neither a Team ID nor the ad-hoc switch, or any
    /// identifier or Team ID is not a plain token.
    public var requirements: [String] {
        guard !identifiers.isEmpty, teamId != nil || allowAdHoc else { return [] }
        let plain = { (value: String) -> Bool in
            !value.isEmpty && value.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" || $0 == "_"
            }
        }
        guard identifiers.allSatisfy(plain), teamId.map(plain) ?? true else { return [] }
        return identifiers.sorted().map { identifier in
            if let teamId {
                return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(teamId)\""
            }
            return "identifier \"\(identifier)\""
        }
    }
}

/// Verifies a caller with the Security framework, from its audit token:
///
/// 1. the running process still matches its signature (dynamic check),
/// 2. the file on disk also matches (strict static check, catches a binary
///    modified after signing),
/// 3. it satisfies one of the policy's requirements (Team ID plus identifier),
/// 4. hardened runtime is on when the policy asks for it.
///
/// Any failure, or a token that no longer names a live process, rejects.
public struct SecCodePeerVerifier: PeerVerifier {
    public let policy: PeerPolicy

    private static let hardenedRuntimeFlag: UInt32 = 0x10000

    public init(policy: PeerPolicy) {
        self.policy = policy
    }

    public func verify(_ evidence: PeerEvidence?) -> PeerVerification {
        guard let evidence else { return .rejected("no peer evidence") }
        let requirements = policy.requirements
        guard !requirements.isEmpty else { return .rejected("policy accepts nobody") }

        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit: evidence.auditToken] as CFDictionary
        let lookup = SecCodeCopyGuestWithAttributes(nil, attributes, [], &code)
        guard lookup == errSecSuccess, let code else { return .rejected("guest-lookup-failed \(lookup)") }

        let dynamic = SecCodeCheckValidity(code, [], nil)
        guard dynamic == errSecSuccess else { return .rejected("dynamic-invalid \(dynamic)") }

        var staticCode: SecStaticCode?
        let staticLookup = SecCodeCopyStaticCode(code, [], &staticCode)
        guard staticLookup == errSecSuccess, let staticCode else { return .rejected("static-lookup-failed \(staticLookup)") }
        let strict = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        let staticValid = SecStaticCodeCheckValidity(staticCode, strict, nil)
        guard staticValid == errSecSuccess else { return .rejected("static-invalid \(staticValid)") }

        var matched = false
        for text in requirements {
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
                  let requirement
            else { continue }
            if SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
               SecStaticCodeCheckValidity(staticCode, strict, requirement) == errSecSuccess {
                matched = true
                break
            }
        }
        guard matched else { return .rejected("requirement-not-satisfied") }

        var infoRef: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef
        )
        guard infoStatus == errSecSuccess, let info = infoRef as? [String: Any],
              let identifier = info[kSecCodeInfoIdentifier as String] as? String,
              policy.identifiers.contains(identifier)
        else { return .rejected("signing-info-unavailable") }
        let teamId = info[kSecCodeInfoTeamIdentifier as String] as? String
        if let expected = policy.teamId, teamId != expected { return .rejected("team-mismatch") }
        if policy.requireHardenedRuntime {
            let flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
            guard flags & Self.hardenedRuntimeFlag != 0 else { return .rejected("hardened-runtime-off") }
        }
        return .verified(VerifiedPeer(identifier: identifier, teamId: teamId))
    }
}
