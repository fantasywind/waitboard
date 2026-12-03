// Local history in SQLite (~/Library/Application Support/WaitBoard): how long jobs and runs took,
// used for estimates, plus the notification de-duplication keys.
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
        exec("""
        CREATE TABLE IF NOT EXISTS job_samples(
          job_id INTEGER PRIMARY KEY, repo TEXT, labels TEXT, workflow TEXT,
          queued_at REAL, started_at REAL, completed_at REAL, seen_at REAL);
        CREATE TABLE IF NOT EXISTS run_samples(
          run_id INTEGER PRIMARY KEY, repo TEXT, workflow TEXT, duration REAL, success INTEGER, seen_at REAL);
        CREATE TABLE IF NOT EXISTS notified(key TEXT PRIMARY KEY, at REAL);
        """)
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
            default: sqlite3_bind_null(st, idx)
            }
        }
        while sqlite3_step(st) == SQLITE_ROW { rows?(st) }
    }

    // MARK: jobs and runs

    public func recordJob(id: Int, repo: String, labels: [String], workflow: String, queuedAt: Date, startedAt: Date, completedAt: Date) {
        run("INSERT OR REPLACE INTO job_samples VALUES(?,?,?,?,?,?,?,?)",
            [id, repo, Self.labelKey(labels), workflow, queuedAt.timeIntervalSince1970, startedAt.timeIntervalSince1970,
             completedAt.timeIntervalSince1970, Date().timeIntervalSince1970])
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
    }

    public func purge(olderThanDays days: Int, now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Double(days) * 86400).timeIntervalSince1970
        run("DELETE FROM job_samples WHERE seen_at < ?", [cutoff])
        run("DELETE FROM run_samples WHERE seen_at < ?", [cutoff])
        run("DELETE FROM notified WHERE at < ?", [cutoff])
    }
}
