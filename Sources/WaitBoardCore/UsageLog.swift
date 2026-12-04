// One line per whole hour in ~/Library/Logs/WaitBoard/usage.log: what WaitBoard itself spent in the hour that just ended and what the
// account had left, so a drained quota can be traced to this app or to something else sharing the token.
import Foundation

public enum UsageLog {
    public static var defaultPath: String { homeDirectory + "/Library/Logs/WaitBoard/usage.log" }

    /// `2026-12-04T14:00:00+08:00 rest=123 graphql=456 account_rest=4210/5000 account_graphql=4980/5000 by=runs-list:80,jobs:20,pr-graphql:456`
    /// `by=` lists what each category spent (REST requests, GraphQL points), busiest first; it is left out when nothing was spent.
    public static func line(hourStart: Date, rest: Int, graphql: Int, restRate: RateInfo?, graphqlRate: RateInfo?,
                            categories: [History.CategoryUsage] = [], timeZone: TimeZone = .current) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = timeZone
        f.formatOptions = [.withInternetDateTime, .withColonSeparatorInTimeZone]
        func quota(_ r: RateInfo?) -> String { r.map { "\($0.remaining)/\($0.limit)" } ?? "n/a" }
        let by = categories.filter { $0.rest + $0.graphqlPoints > 0 }.map { "\($0.category):\($0.rest + $0.graphqlPoints)" }.joined(separator: ",")
        return "\(f.string(from: hourStart)) rest=\(rest) graphql=\(graphql) account_rest=\(quota(restRate)) account_graphql=\(quota(graphqlRate))" + (by.isEmpty ? "" : " by=\(by)")
    }

    public static func append(_ line: String, to path: String = defaultPath) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data((line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

/// Call `tick` often (every minute is plenty); it writes at most one line per whole hour, covering the hour that just ended.
public final class HourlyUsageLogger {
    private let history: History
    private let rates: () -> (rest: RateInfo?, graphql: RateInfo?)
    private let write: (String) -> Void
    private let timeZone: TimeZone
    private var lastHour: Int

    public init(history: History, start: Date = Date(), timeZone: TimeZone = .current,
                rates: @escaping () -> (rest: RateInfo?, graphql: RateInfo?), write: @escaping (String) -> Void = { UsageLog.append($0) }) {
        self.history = history; self.rates = rates; self.write = write; self.timeZone = timeZone
        lastHour = Self.hour(start)
    }

    static func hour(_ d: Date) -> Int { Int((d.timeIntervalSince1970 / 3600).rounded(.down)) }

    @discardableResult
    public func tick(now: Date = Date()) -> String? {
        let current = Self.hour(now)
        guard current > lastHour else { return nil }
        lastHour = current
        let from = Date(timeIntervalSince1970: Double(current - 1) * 3600)
        let to = Date(timeIntervalSince1970: Double(current) * 3600)
        let spent = history.usageTotals(from: from, to: to)
        let r = rates()
        let text = UsageLog.line(hourStart: from, rest: spent.rest, graphql: spent.graphql, restRate: r.rest, graphqlRate: r.graphql,
                              categories: history.usageByCategory(from: from, to: to), timeZone: timeZone)
        write(text)
        return text
    }
}
