// `waitboard shadow`: what the shadow run (TypeScript engine beside the Swift one) has seen so far. Reads the app's files, no network.
import Foundation
import WaitBoardCore

public enum ShadowCLI {
    public static func main(_ args: [String]) -> Int32 {
        let json = args.contains("--json")
        var last = 10
        if let i = args.firstIndex(of: "--diffs"), i + 1 < args.count, let n = Int(args[i + 1]) { last = max(0, n) }
        guard let s = ShadowStats.load() else {
            FileHandle.standardError.write(Data("waitboard shadow: no shadow run recorded in \(Paths.logDir) (start the app with WB_ENGINE=shadow)\n".utf8))
            return 1
        }
        if json {
            let data = (try? WaitJSON.encoder.encode(s)) ?? Data("{}".utf8)
            print(String(decoding: data, as: UTF8.self))
            return 0
        }
        func mb(_ b: Int) -> String { String(format: "%.1f MB", Double(b) / 1_048_576) }
        print("""
        shadow \(s.state)  since \(s.startedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "-")  last \(s.updatedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "-")
        rounds compared   \(s.rounds)   with differences \(s.roundsWithDiffs)   differences \(s.diffs) (plan \(s.planDiffs))
        js errors         \(s.jsErrors)   skipped \(s.skipped)   restarts \(s.resyncs)
        js time per round p50 \(String(format: "%.1f", s.jsMsP50)) ms   p95 \(String(format: "%.1f", s.jsMsP95)) ms   max \(String(format: "%.1f", s.jsMsMax)) ms
        process memory    start \(mb(s.footprintStart))   now \(mb(s.footprintNow))   max \(mb(s.footprintMax))
        """)
        if last > 0, let text = try? String(contentsOf: ShadowStats.diffLogURL, encoding: .utf8) {
            let lines = text.split(separator: "\n").suffix(last)
            if !lines.isEmpty { print("\nlast differences (\(ShadowStats.diffLogURL.path)):"); lines.forEach { print(TerminalText.clean(String($0))) } }
        }
        return 0
    }
}
