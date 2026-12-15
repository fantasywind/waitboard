import CryptoKit
import Foundation
import LilasIPCServer
import Security

/// How a verified caller is announced to the daemon, in two steps that only
/// meet in the daemon:
///
/// 1. `record`: a line on the announce channel (descriptor 4, inherited from
///    the daemon at spawn). It names the verified identity, a one-time token
///    and an HMAC-SHA256 `proof` under the key the daemon handed this gate.
/// 2. `bindLine`: `gate.bind {token}` as the first request on the
///    connection to the daemon socket. The daemon joins the two by token and
///    binds that connection to the identity.
///
/// A program that connects to the daemon socket itself can send a bind line,
/// but without a record on the inherited channel no token is known, so it
/// binds nothing, whatever key it may hold.
enum GateProof {
    static let method = "gate.bind"
    private static let domain = "lilas-gate-attach-v2"

    static func proof(key: Data, token: String, identifier: String, teamId: String, pid: Int32) -> String {
        let message = [domain, token, identifier, teamId, String(pid)].joined(separator: "\n")
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func record(key: Data, peer: VerifiedPeer, pid: Int32, token: String) -> Data {
        let teamId = peer.teamId ?? ""
        return line([
            "type": "attach",
            "token": token,
            "identifier": peer.identifier,
            "teamId": teamId,
            "pid": Int(pid),
            "proof": proof(key: key, token: token, identifier: peer.identifier, teamId: teamId, pid: pid),
        ])
    }

    static func readyRecord() -> Data { line(["type": "ready"]) }

    static func bindLine(token: String) -> Data {
        line(["jsonrpc": "2.0", "id": 0, "method": method, "params": ["token": token]])
    }

    private static func line(_ body: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
        data.append(0x0A)
        return data
    }

    /// True for a one-line `{"result":{"ok":true}}` answer.
    static func isAccepted(_ line: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              object["error"] == nil,
              let result = object["result"] as? [String: Any]
        else { return false }
        return result["ok"] as? Bool == true
    }

    static func makeNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
