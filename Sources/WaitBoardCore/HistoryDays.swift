// `days` of `waitboard history --json`: finished runs counted per repository and local calendar day, so a front end can draw a
// month without the job list, which keeps only the newest jobs. A day that was not read says so instead of counting as quiet.
import Foundation

enum HistoryDays {
    /// Today and the days before it; the app keeps about this much history.
    static let count = 30
    /// Failed job names listed per repository and day; `failed_jobs_more` counts the rest.
    static let nameLimit = 5

    /// A finished job on the user's own runners. `runID` and `conclusion` are nil in rows an older release wrote.
    struct Row {
        let repo: String
        let runID: Int?
        let jobID: Int
        let name: String
        let workflow: String
        let queued: Double
        let started: Double
        let completed: Double
        let conclusion: String?
    }
    struct Source {
        var rows: [Row] = []
        /// Times of the runner readings, per organization (lowercased).
        var readings: [String: [Double]] = [:]
        /// The oldest job or reading in the database.
        var recordFrom: Double?
    }

    private struct Run {
        let repo: String
        let day: Int
        let outcome: String
        let failed: [String]
        let seconds: Double
    }
    private struct Tally {
        var passed = 0, failed = 0, cancelled = 0
        var names = Set<String>()
    }

    /// The starts of the days and the end of the last one: a day the clocks changed in is as long as it was.
    static func bounds(now: Date, calendar: Calendar) -> [Date] {
        let today = calendar.startOfDay(for: now)
        return (1 - count...1).compactMap { calendar.date(byAdding: .day, value: $0, to: today) }
    }

    private static func org(of repo: String) -> String { (repo.split(separator: "/").first.map(String.init) ?? "").lowercased() }

    /// One run from its jobs, as they are listed: the latest try of each job decides. Nil for a run that says nothing (all skipped).
    private static func run(_ jobs: [Row], bounds: [Double]) -> Run? {
        let latest = Dictionary(grouping: jobs, by: \.name).compactMap { $1.max { ($0.queued, $0.jobID) < ($1.queued, $1.jobID) } }
        guard let first = jobs.first, let end = jobs.map(\.completed).max(), let start = jobs.map(\.started).min(),
              let after = bounds.firstIndex(where: { $0 > end }), after > 0 else { return nil }
        let failed = latest.filter { RunTracker.isFailure($0.conclusion) }
        let outcome: String
        if !failed.isEmpty { outcome = "failed" }
        else if latest.contains(where: { $0.conclusion == "cancelled" }) { outcome = "cancelled" }
        else if latest.allSatisfy({ $0.conclusion == "skipped" }) { return nil }
        else { outcome = "passed" }
        return Run(repo: first.repo, day: after - 1, outcome: outcome, failed: failed.map { $0.name.isEmpty ? $0.workflow : $0.name },
                   seconds: max(0, end - start))
    }

    /// `live`: runs with a job still going, which are not finished yet. `orgs`: organizations with runners now.
    static func build(_ source: Source, live: Set<Int>, orgs: Set<String>, now: Date, calendar: Calendar) -> (days: [[String: Any]], repos: [[String: Any]]) {
        let dates = bounds(now: now, calendar: calendar)
        let edges = dates.map(\.timeIntervalSince1970)
        let at = now.timeIntervalSince1970
        let known = source.rows.filter { $0.runID != nil && $0.conclusion != nil && !live.contains($0.runID ?? 0) }
        let runs = Dictionary(grouping: known) { "\($0.repo)|\($0.runID ?? 0)" }.values.compactMap { run($0, bounds: edges) }
        var tallies = [[String: Tally]](repeating: [:], count: edges.count - 1)
        for r in runs {
            var t = tallies[r.day][r.repo] ?? Tally()
            if r.outcome == "passed" { t.passed += 1 } else if r.outcome == "cancelled" { t.cancelled += 1 } else { t.failed += 1 }
            t.names.formUnion(r.failed)
            tallies[r.day][r.repo] = t
        }
        // a day with a job that cannot be put into a run is counted short
        var short = [Set<String>](repeating: [], count: edges.count - 1)
        for row in source.rows where row.runID == nil || row.conclusion == nil {
            if let after = edges.firstIndex(where: { $0 > row.completed }), after > 0 { short[after - 1].insert(org(of: row.repo)) }
        }
        let names = Set(source.rows.map { org(of: $0.repo) }).union(source.readings.keys).union(orgs).sorted()
        // only organizations whose runners are read have spans that were not read
        let gaps = Dictionary(uniqueKeysWithValues: names.filter { orgs.contains($0) || source.readings[$0] != nil }.map { name in
            (name, Gantt.gaps(samples: (source.readings[name] ?? []).map { Date(timeIntervalSince1970: $0) }, from: dates[0], to: now))
        })
        func state(_ day: Int, _ name: String) -> String {
            let from = edges[day], to = edges[day + 1], end = min(to, at)
            guard let recordFrom = source.recordFrom, to > recordFrom, end > from else { return "none" }
            let missing = (gaps[name] ?? []).reduce(0.0) { $0 + max(0, min($1.end.timeIntervalSince1970, end) - max($1.start.timeIntervalSince1970, from)) }
            if missing / (end - from) >= 0.5 { return "none" }
            return from < recordFrom || short[day].contains(name) ? "partial" : "full"
        }
        let days: [[String: Any]] = (0..<edges.count - 1).map { day in
            let parts = calendar.dateComponents([.year, .month, .day], from: dates[day])
            let repos: [[String: Any]] = tallies[day].sorted { $0.key < $1.key }.map { repo, t in
                var row: [String: Any] = ["repo": repo, "passed": t.passed, "failed": t.failed, "cancelled": t.cancelled]
                if !t.names.isEmpty {
                    row["failed_jobs"] = Array(t.names.sorted().prefix(nameLimit))
                    row["failed_jobs_more"] = max(0, t.names.count - nameLimit)
                }
                return row
            }
            return [
                "date": String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0),
                "from": Int(edges[day]), "to": Int(edges[day + 1]),
                "read": Dictionary(uniqueKeysWithValues: names.map { ($0, state(day, $0)) }), "repos": repos,
            ]
        }
        let repos: [[String: Any]] = Dictionary(grouping: runs, by: \.repo).sorted { $0.key < $1.key }.map { repo, list in
            let seconds = median(list.filter { $0.outcome == "passed" }.map(\.seconds))
            return ["repo": repo, "median_seconds": seconds.map { Int($0.rounded()) as Any } ?? NSNull()]
        }
        return (days, repos)
    }
}
