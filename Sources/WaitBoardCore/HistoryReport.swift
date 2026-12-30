// What `waitboard history --json` prints: the local history.sqlite cut into time buckets, plus the current values from the app's files.
// Opens the database read-only, so the app that is writing it is not touched, and costs no GitHub request.
import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

public enum HistoryReport {
    public enum Range: String, CaseIterable {
        case hour = "1h", day = "24h", week = "7d", month = "30d"
        public var seconds: Int { self == .hour ? 3600 : self == .day ? 86400 : self == .week ? 7 * 86400 : 30 * 86400 }
        public var bucket: Int { self == .hour ? 60 : self == .day ? 900 : self == .week ? 7200 : 28800 }
        public var count: Int { seconds / bucket }
    }

    struct Job: Equatable { let queued: Double; let started: Double; let completed: Double; let conclusion: String? }
    struct Sample: Equatable { let at: Double; let org: String; let arch: String; let online: Int; let busy: Int }
    public struct Trip: Equatable {
        public let repo: String
        public let number: Int
        public let outcome: String
        public let startedAt: Double
        public let endedAt: Double?
        public let members: Int
        public var title = ""
        public var url = ""
        public var driver: String? = nil
        public var riders: [TrainRunMember] = []
        public var removed: [Int] = []
        public var reason: String? = nil
    }
    /// One job of the timeline, finished (history database) or still queued or running (board summary).
    struct TimelineJob: Equatable {
        let id: Int
        let runID: Int?
        let repo: String
        let name: String
        let workflow: String
        let branch: String
        let labels: [String]
        let runner: String?
        let queued: Double
        let started: Double?
        let completed: Double?
        let conclusion: String?
    }
    struct Rows: Equatable { var jobs: [Job] = []; var runSeen: [Double] = []; var samples: [Sample] = []; var trips: [Trip] = []; var timeline: [TimelineJob] = [] }

    public struct ReadError: Error, CustomStringConvertible { public let description: String }

    /// The trains listed, newest ones, whatever the range.
    static let tripLimit = 24
    /// The most jobs `jobs` lists; the newest are kept and `jobs_truncated` says some were left out.
    static let jobLimit = 2000

    // MARK: reading

    static func read(path: String, from: Double) throws -> Rows {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw ReadError(description: "cannot open the history database") }
        sqlite3_busy_timeout(db, 3000)
        func query(_ sql: String, _ since: Double?, _ row: (OpaquePointer) -> Void) throws {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let st = statement else { throw ReadError(description: String(cString: sqlite3_errmsg(db))) }
            if let since { sqlite3_bind_double(st, 1, since) }
            var code = sqlite3_step(st)
            while code == SQLITE_ROW { row(st); code = sqlite3_step(st) }
            guard code == SQLITE_DONE else { throw ReadError(description: String(cString: sqlite3_errmsg(db))) }
        }
        func text(_ st: OpaquePointer, _ i: Int32) -> String? { sqlite3_column_text(st, i).map { String(cString: $0) } }
        var rows = Rows()
        try query("SELECT queued_at, started_at, completed_at, conclusion FROM job_samples WHERE completed_at >= ?", from) { st in
            rows.jobs.append(Job(queued: sqlite3_column_double(st, 0), started: sqlite3_column_double(st, 1), completed: sqlite3_column_double(st, 2), conclusion: text(st, 3)))
        }
        try query("SELECT seen_at FROM run_samples WHERE seen_at >= ?", from) { rows.runSeen.append(sqlite3_column_double($0, 0)) }
        try query("SELECT ts, org, arch, online, busy FROM runner_counts WHERE ts >= ? ORDER BY ts", from - Gantt.gapThreshold) { st in
            rows.samples.append(Sample(at: sqlite3_column_double(st, 0), org: (text(st, 1) ?? "").lowercased(), arch: RunnerArch.normalize(text(st, 2) ?? ""),
                                       online: Int(sqlite3_column_int64(st, 3)), busy: Int(sqlite3_column_int64(st, 4))))
        }
        // one more than the limit, so a longer list is known to be cut
        try query("""
            SELECT job_id, run_id, repo, job_name, workflow, head_branch, labels, runner_name, queued_at, started_at, completed_at, conclusion FROM job_samples
            WHERE completed_at >= ? AND labels LIKE '%self-hosted%' AND COALESCE(runner_name, '') NOT LIKE 'GitHub Actions%' ORDER BY completed_at DESC LIMIT \(jobLimit + 1)
            """, from) { st in
            rows.timeline.append(TimelineJob(
                id: Int(sqlite3_column_int64(st, 0)), runID: sqlite3_column_type(st, 1) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(st, 1)), repo: text(st, 2) ?? "",
                name: text(st, 3) ?? "", workflow: text(st, 4) ?? "", branch: text(st, 5) ?? "", labels: (text(st, 6) ?? "").split(separator: ",").map(String.init),
                runner: text(st, 7), queued: sqlite3_column_double(st, 8), started: sqlite3_column_double(st, 9), completed: sqlite3_column_double(st, 10), conclusion: text(st, 11)))
        }
        try query("SELECT repo, number, outcome, started_at, ended_at, members, title, url, author, removed, reason FROM train_runs ORDER BY started_at DESC, number DESC LIMIT \(tripLimit)", nil) { st in
            func decoded<T: Decodable>(_ i: Int32, _ type: T.Type) -> T? { text(st, i).flatMap { try? JSONDecoder().decode(T.self, from: Data($0.utf8)) } }
            let riders = decoded(5, [TrainRunMember].self) ?? []
            let members = text(st, 5).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [Any] }?.count ?? 0
            rows.trips.append(Trip(repo: text(st, 0) ?? "", number: Int(sqlite3_column_int64(st, 1)), outcome: text(st, 2) ?? "unknown",
                                   startedAt: sqlite3_column_double(st, 3), endedAt: sqlite3_column_type(st, 4) == SQLITE_NULL ? nil : sqlite3_column_double(st, 4), members: members,
                                   title: text(st, 6) ?? "", url: text(st, 7) ?? "", driver: text(st, 8), riders: riders, removed: decoded(9, [Int].self) ?? [], reason: text(st, 10)))
        }
        return rows
    }

    /// What `days` is counted from: its own span, whatever the range of the report.
    static func readDays(path: String, from: Double) throws -> HistoryDays.Source {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw ReadError(description: "cannot open the history database") }
        sqlite3_busy_timeout(db, 3000)
        func query(_ sql: String, _ since: Double?, _ row: (OpaquePointer) -> Void) throws {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let st = statement else { throw ReadError(description: String(cString: sqlite3_errmsg(db))) }
            if let since { sqlite3_bind_double(st, 1, since) }
            var code = sqlite3_step(st)
            while code == SQLITE_ROW { row(st); code = sqlite3_step(st) }
            guard code == SQLITE_DONE else { throw ReadError(description: String(cString: sqlite3_errmsg(db))) }
        }
        func text(_ st: OpaquePointer, _ i: Int32) -> String? { sqlite3_column_text(st, i).map { String(cString: $0) } }
        var source = HistoryDays.Source()
        try query("""
            SELECT repo, run_id, job_id, job_name, workflow, queued_at, started_at, completed_at, conclusion FROM job_samples
            WHERE completed_at >= ? AND labels LIKE '%self-hosted%' AND COALESCE(runner_name, '') NOT LIKE 'GitHub Actions%'
            """, from) { st in
            source.rows.append(HistoryDays.Row(
                repo: text(st, 0) ?? "", runID: sqlite3_column_type(st, 1) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(st, 1)),
                jobID: Int(sqlite3_column_int64(st, 2)), name: text(st, 3) ?? "", workflow: text(st, 4) ?? "", queued: sqlite3_column_double(st, 5),
                started: sqlite3_column_double(st, 6), completed: sqlite3_column_double(st, 7), conclusion: text(st, 8)))
        }
        try query("SELECT ts, org FROM runner_counts WHERE ts >= ?", from - Gantt.gapThreshold) { st in
            source.readings[(text(st, 1) ?? "").lowercased(), default: []].append(sqlite3_column_double(st, 0))
        }
        try query("SELECT MIN(t) FROM (SELECT MIN(completed_at) AS t FROM job_samples UNION ALL SELECT MIN(ts) FROM runner_counts)", nil) { st in
            source.recordFrom = sqlite3_column_type(st, 0) == SQLITE_NULL ? nil : sqlite3_column_double(st, 0)
        }
        return source
    }

    // MARK: buckets

    struct Window {
        let from: Double
        let bucket: Double
        let count: Int
        let now: Double
        var to: Double { from + bucket * Double(count) }

        /// The window ends on the bucket boundary after `now`, so its start is never older than the range (nothing in it is purged yet).
        init(range: Range, now: Date) {
            let size = Double(range.bucket)
            self.now = now.timeIntervalSince1970
            self.bucket = size
            self.count = range.count
            self.from = (floor(self.now / size) + 1) * size - size * Double(range.count)
        }

        func index(_ t: Double) -> Int? { t >= from && t < to ? Int((t - from) / bucket) : nil }
        /// Buckets the span `[start, end)` touches; a span of no length touches the bucket it sits in.
        func indices(_ start: Double, _ end: Double) -> Swift.Range<Int> {
            guard start < to, max(end, start) >= from else { return 0..<0 }
            let first = max(0, Int(floor((start - from) / bucket)))
            let last = min(count, max(Int(ceil((end - from) / bucket)), first + 1))
            return first < last ? first..<last : 0..<0
        }
    }

    /// The most spans open at once inside each bucket.
    static func peaks(_ spans: [(Double, Double)], _ w: Window) -> [Int] {
        var events = [[(at: Double, step: Int)]](repeating: [], count: w.count)
        for (start, end) in spans where end > start {
            for i in w.indices(start, end) {
                let low = w.from + Double(i) * w.bucket
                events[i].append((max(start, low), 1))
                events[i].append((min(end, low + w.bucket), -1))
            }
        }
        return events.map { list in
            var open = 0, peak = 0
            for e in list.sorted(by: { ($0.at, $0.step) < ($1.at, $1.step) }) { open += e.step; peak = max(peak, open) }
            return peak
        }
    }

    /// Online and busy runners per architecture and bucket; nil where no sample holds. A sample holds until the next one of the same
    /// group, and never longer than `Gantt.gapThreshold`.
    static func runnerSeries(_ samples: [Sample], _ w: Window) -> [String: (online: [Int?], busy: [Int?])] {
        var out: [String: (online: [Int?], busy: [Int?])] = [:]
        let empty = [Int?](repeating: nil, count: w.count)
        for group in Dictionary(grouping: samples, by: { "\($0.org)|\($0.arch)" }).values {
            let sorted = group.sorted { $0.at < $1.at }
            var online = empty, busy = empty
            for (n, s) in sorted.enumerated() {
                let next = n + 1 < sorted.count ? sorted[n + 1].at : Double.infinity
                for i in w.indices(s.at, min(next, s.at + Gantt.gapThreshold, w.now)) {
                    online[i] = max(online[i] ?? 0, s.online)
                    busy[i] = max(busy[i] ?? 0, s.busy)
                }
            }
            let arch = sorted[0].arch
            var sum = out[arch] ?? (empty, empty)
            sum.online = zip(sum.online, online).map(add)
            sum.busy = zip(sum.busy, busy).map(add)
            out[arch] = sum
        }
        // an architecture whose samples all fall outside the window has nothing to show
        return out.filter { $0.value.online.contains { $0 != nil } }
    }

    private static func add(_ a: Int?, _ b: Int?) -> Int? { a == nil && b == nil ? nil : (a ?? 0) + (b ?? 0) }

    // MARK: current values

    public struct Current: Equatable {
        public struct Group: Equatable {
            public var arch: String
            public var online = 0, busy = 0, queued = 0
            public var oldestWait = 0.0
        }
        public var runsRunning = 0, runsQueued = 0, trainWaiting = 0
        public var groups: [Group] = []
    }

    /// From the app's files; nil when there is none or it is too old to speak for now.
    public static func current(_ state: WaitState?, summary: BoardSummary?, now: Date) -> Current? {
        guard let state, state.isFresh(now: now) else { return nil }
        let open = state.runs.filter { !$0.isComplete }
        var out = Current(runsRunning: open.filter { $0.status == "in_progress" }.count, runsQueued: open.filter { $0.status != "in_progress" }.count,
                          trainWaiting: state.trains.reduce(0) { $0 + $1.waiting })
        out.groups = Dictionary(grouping: (summary?.runners ?? []).filter { $0.total > 0 || $0.queued > 0 }, by: { RunnerArch.normalize($0.arch) }).map { arch, rows in
            Current.Group(arch: arch, online: rows.reduce(0) { $0 + $1.total }, busy: rows.reduce(0) { $0 + $1.busy },
                          queued: rows.reduce(0) { $0 + $1.queued }, oldestWait: rows.map(\.oldestWaitSeconds).max() ?? 0)
        }.sorted { $0.arch < $1.arch }
        return out
    }

    // MARK: timeline

    static func timeline(_ finished: [TimelineJob], live: [BoardSummary.LiveJob]) -> (jobs: [[String: Any]], truncated: Bool) {
        let done = Set(finished.map(\.id))
        let open = live.filter { !done.contains($0.id) }.map {
            TimelineJob(id: $0.id, runID: $0.runID, repo: $0.repo, name: $0.name, workflow: $0.workflow, branch: $0.branch, labels: $0.labels, runner: $0.runner,
                        queued: $0.queuedAt.timeIntervalSince1970, started: $0.startedAt?.timeIntervalSince1970, completed: nil, conclusion: nil)
        }
        // unfinished jobs count as the newest
        let newest = (open + finished).sorted { ($0.completed ?? .infinity, $0.queued, $0.id) > ($1.completed ?? .infinity, $1.queued, $1.id) }
        let kept = newest.prefix(jobLimit).sorted { ($0.queued, $0.id) < ($1.queued, $1.id) }
        func orNull<T>(_ v: T?) -> Any { v.map { $0 as Any } ?? NSNull() }
        let jobs: [[String: Any]] = kept.map { j in
            [
                "id": j.id, "repo": j.repo, "org": (j.repo.split(separator: "/").first.map(String.init) ?? "").lowercased(),
                "class": RunnerArch.of(labels: j.labels).lowercased(), "name": j.name, "workflow": j.workflow, "branch": j.branch,
                "runner": orNull(j.runner.flatMap { $0.isEmpty ? nil : $0 }), "queued_at": Int(j.queued), "started_at": orNull(j.started.map { Int($0) }),
                "ended_at": orNull(j.completed.map { Int($0) }), "status": j.completed != nil ? "completed" : j.started != nil ? "running" : "queued",
                "conclusion": orNull(j.conclusion), "url": orNull(j.runID.flatMap { Engine.jobURL(repo: j.repo, runID: $0, jobID: j.id) }),
            ]
        }
        return (jobs, newest.count > jobLimit)
    }

    /// Every change of the online runner count per organization and architecture. The count in force at `from`, and the first one after a gap, are listed too.
    static func capacityChanges(_ samples: [Sample], _ w: Window) -> [[String: Any]] {
        var out: [(at: Double, org: String, arch: String, online: Int)] = []
        for group in Dictionary(grouping: samples, by: { "\($0.org)|\($0.arch)" }).values {
            var previous: Sample?
            var listed: Int?
            func add(_ at: Double, _ s: Sample) { out.append((at, s.org, s.arch, s.online)); listed = s.online }
            /// The reading from before the window that still holds at its start
            var carried: Sample? { previous.flatMap { $0.at < w.from && w.from - $0.at <= Gantt.gapThreshold ? $0 : nil } }
            for s in group.sorted(by: { $0.at < $1.at }) where s.at <= w.now {
                if let p = previous, s.at - p.at > Gantt.gapThreshold { listed = nil }
                if s.at >= w.from {
                    if s.at > w.from, listed == nil, let c = carried, s.at - c.at <= Gantt.gapThreshold { add(w.from, c) }
                    if listed != s.online { add(s.at, s) } else { listed = s.online }
                } else { listed = nil }
                previous = s
            }
            if listed == nil, let c = carried { add(w.from, c) }
        }
        return out.sorted { ($0.at, $0.org, $0.arch) < ($1.at, $1.org, $1.arch) }.map { ["at": Int($0.at), "org": $0.org, "class": $0.arch.lowercased(), "online": $0.online] }
    }

    /// Spans without a runner reading per organization (the app was closed).
    static func gapSpans(_ samples: [Sample], orgs: Set<String>, _ w: Window) -> [[String: Any]] {
        let byOrg = Dictionary(grouping: samples, by: \.org)
        let from = Date(timeIntervalSince1970: w.from), to = Date(timeIntervalSince1970: w.now)
        return orgs.union(byOrg.keys).sorted().flatMap { org in
            Gantt.gaps(samples: (byOrg[org] ?? []).map { Date(timeIntervalSince1970: $0.at) }, from: from, to: to).map {
                ["org": org, "from": Int($0.start.timeIntervalSince1970), "to": Int($0.end.timeIntervalSince1970)] as [String: Any]
            }
        }
    }

    // MARK: report

    /// One trip of `trains`. Filled key by key: older compilers give up on a dictionary literal of this size.
    private static func tripRow(_ t: Trip) -> [String: Any] {
        func orNull(_ value: Any?) -> Any { value ?? NSNull() }
        var row: [String: Any] = ["repo": t.repo, "number": t.number, "outcome": t.outcome, "members": t.members, "title": t.title, "url": t.url]
        row["failed"] = t.outcome == TrainOutcome.failed.rawValue
        row["started_at"] = Int(t.startedAt)
        row["ended_at"] = orNull(t.endedAt.map { Int($0) })
        row["seconds"] = orNull(t.endedAt.map { Int(max(0, $0 - t.startedAt)) })
        row["driver"] = orNull(t.driver)
        row["reason"] = orNull(t.reason)
        row["member_prs"] = t.riders.map { m -> [String: Any] in
            var pr: [String: Any] = ["number": m.number, "title": m.title, "url": m.url, "merged": m.merged]
            pr["author"] = orNull(m.author)
            return pr
        }
        row["removed_prs"] = t.removed.map { n -> [String: Any] in
            let rider = t.riders.first { $0.number == n }
            var pr: [String: Any] = ["number": n, "url": rider?.url ?? "https://github.com/\(t.repo)/pull/\(n)"]
            pr["title"] = orNull(rider?.title)
            pr["reason"] = orNull(t.reason)
            return pr
        }
        return row
    }

    /// `calendar` cuts `days`, which the reports of a week and longer carry.
    public static func report(path: String, range: Range, state: WaitState?, summary: BoardSummary?, now: Date = Date(),
                              calendar: Calendar = Calendar(identifier: .gregorian)) throws -> [String: Any] {
        let window = Window(range: range, now: now)
        let rows = try read(path: path, from: window.from)
        let present = current(state, summary: summary, now: now)
        let live = present == nil ? [] : summary?.liveJobs ?? []
        let orgs = Set((summary?.runners ?? []).filter { $0.total > 0 }.map { $0.org.lowercased() })
        var out = build(rows, range: range, window: window, current: present, updatedAt: state?.updatedAt, live: live, orgs: orgs)
        guard range == .week || range == .month, let first = HistoryDays.bounds(now: now, calendar: calendar).first else { return out }
        let days = HistoryDays.build(try readDays(path: path, from: first.timeIntervalSince1970), live: Set(live.map(\.runID)),
                                     orgs: orgs, now: now, calendar: calendar)
        out["days"] = days.days
        out["days_repos"] = days.repos
        return out
    }

    static func build(_ rows: Rows, range: Range, window w: Window, current: Current?, updatedAt: Date?,
                      live: [BoardSummary.LiveJob] = [], orgs: Set<String> = []) -> [String: Any] {
        let runners = runnerSeries(rows.samples, w)
        var success = [Int](repeating: 0, count: w.count), failure = success
        var durations = [[Double]](repeating: [], count: w.count)
        // sampled: the app was looking (a runner count holds) or the history has a job or a run there
        var covered = (0..<w.count).map { i in runners.values.contains { $0.online[i] != nil } }
        for t in rows.runSeen { if let i = w.index(t) { covered[i] = true } }
        var waits = [Double](repeating: 0, count: w.count)
        var running: [(Double, Double)] = [], queued: [(Double, Double)] = []
        for j in rows.jobs {
            if let i = w.index(j.completed) {
                covered[i] = true
                if j.conclusion == "success" { success[i] += 1 } else if RunTracker.isFailure(j.conclusion) { failure[i] += 1 }
                if j.conclusion == "success" || RunTracker.isFailure(j.conclusion) { durations[i].append(max(0, j.completed - j.started)) }
            }
            running.append((j.started, j.completed))
            for i in w.indices(j.started, j.completed) { covered[i] = true }
            // shorter waits are only the time GitHub takes to assign a runner
            if j.started - j.queued >= Gantt.queueNoise {
                queued.append((j.queued, j.started))
                for i in w.indices(j.queued, j.started) { covered[i] = true }
                for i in w.indices(j.queued, j.started) { waits[i] = max(waits[i], min(j.started, w.from + Double(i + 1) * w.bucket) - j.queued) }
            }
        }
        let jobPeaks = peaks(running, w)
        var queuedPeaks = peaks(queued, w)
        // a job that is still running is not in job_samples yet: busy runners cover it
        var runningPeaks = (0..<w.count).map { i in max(jobPeaks[i], runners.values.reduce(0) { $0 + ($1.busy[i] ?? 0) }) }
        // jobs still waiting are not recorded either: the last bucket takes them from the current values
        if let current, let last = w.index(w.now) {
            covered[last] = true
            runningPeaks[last] = max(runningPeaks[last], current.groups.reduce(0) { $0 + $1.busy })
            queuedPeaks[last] = max(queuedPeaks[last], current.groups.reduce(0) { $0 + $1.queued })
            waits[last] = max(waits[last], current.groups.map(\.oldestWait).max() ?? 0)
        }
        func sampled<T>(_ values: [T]) -> [Any] { zip(values, covered).map { value, seen in seen ? value as Any : NSNull() } }
        func optional<T>(_ values: [T?]) -> [Any] { values.map { $0.map { $0 as Any } ?? NSNull() } }
        var series: [String: Any] = [
            "success": sampled(success), "failed": sampled(failure), "running_max": sampled(runningPeaks), "queued_max": sampled(queuedPeaks),
            "oldest_wait_seconds": sampled(waits.map { Int($0.rounded()) }), "duration_median_seconds": optional(durations.map { median($0).map { Int($0.rounded()) } }),
        ]
        let empty = [Int?](repeating: nil, count: w.count)
        series["online"] = optional(runners.values.reduce(empty) { zip($0, $1.online).map(add) })
        series["busy"] = optional(runners.values.reduce(empty) { zip($0, $1.busy).map(add) })
        for (arch, values) in runners {
            series["online_\(arch.lowercased())"] = optional(values.online)
            series["busy_\(arch.lowercased())"] = optional(values.busy)
        }
        // `now` holds only numbers, and is empty when there is nothing current; the per architecture rows sit beside it
        var present: [String: Any] = [:]
        if let c = current {
            present["runs_running"] = c.runsRunning
            present["runs_queued"] = c.runsQueued
            present["train_waiting"] = c.trainWaiting
            present["online"] = c.groups.reduce(0) { $0 + $1.online }
            present["busy"] = c.groups.reduce(0) { $0 + $1.busy }
            present["queued"] = c.groups.reduce(0) { $0 + $1.queued }
            present["oldest_wait_seconds"] = Int((c.groups.map(\.oldestWait).max() ?? 0).rounded())
        }
        let groups: [[String: Any]] = (current?.groups ?? []).map {
            ["class": $0.arch.lowercased(), "online": $0.online, "busy": $0.busy, "queued": $0.queued, "oldest_wait_seconds": Int($0.oldestWait.rounded())]
        }
        // oldest first, as `train --json` lists trips
        let trains: [[String: Any]] = rows.trips.reversed().map { tripRow($0) }
        let listed = timeline(rows.timeline, live: live)
        return [
            "schema": 1, "range": range.rawValue, "from": Int(w.from), "to": Int(w.to), "bucket_seconds": Int(w.bucket),
            "updated_at": updatedAt.map { Int($0.timeIntervalSince1970) as Any } ?? NSNull(),
            "series": series, "now": present, "runners": groups, "trains": trains,
            "jobs": listed.jobs, "jobs_truncated": listed.truncated, "capacity": capacityChanges(rows.samples, w), "gaps": gapSpans(rows.samples, orgs: orgs, w),
        ]
    }
}
