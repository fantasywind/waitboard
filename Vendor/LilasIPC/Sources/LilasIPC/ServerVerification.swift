import Darwin
import Foundation
import Security

/// Decides whether the program on the other end of a freshly connected socket
/// is the server the client means to talk to. A client calls this before it
/// sends a single byte, so a program that unlinked the socket and bound its
/// own in the same place never sees a request.
public protocol IPCServerVerifier: Sendable {
    /// `auditToken` is nil when the kernel could not name the peer.
    func isTrusted(auditToken: Data?) -> Bool
}

/// Trusts a server whose running code is signed as the given program: the
/// code still matches its signature (dynamic and strict static check) and
/// satisfies a requirement naming its identifier and, for release builds,
/// Apple's chain and the Team ID. Anything else, or no peer, is refused.
public struct SecCodeServerVerifier: IPCServerVerifier {
    public let requirement: String?

    /// - Parameters:
    ///   - identifier: the signing identifier of the server (the gate).
    ///   - teamId: Developer ID Team ID; release builds always set it.
    ///   - allowAdHoc: development only; an identifier-only match, used when
    ///     no Team ID is given. Without either the verifier trusts nobody.
    public init(identifier: String, teamId: String? = nil, allowAdHoc: Bool = false) {
        let plain = { (value: String) -> Bool in
            !value.isEmpty && value.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-" || $0 == "_"
            }
        }
        guard plain(identifier), teamId.map(plain) ?? true else {
            requirement = nil
            return
        }
        if let teamId {
            requirement = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(teamId)\""
        } else {
            requirement = allowAdHoc ? "identifier \"\(identifier)\"" : nil
        }
    }

    public func isTrusted(auditToken: Data?) -> Bool {
        guard let auditToken, let requirement else { return false }
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit: auditToken] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var parsed: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess, let parsed else { return false }
        let strict = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        return SecCodeCheckValidity(code, [], parsed) == errSecSuccess
            && SecStaticCodeCheckValidity(staticCode, strict, parsed) == errSecSuccess
    }
}

enum PeerToken {
    /// `LOCAL_PEERTOKEN` of a connected Unix socket: names the exact process
    /// instance at the other end.
    static func read(fd: Int32) -> Data? {
        var token = Data(count: MemoryLayout<audit_token_t>.size)
        var length = socklen_t(token.count)
        let status = token.withUnsafeMutableBytes { raw in
            getsockopt(fd, 0, 0x006, raw.baseAddress, &length)
        }
        guard status == 0, Int(length) == MemoryLayout<audit_token_t>.size else { return nil }
        return token
    }
}
