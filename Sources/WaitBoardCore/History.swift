// Local history in SQLite (~/Library/Application Support/WaitBoard): how long jobs and runs took,
// used for estimates, plus the notification de-duplication keys and the record of messages sent to sessions.
import Foundation
import SQLite3

public final class History {
    private var db: OpaquePointer?
    private let lock = NSLock()

    public static var defaultPath: String {
        let dir = homeDirectory + "/Library/Application Support/WaitBoard"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir + "/history.sqlite"
    }

    public init(path: String = History.defaultPath) {
        guard sqlite3_open(path, &db) == SQLITE_OK else { db = nil; return }
        sqlite3_busy_timeout(db, 3000)   // the app and `waitboard usage` open the same file
        exec("""
        CREATE TABLE IF NOT EXISTS job_samples(
          job_id INTEGER PRIMARY KEY, repo TEXT, labels TEXT, workflow TEXT,
          queued_at REAL, started_at REAL, completed_at REAL, seen_at REAL);
        CREATE TABLE IF NOT EXISTS run_samples(
          run_id INTEGER PRIMARY KEY, repo TEXT, workflow TEXT, duration REAL, success INTEGER, seen_at REAL);
        CREATE TABLE IF NOT EXISTS notified(key TEXT PRIMARY KEY, at REAL);
        CREATE TABLE IF NOT EXISTS runner_counts(ts REAL, org TEXT, arch TEXT, online INTEGER, busy INTEGER);
        CREATE INDEX IF NOT EXISTS runner_counts_org_ts ON runner_counts(org, ts);
        CREATE TABLE IF NOT EXISTS backfill_runs(run_id INTEGER PRIMARY KEY, repo TEXT, created_at REAL);
        CREATE TABLE IF NOT EXISTS usage_events(ts REAL, kind TEXT, points INTEGER, category TEXT);
        CREATE INDEX IF NOT EXISTS usage_events_ts ON usage_events(ts);
        """)
        migrate()
    }

    /// Columns added to `job_samples` after the first release, each added once to databases that predate it.
    static let addedJobColumns: [(name: String, type: String)] = [
        ("runner_name", "TEXT"), ("job_name", "TEXT"), ("run_id", "INTEGER"), ("head_branch", "TEXT"), ("conclusion", "TEXT"),
    ]

    private func migrate() {
        addMissingColumns(Self.addedJobColumns, to: "job_samples")
        addMissingColumns([("category", "TEXT")], to: "usage_events")
    }

    private func addMissingColumns(_ columns: [(name: String, type: String)], to table: String) {
        var have = Set<String>()
        run("PRAGMA table_info(\(table))", []) { have.insert(Self.text($0, 1) ?? "") }
        for c in columns where !have.contains(c.name) { exec("ALTER TABLE \(table) ADD COLUMN \(c.name) \(c.type)") }
    }

    /// Column names of a table, for tests of the migration.
    func columns(of table: String) -> [String] {
        var out: [String] = []
        run("PRAGMA table_info(\(table))", []) { out.append(Self.text($0, 1) ?? "") }
        return out
    }

    private static func text(_ st: OpaquePointer, _ i: Int32) -> String? {
        sqlite3_column_type(st, i) == SQLITE_NULL ? nil : sqlite3_column_text(st, i).map { String(cString: $0) }
    }

    deinit { sqlite3_close(db) }

    @discardableResult
    private func exec(_ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }

    private func run(_ sql: String, _ binds: [Any], rows: ((OpaquePointer) -> Void)? = nil) {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let st = stmt else { return }
        defer { sqlite3_finalize(st) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case let v as Int: sqlite3_bind_int64(st, idx, Int64(v))
            case let v as Double: sqlite3_bind_double(st, idx, v)
            case let v as String: sqlite3_bind_text(st, idx, v, -1, transient)
            default: sqlite3_bind_null(st, idx)  // nil and NSNull
            }
        }
        while sqlite3_step(st) == SQLITE_ROW { rows?(st) }
    }

    // MARK: jobs and runs

    public func recordJob(id: Int, repo: String, labels: [String], workflow: String, queuedAt: Date, startedAt: Date, completedAt: Date,
                          runnerName: String? = nil, jobName: String? = nil, runID: Int? = nil, headBranch: String? = nil,
                          conclusion: String? = nil, seenAt: Date = Date()) {
        run("""
            INSERT OR REPLACE INTO job_samples(job_id, repo, labels, workflow, queued_at, started_at, completed_at, seen_at,
                                               runner_name, job_name, run_id, head_branch, conclusion)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
            """,
            [id, repo, Self.labelKey(labels), workflow, queuedAt.timeIntervalSince1970, startedAt.timeIntervalSince1970,
             completedAt.timeIntervalSince1970, seenAt.timeIntervalSince1970,
             runnerName ?? NSNull(), jobName ?? NSNull(), runID ?? NSNull(), headBranch ?? NSNull(), conclusion ?? NSNull()])
    }

    // MARK: runner history (the Gantt chart)

    /// Finished self-hosted jobs of an organization that ended after `since`.
    public func ganttJobs(org: String, since: Date) -> [GanttJob] {
        var out: [GanttJob] = []
        let escaped = org.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        run("""
            SELECT job_id, repo, labels, workflow, job_name, head_branch, runner_name, conclusion, queued_at, started_at, completed_at
            FROM job_samples WHERE completed_at >= ? AND repo LIKE ? ESCAPE '\\' AND labels LIKE '%self-hosted%' ORDER BY started_at
            """, [since.timeIntervalSince1970, escaped + "/%"]) { st in
            let runner = Self.text(st, 6) ?? ""
            guard !runner.hasPrefix("GitHub Actions") else { return }
            out.append(GanttJob(
                id: Int(sqlite3_column_int64(st, 0)), repo: Self.text(st, 1) ?? "", labels: (Self.text(st, 2) ?? "").split(separator: ",").map(String.init),
                workflow: Self.text(st, 3) ?? "", jobName: Self.text(st, 4) ?? "", branch: Self.text(st, 5) ?? "", runner: runner,
                conclusion: Self.text(st, 7), queuedAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 8)),
                startedAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 9)), completedAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 10))))
        }
        return out
    }

    /// One reading of how many runners of an architecture were online and busy.
    public func recordRunnerCount(org: String, arch: String, online: Int, busy: Int, at: Date = Date()) {
        run("INSERT INTO runner_counts VALUES(?,?,?,?,?)", [at.timeIntervalSince1970, org, arch, online, busy])
    }

    public func runnerCounts(org: String, since: Date) -> [RunnerCountSample] {
        var out: [RunnerCountSample] = []
        run("SELECT ts, arch, online, busy FROM runner_counts WHERE org = ? COLLATE NOCASE AND ts >= ? ORDER BY ts", [org, since.timeIntervalSince1970]) { st in
            out.append(RunnerCountSample(ts: Date(timeIntervalSince1970: sqlite3_column_double(st, 0)), arch: Self.text(st, 1) ?? "",
                                         online: Int(sqlite3_column_int64(st, 2)), busy: Int(sqlite3_column_int64(st, 3))))
        }
        return out
    }

    // MARK: API usage (the hourly meter survives restarts)

    public enum UsageKind: String { case rest, graphql }
    public struct UsageEvent: Equatable { public let at: Date; public let kind: UsageKind; public let points: Int; public let category: String }

    /// `points` 0 on a REST row is a 304 (not charged).
    public func recordUsage(kind: UsageKind, points: Int, category: String = "other", at: Date = Date()) {
        run("INSERT INTO usage_events(ts, kind, points, category) VALUES(?,?,?,?)", [at.timeIntervalSince1970, kind.rawValue, points, category])
    }

    public struct CategoryUsage: Equatable {
        public let category: String
        public var rest = 0          // charged REST requests
        public var cached = 0        // 304 answers
        public var graphqlPoints = 0
        public var graphqlCalls = 0
    }

    /// Spend per request category inside `[from, to)`, busiest first.
    public func usageByCategory(from: Date, to: Date) -> [CategoryUsage] {
        var table: [String: CategoryUsage] = [:]
        run("SELECT COALESCE(category, 'other'), kind, points > 0, COUNT(*), SUM(points) FROM usage_events WHERE ts >= ? AND ts < ? GROUP BY 1, 2, 3",
            [from.timeIntervalSince1970, to.timeIntervalSince1970]) { st in
            let name = Self.text(st, 0) ?? "other"
            let n = Int(sqlite3_column_int64(st, 3)), pts = Int(sqlite3_column_int64(st, 4))
            var row = table[name] ?? CategoryUsage(category: name)
            if Self.text(st, 1) == UsageKind.graphql.rawValue { row.graphqlCalls += n; row.graphqlPoints += pts }
            else if sqlite3_column_int64(st, 2) != 0 { row.rest += n } else { row.cached += n }
            table[name] = row
        }
        return table.values.sorted { ($0.rest + $0.graphqlPoints, $0.cached, $1.category) > ($1.rest + $1.graphqlPoints, $1.cached, $0.category) }
    }

    public func usageEvents(since: Date) -> [UsageEvent] {
        var out: [UsageEvent] = []
        run("SELECT ts, kind, points, category FROM usage_events WHERE ts >= ? ORDER BY ts", [since.timeIntervalSince1970]) { st in
            guard let kind = Self.text(st, 1).flatMap(UsageKind.init(rawValue:)) else { return }
            out.append(UsageEvent(at: Date(timeIntervalSince1970: sqlite3_column_double(st, 0)), kind: kind, points: Int(sqlite3_column_int64(st, 2)),
                                  category: Self.text(st, 3) ?? "other"))
        }
        return out
    }

    /// Spend per kind inside `[from, to)`.
    public func usageTotals(from: Date, to: Date) -> (rest: Int, graphql: Int) {
        var rest = 0, graphql = 0
        run("SELECT kind, SUM(points) FROM usage_events WHERE ts >= ? AND ts < ? GROUP BY kind", [from.timeIntervalSince1970, to.timeIntervalSince1970]) { st in
            let n = Int(sqlite3_column_int64(st, 1))
            if Self.text(st, 0) == UsageKind.graphql.rawValue { graphql = n } else { rest = n }
        }
        return (rest, graphql)
    }

    // MARK: backfill bookkeeping

    /// Of these workflow runs, the ones whose jobs were already fetched (a finished run never changes, so it is fetched once).
    public func backfilledRuns(among ids: [Int]) -> Set<Int> {
        guard !ids.isEmpty else { return [] }
        var found = Set<Int>()
        run("SELECT run_id FROM backfill_runs WHERE run_id IN (\(ids.map(String.init).joined(separator: ",")))", []) { found.insert(Int(sqlite3_column_int64($0, 0))) }
        return found
    }

    public func markBackfilled(runID: Int, repo: String, createdAt: Date) {
        run("INSERT OR REPLACE INTO backfill_runs VALUES(?,?,?)", [runID, repo, createdAt.timeIntervalSince1970])
    }

    public func recordRun(id: Int, repo: String, workflow: String, duration: TimeInterval, success: Bool) {
        run("INSERT OR REPLACE INTO run_samples VALUES(?,?,?,?,?,?)", [id, repo, workflow, duration, success ? 1 : 0, Date().timeIntervalSince1970])
    }

    static func labelKey(_ labels: [String]) -> String { labels.map { $0.lowercased() }.sorted().joined(separator: ",") }

    /// Median execution time of jobs with this label set over the past `days` days.
    public func medianJob(labels: [String], days: Int = 7, now: Date = Date()) -> (median: Double?, samples: Int) {
        var xs: [Double] = []
        run("SELECT completed_at - started_at FROM job_samples WHERE labels = ? AND completed_at >= ?",
            [Self.labelKey(labels), now.addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970]) { xs.append(sqlite3_column_double($0, 0)) }
        return (median(xs), xs.count)
    }

    /// Median duration of the last `last` successful runs of this workflow.
    public func medianRun(repo: String, workflow: String, last: Int = 20) -> (median: Double?, samples: Int) {
        var xs: [Double] = []
        run("SELECT duration FROM run_samples WHERE repo = ? AND workflow = ? AND success = 1 ORDER BY seen_at DESC LIMIT ?",
            [repo, workflow, last]) { xs.append(sqlite3_column_double($0, 0)) }
        return (median(xs), xs.count)
    }

    // MARK: notification de-duplication

    public func wasNotified(_ key: String) -> Bool {
        var found = false
        run("SELECT 1 FROM notified WHERE key = ?", [key]) { _ in found = true }
        return found
    }

    public func markNotified(_ key: String, at: Date = Date()) {
        run("INSERT OR REPLACE INTO notified VALUES(?,?)", [key, at.timeIntervalSince1970])
    }

    /// Forget job and run durations (everything except notification de-duplication). The `notified` keys stay: dropping them would re-announce every CI result still on the board.
    public func clearAll() {
        run("DELETE FROM job_samples", [])
        run("DELETE FROM run_samples", [])
        run("DELETE FROM runner_counts", [])
        run("DELETE FROM backfill_runs", [])
    }

    public func purge(olderThanDays days: Int, now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970
        run("DELETE FROM job_samples WHERE seen_at < ?", [cutoff])
        run("DELETE FROM run_samples WHERE seen_at < ?", [cutoff])
        run("DELETE FROM notified WHERE at < ?", [cutoff])
        run("DELETE FROM runner_counts WHERE ts < ?", [cutoff])
        run("DELETE FROM backfill_runs WHERE created_at < ?", [cutoff])
        run("DELETE FROM usage_events WHERE ts < ?", [now.addingTimeInterval(-UsageMeter.retention).timeIntervalSince1970])
    }
}
