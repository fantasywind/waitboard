// `waitboard relay status`: what the app wrote to relay.json and state.json. No network, no secrets.
import Foundation
import WaitBoardCore

public enum RelayStatusCLI {
    public static func main(_ args: [String], directory: String = WaitFiles.supportDir) -> Int32 {
        guard args.first == "status" else { FileHandle.standardError.write(Data("usage: waitboard relay status [--json]\n".utf8)); return WaitExit.usage }
        let path = directory + "/relay.json"
        guard let data = FileManager.default.contents(atPath: path), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if args.contains("--json") { print("{\"mode\":\"standalone\"}") } else { print("mode: standalone (this Mac polls GitHub on its own)") }
            return 0
        }
        if args.contains("--json") { print(String(decoding: data, as: UTF8.self)); return 0 }
        let source = WaitState.read(path: directory + "/state.json")?.source
        print("mode: relay")
        print(TerminalText.clean("relay: \(o["relay"] as? String ?? "?")"))
        print(TerminalText.clean("this device: \(o["device"] as? String ?? "?")"))
        print(TerminalText.clean("lease: \(o["state"] as? String ?? "?") (epoch \(o["leaseEpoch"] as? Int ?? 0))"))
        print(TerminalText.clean("holder: \(source?.holder ?? (o["holder"] as? String) ?? "nobody")\(source.map { $0.holderKind.map { " (\($0))" } ?? "" } ?? "")"))
        if let at = (o["lastViewAt"] as? String).flatMap({ ISO8601DateFormatter().date(from: $0) }) { print("last view: \(WaitEvaluator.short(Date().timeIntervalSince(at))) ago") }
        print("degraded: \((o["degraded"] as? Bool) == true ? "yes" : "no")")
        return 0
    }
}
