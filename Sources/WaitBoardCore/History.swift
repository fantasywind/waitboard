// Local history in SQLite (~/Library/Application Support/WaitBoard): how long jobs and runs took,
// used for estimates, plus the notification de-duplication keys and the record of messages sent to sessions.
import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

public final class History {
    private var db: OpaquePointer?
    private let lock = NSLock()
    /// "Now" for rows written without an explicit time. Tests (the golden recorder) drive it; the app keeps the wall clock.
    public var clock: () -> Date = { Date() }

    public static var defaultPath: String {
        let dir = Paths.dataDir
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
        CREATE TABLE IF NOT EXISTS train_runs(
          repo TEXT NOT NULL, number INTEGER NOT NULL, title TEXT, url TEXT, started_at REAL NOT NULL, ended_at REAL, outcome TEXT NOT NULL,
          members TEXT, removed TEXT, reason TEXT, resolved INTEGER NOT NULL DEFAULT 0, author TEXT, PRIMARY KEY(repo, number));
        CREATE INDEX IF NOT EXISTS train_runs_repo_started ON train_runs(repo, started_at);
        CREATE TABLE IF NOT EXISTS train_member_cache(
          repo TEXT NOT NULL, number INTEGER NOT NULL, title TEXT, author TEXT, url TEXT, merged INTEGER NOT NULL DEFAULT 0, seen_at REAL NOT NULL,
          PRIMARY KEY(repo, number));
        CREATE TABLE IF NOT EXISTS train_log_state(repo TEXT PRIMARY KEY, backfilled_at REAL, updated_at REAL, latest_closed_at REAL);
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
        addMissingColumns([("author", "TEXT")], to: "train_runs")
        addMissingColumns([("updated_at", "REAL"), ("latest_closed_at", "REAL"), ("classifier", "INTEGER"), ("backfill_pages", "INTEGER")], to: "train_log_state")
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
                          conclusion: String? = nil, seenAt: Date? = nil) {
        let seenAt = seenAt ?? clock()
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

    /// The rows the TypeScript engine's series port holds, for shadow start: jobs, runs, runner counts and backfilled runs newer than `since`
    /// (times in epoch milliseconds, `data` as the engine's `HistoryStore` writes it). Notified keys are left out on purpose.
    public func seedRows(since: Date) -> [(table: String, key: String, at: Double, data: String)] {
        var out: [(table: String, key: String, at: Double, data: String)] = []
        let cut = since.timeIntervalSince1970
        func json(_ o: [String: Any]) -> String { String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data("{}".utf8), as: UTF8.self) }
        run("""
            SELECT job_id, repo, labels, workflow, queued_at, started_at, completed_at, seen_at, runner_name, job_name, run_id, head_branch, conclusion
            FROM job_samples WHERE seen_at >= ?
            """, [cut]) { st in
            let id = Int(sqlite3_column_int64(st, 0))
            let seen = sqlite3_column_double(st, 7) * 1000
            var o: [String: Any] = ["id": id, "repo": Self.text(st, 1) ?? "", "labels": Self.text(st, 2) ?? "", "workflow": Self.text(st, 3) ?? "",
                                    "queuedAt": sqlite3_column_double(st, 4) * 1000, "startedAt": sqlite3_column_double(st, 5) * 1000,
                                    "completedAt": sqlite3_column_double(st, 6) * 1000, "seenAt": seen]
            if let v = Self.text(st, 8) { o["runnerName"] = v }
            if let v = Self.text(st, 9) { o["jobName"] = v }
            if sqlite3_column_type(st, 10) != SQLITE_NULL { o["runID"] = Int(sqlite3_column_int64(st, 10)) }
            if let v = Self.text(st, 11) { o["headBranch"] = v }
            if let v = Self.text(st, 12) { o["conclusion"] = v }
            out.append(("jobs", String(id), seen, json(o)))
        }
        run("SELECT run_id, repo, workflow, duration, success, seen_at FROM run_samples WHERE seen_at >= ?", [cut]) { st in
            let id = Int(sqlite3_column_int64(st, 0))
            let seen = sqlite3_column_double(st, 5) * 1000
            out.append(("runs", String(id), seen, json(["id": id, "repo": Self.text(st, 1) ?? "", "workflow": Self.text(st, 2) ?? "",
                                                        "duration": sqlite3_column_double(st, 3), "success": sqlite3_column_int64(st, 4) != 0, "seenAt": seen])))
        }
        run("SELECT ts, org, arch, online, busy FROM runner_counts WHERE ts >= ?", [cut]) { st in
            let ts = sqlite3_column_double(st, 0) * 1000
            let org = Self.text(st, 1) ?? ""
            let arch = Self.text(st, 2) ?? ""
            out.append(("runnerCounts", "\(org.lowercased())|\(arch)", ts, json(["org": org, "arch": arch, "ts": ts, "online": Int(sqlite3_column_int64(st, 3)), "busy": Int(sqlite3_column_int64(st, 4))])))
        }
        run("SELECT run_id, created_at FROM backfill_runs WHERE created_at >= ?", [cut]) { st in
            let id = Int(sqlite3_column_int64(st, 0))
            out.append(("backfilled", String(id), sqlite3_column_double(st, 1) * 1000, json(["runID": id])))
        }
        // the hourly meter's events, so a second engine starts from the same spend the first one carries (JS `UsageMeter.create` reads table "usage")
        run("SELECT ts, kind, points, COALESCE(category, 'other') FROM usage_events WHERE ts >= ?", [cut]) { st in
            let ts = sqlite3_column_double(st, 0) * 1000
            out.append(("usage", Self.text(st, 3) ?? "other", ts, json(["kind": Self.text(st, 1) ?? "rest", "points": Int(sqlite3_column_int64(st, 2))])))
        }
        return out
    }

    /// One reading of how many runners of an architecture were online and busy.
    public func recordRunnerCount(org: String, arch: String, online: Int, busy: Int, at: Date = Date()) {
        run("INSERT INTO runner_counts VALUES(?,?,?,?,?)", [at.timeIntervalSince1970, org, arch, online, busy])
    }

    /// Organizations that have had a runner online since `since`.
    public func runnerOrgs(since: Date) -> [String] {
        var out: [String] = []
        run("SELECT DISTINCT org FROM runner_counts WHERE ts >= ? AND online > 0", [since.timeIntervalSince1970]) { st in
            if let org = Self.text(st, 0) { out.append(org) }
        }
        return out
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
        run("INSERT OR REPLACE INTO run_samples VALUES(?,?,?,?,?,?)", [id, repo, workflow, duration, success ? 1 : 0, clock().timeIntervalSince1970])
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

    /// Forget job and run durations and the departure log (everything except notification de-duplication). The `notified` keys stay: dropping them would re-announce every CI result still on the board.
    public func clearAll() {
        run("DELETE FROM job_samples", [])
        run("DELETE FROM run_samples", [])
        run("DELETE FROM runner_counts", [])
        run("DELETE FROM backfill_runs", [])
        // the departure log too: it is rebuilt from GitHub (a backfill) or from the holder's snapshot
        run("DELETE FROM train_runs", [])
        run("DELETE FROM train_member_cache", [])
        run("DELETE FROM train_log_state", [])
    }

    public func purge(olderThanDays days: Int, now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970
        run("DELETE FROM job_samples WHERE seen_at < ?", [cutoff])
        run("DELETE FROM run_samples WHERE seen_at < ?", [cutoff])
        run("DELETE FROM notified WHERE at < ?", [cutoff])
        run("DELETE FROM runner_counts WHERE ts < ?", [cutoff])
        run("DELETE FROM backfill_runs WHERE created_at < ?", [cutoff])
        run("DELETE FROM usage_events WHERE ts < ?", [now.addingTimeInterval(-UsageMeter.retention).timeIntervalSince1970])
        purgeTrainLog(now: now)
    }

    // MARK: merge train departure log

    private static let trainRunColumns = "repo, number, title, url, started_at, ended_at, outcome, members, removed, reason, resolved, author"

    private static func json<T: Encodable>(_ v: T) -> String { (try? JSONEncoder().encode(v)).map { String(decoding: $0, as: UTF8.self) } ?? "[]" }
    private static func unjson<T: Decodable>(_ s: String?, as: T.Type) -> T? { s.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(T.self, from: $0) } }

    private static func trainRun(_ st: OpaquePointer) -> TrainRun {
        TrainRun(repo: text(st, 0) ?? "", number: Int(sqlite3_column_int64(st, 1)), title: text(st, 2) ?? "", url: text(st, 3) ?? "",
                 startedAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 4)),
                 endedAt: sqlite3_column_type(st, 5) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(st, 5)),
                 outcome: text(st, 6).flatMap(TrainOutcome.init(rawValue:)) ?? .unknown,
                 members: unjson(text(st, 7), as: [TrainRunMember].self) ?? [], removed: unjson(text(st, 8), as: [Int].self) ?? [],
                 reason: text(st, 9), resolved: sqlite3_column_int64(st, 10) != 0, author: text(st, 11))
    }

    /// The repo is stored lowercased, so `Acme/Widget` and `acme/widget` are one repo (the runs read back carry the lowercase slug; their `url` keeps GitHub's spelling).
    public func saveTrainRun(_ r: TrainRun) {
        run("INSERT OR REPLACE INTO train_runs(\(Self.trainRunColumns)) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
            [r.repo.lowercased(), r.number, r.title, r.url, r.startedAt.timeIntervalSince1970, r.endedAt.map { $0.timeIntervalSince1970 } ?? NSNull(),
             r.outcome.rawValue, Self.json(r.members), Self.json(r.removed), r.reason ?? NSNull(), r.resolved ? 1 : 0, r.author ?? NSNull()])
    }

    /// Writes a run that is still on the road only when the row is new or still open, in one statement: a refresh on another thread may have ended it in between.
    public func saveOpenTrainRun(_ r: TrainRun) {
        run("""
            INSERT INTO train_runs(\(Self.trainRunColumns)) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(repo, number) DO UPDATE SET title = excluded.title, url = excluded.url, started_at = excluded.started_at, ended_at = excluded.ended_at,
              outcome = excluded.outcome, members = excluded.members, removed = excluded.removed, reason = excluded.reason, resolved = excluded.resolved, author = excluded.author
            WHERE train_runs.outcome = 'onTheRoad'
            """,
            [r.repo.lowercased(), r.number, r.title, r.url, r.startedAt.timeIntervalSince1970, r.endedAt.map { $0.timeIntervalSince1970 } ?? NSNull(),
             r.outcome.rawValue, Self.json(r.members), Self.json(r.removed), r.reason ?? NSNull(), r.resolved ? 1 : 0, r.author ?? NSNull()])
    }

    public func trainRun(repo: String, number: Int) -> TrainRun? {
        var out: TrainRun?
        run("SELECT \(Self.trainRunColumns) FROM train_runs WHERE repo = ? AND number = ?", [repo.lowercased(), number]) { out = Self.trainRun($0) }
        return out
    }

    /// Trains of a repo that left at or after `since`, newest first.
    public func trainRuns(repo: String, since: Date) -> [TrainRun] {
        var out: [TrainRun] = []
        run("SELECT \(Self.trainRunColumns) FROM train_runs WHERE repo = ? AND started_at >= ? ORDER BY started_at DESC, number DESC",
            [repo.lowercased(), since.timeIntervalSince1970]) { out.append(Self.trainRun($0)) }
        return out
    }

    /// Trains recorded as still on the road, and closed ones whose comment or members are not read yet: what a refresh has left to settle.
    public func unsettledTrainRuns(repo: String) -> [TrainRun] {
        var out: [TrainRun] = []
        run("SELECT \(Self.trainRunColumns) FROM train_runs WHERE repo = ? AND (outcome = 'onTheRoad' OR resolved = 0) ORDER BY started_at DESC",
            [repo.lowercased()]) { out.append(Self.trainRun($0)) }
        return out
    }

    /// Title, author and merged flag of a closed or merged PR, kept for good: a finished PR does not change.
    public func cachedTrainMember(repo: String, number: Int) -> TrainRunMember? {
        var out: TrainRunMember?
        run("SELECT number, title, author, url, merged FROM train_member_cache WHERE repo = ? AND number = ?", [repo.lowercased(), number]) { st in
            out = TrainRunMember(number: Int(sqlite3_column_int64(st, 0)), title: Self.text(st, 1) ?? "", author: Self.text(st, 2), url: Self.text(st, 3) ?? "",
                                 merged: sqlite3_column_int64(st, 4) != 0)
        }
        return out
    }

    public func cacheTrainMember(repo: String, _ m: TrainRunMember, at: Date = Date()) {
        run("INSERT OR REPLACE INTO train_member_cache(repo, number, title, author, url, merged, seen_at) VALUES(?,?,?,?,?,?,?)",
            [repo.lowercased(), m.number, m.title, m.author ?? NSNull(), m.url, m.merged ? 1 : 0, at.timeIntervalSince1970])
    }

    public func trainLogBackfilledAt(repo: String) -> Date? {
        var out: Date?
        run("SELECT backfilled_at FROM train_log_state WHERE repo = ?", [repo.lowercased()]) { st in
            if sqlite3_column_type(st, 0) != SQLITE_NULL { out = Date(timeIntervalSince1970: sqlite3_column_double(st, 0)) }
        }
        return out
    }

    /// Trains of a repo stored as unknown by an older classifier become unsettled again, once per version, so the next refresh reads them anew.
    /// Returns how many were reopened.
    @discardableResult
    public func reopenUnknownTrainRuns(repo: String, classifier: Int) -> Int {
        let key = repo.lowercased()
        var stored = 0
        run("SELECT classifier FROM train_log_state WHERE repo = ?", [key]) { stored = Int(sqlite3_column_int64($0, 0)) }
        guard stored < classifier else { return 0 }
        var changed = 0
        run("SELECT COUNT(*) FROM train_runs WHERE repo = ? AND outcome = 'unknown' AND resolved = 1", [key]) { changed = Int(sqlite3_column_int64($0, 0)) }
        run("UPDATE train_runs SET resolved = 0 WHERE repo = ? AND outcome = 'unknown' AND resolved = 1", [key])
        run("INSERT INTO train_log_state(repo, classifier) VALUES(?,?) ON CONFLICT(repo) DO UPDATE SET classifier = excluded.classifier", [key, classifier])
        return changed
    }

    /// `pages`: how deep the backfill was allowed to read; a later build that reads deeper backfills once more.
    public func markTrainLogBackfilled(repo: String, at: Date, pages: Int = 0) {
        run("""
            INSERT INTO train_log_state(repo, backfilled_at, backfill_pages) VALUES(?,?,?)
            ON CONFLICT(repo) DO UPDATE SET backfilled_at = excluded.backfilled_at, backfill_pages = excluded.backfill_pages
            """, [repo.lowercased(), at.timeIntervalSince1970, pages])
    }

    /// How many pages the last backfill of a repo was allowed to read (0 when it was recorded before this was kept).
    public func trainLogBackfillPages(repo: String) -> Int {
        var out = 0
        run("SELECT backfill_pages FROM train_log_state WHERE repo = ?", [repo.lowercased()]) { out = Int(sqlite3_column_int64($0, 0)) }
        return out
    }


    /// When the log of a repo was last brought up to date, by this device's own request or by a snapshot from the device that holds the lease.
    public func trainLogUpdatedAt(repo: String) -> Date? {
        var out: Date?
        run("SELECT updated_at FROM train_log_state WHERE repo = ?", [repo.lowercased()]) { st in
            if sqlite3_column_type(st, 0) != SQLITE_NULL { out = Date(timeIntervalSince1970: sqlite3_column_double(st, 0)) }
        }
        return out
    }

    public func markTrainLogUpdated(repo: String, at: Date) {
        run("INSERT INTO train_log_state(repo, updated_at) VALUES(?,?) ON CONFLICT(repo) DO UPDATE SET updated_at = excluded.updated_at", [repo.lowercased(), at.timeIntervalSince1970])
    }

    /// The newest close among the trains this device read from GitHub itself.
    public func trainLogLatestClosedAt(repo: String) -> Date? {
        var out: Date?
        run("SELECT latest_closed_at FROM train_log_state WHERE repo = ?", [repo.lowercased()]) { st in
            if sqlite3_column_type(st, 0) != SQLITE_NULL { out = Date(timeIntervalSince1970: sqlite3_column_double(st, 0)) }
        }
        return out
    }

    public func markTrainLogLatestClosed(repo: String, at: Date) {
        run("INSERT INTO train_log_state(repo, latest_closed_at) VALUES(?,?) ON CONFLICT(repo) DO UPDATE SET latest_closed_at = excluded.latest_closed_at", [repo.lowercased(), at.timeIntervalSince1970])
    }

    /// Accounts that opened trains of a repo with a member GitHub reports as merged: the repo's integrators, whose closing comments are believed on each
    /// other's trains. Merged comes from the member cache, which only the pulls API fills; the stored outcome and the members' merged flags are not used,
    /// since a train's own comment may set them. An account with write access could still list merged PRs in a train of its own; that only lets it relabel
    /// how trains ended in this log, which is a display.
    /// CROSS JOIN fixes the order: left to itself SQLite reads every member list once per cached member of the repo, seconds instead of milliseconds.
    public func trainIntegrators(repo: String) -> Set<String> {
        var out = Set<String>()
        run("""
            SELECT DISTINCT r.author FROM train_runs r CROSS JOIN json_each(r.members) j
            CROSS JOIN train_member_cache c ON c.repo = r.repo AND c.number = json_extract(j.value, '$.number') AND c.merged = 1
            WHERE r.repo = ? AND r.author IS NOT NULL
            """, [repo.lowercased()]) {
            if let a = Self.text($0, 0), !a.isEmpty { out.insert(a.lowercased()) }
        }
        return out
    }

    /// Repos that have trains in the log.
    public func trainLogRepos() -> [String] {
        var out: [String] = []
        run("SELECT DISTINCT repo FROM train_runs ORDER BY repo", []) { out.append(Self.text($0, 0) ?? "") }
        return out
    }

    /// The departure log keeps `TrainLog.retentionDays` days whatever the general history setting says.
    public func purgeTrainLog(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Double(TrainLog.retentionDays) * 86400).timeIntervalSince1970
        run("DELETE FROM train_runs WHERE started_at < ?", [cutoff])
        run("DELETE FROM train_member_cache WHERE seen_at < ?", [cutoff])
    }
}
