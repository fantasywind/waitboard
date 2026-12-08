// `waitboard usage` (hidden): what WaitBoard itself spent in the last minutes, per request category, read from history.sqlite.
import Foundation
import WaitBoardCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum UsageReport {
    /// A fixed-width table. `per hour` scales the window to 60 minutes so a short measurement can be compared with the hourly budget.
    public static func render(_ rows: [History.CategoryUsage], minutes: Int) -> String {
        func pad(_ s: String, _ w: Int) -> String { String(repeating: " ", count: max(0, w - s.count)) + s }
        func perHour(_ n: Int) -> String { minutes == 60 ? String(n) : String(Int((Double(n) * 60 / Double(minutes)).rounded())) }
        let nameWidth = max(8, rows.map(\.category.count).max() ?? 0)
        var out = ["last \(minutes) min" + (minutes == 60 ? "" : " (per hour = scaled to 60 min)"),
                   "category".padding(toLength: nameWidth, withPad: " ", startingAt: 0) + pad("rest", 7) + pad("rest/h", 8) + pad("graphql", 9) + pad("gql/h", 7) + pad("304", 7)]
        for r in rows {
            out.append(r.category.padding(toLength: nameWidth, withPad: " ", startingAt: 0) + pad(String(r.rest), 7) + pad(perHour(r.rest), 8)
                       + pad(String(r.graphqlPoints), 9) + pad(perHour(r.graphqlPoints), 7) + pad(String(r.cached), 7))
        }
        let rest = rows.reduce(0) { $0 + $1.rest }, gql = rows.reduce(0) { $0 + $1.graphqlPoints }, cached = rows.reduce(0) { $0 + $1.cached }
        out.append("total".padding(toLength: nameWidth, withPad: " ", startingAt: 0) + pad(String(rest), 7) + pad(perHour(rest), 8)
                   + pad(String(gql), 9) + pad(perHour(gql), 7) + pad(String(cached), 7))
        return out.joined(separator: "\n")
    }

    public static func main(_ args: [String], history: History = History(), now: Date = Date()) -> Int32 {
        var minutes = 60
        if let i = args.firstIndex(of: "--minutes") {
            guard i + 1 < args.count, let m = Int(args[i + 1]), m > 0, m <= 120 else {
                FileHandle.standardError.write(Data("waitboard: --minutes takes 1 to 120\n".utf8)); return WaitExit.usage
            }
            minutes = m
        }
        let rows = history.usageByCategory(from: now.addingTimeInterval(-Double(minutes) * 60), to: now.addingTimeInterval(1))
        print(render(rows, minutes: minutes))
        return 0
    }
}
