// `waitboard history --json [--range 1h|24h|7d|30d]`: time series from the local history. Reads files only; no API call.
import Foundation
import WaitBoardCore

public enum HistoryCLI {
    public static let usageText = "usage: waitboard history --json [--range 1h|24h|7d|30d]"

    public static func main(_ args: [String], historyPath: String = Paths.dataDir + "/history.sqlite", statePath: String = WaitFiles.statePath,
                            summaryPath: String = BoardSummary.path, now: Date = Date()) -> Int32 {
        var range = HistoryReport.Range.day
        var json = false
        var rest = args[...]
        while let a = rest.popFirst() {
            switch a {
            case "--json": json = true
            case "--range":
                guard let v = rest.popFirst().flatMap(HistoryReport.Range.init(rawValue:)) else {
                    WaitCLI.stderr("waitboard: --range is 1h, 24h, 7d or 30d\n" + usageText); return WaitExit.usage
                }
                range = v
            case "--help", "-h": print(usageText); return 0
            default: WaitCLI.stderr("waitboard: unknown option \(a)\n" + usageText); return WaitExit.usage
            }
        }
        guard json else { WaitCLI.stderr(usageText); return WaitExit.usage }
        guard FileManager.default.fileExists(atPath: historyPath) else {
            WaitCLI.stderr("waitboard: no history yet; start the WaitBoard app first")
            return 1
        }
        do {
            let report = try HistoryReport.report(path: historyPath, range: range, state: WaitState.read(path: statePath), summary: BoardSummary.read(path: summaryPath), now: now)
            let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .withoutEscapingSlashes])
            print(String(decoding: data, as: UTF8.self))
            return 0
        } catch {
            WaitCLI.stderr("waitboard: cannot read the history: \(error)")
            return 1
        }
    }
}
