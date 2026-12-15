// Who may answer on the agent's socket. The client library checks this on the connection it is about to use, before the first byte is
// sent (IPCClient.serverVerifier), so there is no gap between "verified" and "used" for a program that swapped the socket to slip into.
#if os(macOS)
import Foundation
import LilasIPC
import Security
import WaitBoardAgentIPC

public enum AgentServerTrust {
    /// The signing identifier the agent executable carries.
    public static let identifier = "waitboard-agent"

    /// Release: the agent must be signed as `identifier` by the same Team ID as this app (anchor apple generic). No Team ID, no trust.
    /// Debug: with a Team ID the same rule; without one an identifier-only match, so a locally built, ad-hoc signed agent can be tried.
    public static func verifier(isDebug: Bool = AgentIPCPaths.isDebugBuild, teamId: String? = currentTeamId()) -> IPCServerVerifier {
        SecCodeServerVerifier(identifier: identifier, teamId: teamId, allowAdHoc: isDebug && teamId == nil)
    }

    /// The Team ID this process is signed with; nil for an unsigned or ad-hoc signed build.
    public static func currentTeamId() -> String? {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(me, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
#endif
