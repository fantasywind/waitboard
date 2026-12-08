// The runner Gantt chart: which job ran on which lane of which architecture, against the runner count at the time.
// Pure functions over `RunnerHistory`; the views only draw what `Gantt.build` returns.
import Foundation

/// A self-hosted job as the chart sees it: waiting (no `startedAt`), running (no `completedAt`) or finished.
public struct GanttJob: Equatable, Identifiable, Codable {
    public let id: Int
    public let repo: String          // "owner/name"
    public let labels: [String]
    public let workflow: String
    public let jobName: String
    public let branch: String
    public let runner: String
    public let conclusion: String?
    public let queuedAt: Date
    public let startedAt: Date?
    public let completedAt: Date?

    public init(id: Int, repo: String, labels: [String], workflow: String, jobName: String, branch: String, runner: String,
                conclusion: String?, queuedAt: Date, startedAt: Date?, completedAt: Date?) {
        self.id = id; self.repo = repo; self.labels = labels; self.workflow = workflow; self.jobName = jobName; self.branch = branch
        self.runner = runner; self.conclusion = conclusion; self.queuedAt = queuedAt; self.startedAt = startedAt; self.completedAt = completedAt
    }

    public var arch: String { RunnerArch.of(labels: labels) }
    public var repoName: String { repo.split(separator: "/").last.map(String.init) ?? repo }
    public var isWaiting: Bool { startedAt == nil }
    public var isRunning: Bool { startedAt != nil && completedAt == nil }
    public var isFailure: Bool { ["failure", "timed_out", "startup_failure"].contains(conclusion ?? "") }
    /// Waiting time before the job got a runner (still counting for a waiting job).
    public func wait(now: Date) -> TimeInterval { max(0, (startedAt ?? now).timeIntervalSince(queuedAt)) }
}

/// One reading of how many runners of an architecture were online, and how many of those were busy.
public struct RunnerCountSample: Equatable, Codable {
    public let ts: Date
    public let arch: String
    public let online: Int
    public let busy: Int
    public init(ts: Date, arch: String, online: Int, busy: Int) { self.ts = ts; self.arch = arch; self.online = online; self.busy = busy }
}

/// Everything the chart and the panel's usage line need for one organization. Built by the engine after each poll.
public struct RunnerHistory: Equatable, Codable {
    public var org: String
    public var jobs: [GanttJob]
    public var counts: [RunnerCountSample]
    public var hiddenArchs: Set<String>
    public var now: Date
    /// Busy share of available capacity for each of the last 24 hours in 15 minute steps, oldest first; nil where nothing was recorded.
    public var util: [Double?]
    /// The runner list is not readable (no organization admin access): capacity comes from the jobs seen, not from runner counts.
    public var capacityEstimated: Bool
    /// What the panel row shows in place of the capacity bars when `capacityEstimated`: one entry per architecture, empty without jobs.
    public var estimatedNow: [EstimatedCapacity]

    public init(org: String, jobs: [GanttJob], counts: [RunnerCountSample], hiddenArchs: Set<String> = [], now: Date, util: [Double?]? = nil,
                capacityEstimated: Bool = false) {
        self.org = org; self.jobs = jobs; self.counts = counts; self.hiddenArchs = hiddenArchs; self.now = now
        self.capacityEstimated = capacityEstimated
        self.util = util ?? Gantt.utilization(jobs: jobs, counts: counts, hiddenArchs: hiddenArchs, now: now, estimated: capacityEstimated)
        self.estimatedNow = capacityEstimated ? Gantt.estimatedNow(jobs: jobs, hiddenArchs: hiddenArchs, now: now) : []
    }
}

/// Runners guessed for one architecture from the jobs seen: how many seem to exist and how many are running a job right now.
public struct EstimatedCapacity: Equatable, Codable {
    public let arch: String
    public let total: Int
    public let busy: Int
}

/// Runner count over time for one architecture: the latest reading wins until the next one, unless readings stopped coming.
public struct CapacitySeries: Equatable {
    public let arch: String
    public let points: [(ts: Date, online: Int)]

    public init(arch: String, samples: [RunnerCountSample]) {
        self.arch = arch
        self.points = samples.filter { $0.arch == arch }.sorted { $0.ts < $1.ts }.map { ($0.ts, $0.online) }
    }

    public static func == (a: CapacitySeries, b: CapacitySeries) -> Bool {
        a.arch == b.arch && a.points.count == b.points.count && zip(a.points, b.points).allSatisfy { $0.ts == $1.ts && $0.online == $1.online }
    }

    /// Runners online at `t`; nil when the last reading is older than `threshold` (the app was not looking) or none exists yet.
    public func value(at t: Date, threshold: TimeInterval = Gantt.gapThreshold) -> Int? {
        var lo = 0, hi = points.count
        while lo < hi { let mid = (lo + hi) / 2; if points[mid].ts <= t { lo = mid + 1 } else { hi = mid } }
        guard lo > 0, t.timeIntervalSince(points[lo - 1].ts) <= threshold else { return nil }
        return points[lo - 1].online
    }
}

public struct GanttSeg: Equatable {
    public let job: GanttJob
    public let lane: Int
    public let start: Date   // clipped to the window
    public let end: Date     // a running job ends at "now"
    public let slot: Int     // 0..<Gantt.paletteSize for a coloured repo, Gantt.paletteSize for the grey "other"
}

public struct GanttGroup: Equatable {
    public let arch: String
    public let lanes: Int
    public let segs: [GanttSeg]
    /// Runners available per 15 minute step, oldest first; nil where nothing was recorded.
    public let capacity: [Int?]
    /// Jobs waiting for a runner per step.
    public let queue: [Int]
    public let series: CapacitySeries
    /// `capacity` is a guess from the jobs seen (the runner list is not readable), not a count of runners.
    public var estimated = false
    public var minCapacity: Int? { capacity.compactMap { $0 }.min() }
    public var maxCapacity: Int? { capacity.compactMap { $0 }.max() }
}

public struct GanttLegendItem: Equatable {
    public let name: String
    public let slot: Int
    public let seconds: TimeInterval
}

public struct GanttChart: Equatable {
    public let hours: Int
    public let from: Date
    public let to: Date
    public let groups: [GanttGroup]
    /// Spans with no runner reading (the app was closed): drawn hatched.
    public let gaps: [DateInterval]
    public let legend: [GanttLegendItem]

    public var steps: Int { hours * 4 }

    public var estimated: Bool { groups.contains(where: \.estimated) }

    /// "Runner count: x64 2–6 · ARM64 1–2"; "Runner count (estimated): …" when the numbers are guessed from jobs.
    public var rangeLine: String {
        let items = groups.compactMap { g -> String? in
            guard let lo = g.minCapacity, let hi = g.maxCapacity else { return nil }
            return LF("runner.count", L(g.arch), lo == hi ? "\(lo)" : "\(lo)–\(hi)")
        }
        return items.isEmpty ? "" : LF(estimated ? "Runner count (estimated): %@" : "Runner count: %@", items.joined(separator: " · "))
    }
}

/// The words of a hovered job.
public struct GanttTip: Equatable {
    public let repo: String
    public let conclusion: String
    public let workflow: String
    public let branch: String
    public let times: String
    public let runner: String
}

public enum Gantt {
    /// Readings further apart than this mean the app was not running in between.
    public static let gapThreshold: TimeInterval = 600
    public static let paletteSize = 6
    public static let step: TimeInterval = 900
    /// Jobs that waited less than this are not queue pressure, only the time GitHub needs to assign a runner.
    public static let queueNoise: TimeInterval = 20

    // MARK: lanes

    /// Lane of each span (input order): a job takes the lowest lane that is free at its start, so lanes equal concurrent jobs.
    public static func assignLanes(_ spans: [(start: Date, end: Date)]) -> [Int] {
        var laneEnds: [Date] = []
        var out = Array(repeating: 0, count: spans.count)
        for i in spans.indices.sorted(by: { (spans[$0].start, spans[$0].end, $0) < (spans[$1].start, spans[$1].end, $1) }) {
            if let free = laneEnds.firstIndex(where: { $0 <= spans[i].start }) {
                laneEnds[free] = spans[i].end; out[i] = free
            } else {
                laneEnds.append(spans[i].end); out[i] = laneEnds.count - 1
            }
        }
        return out
    }

    // MARK: gaps

    /// Spans inside [from, to] where no reading arrived for longer than `threshold`; a gap starts at the last reading before it.
    public static func gaps(samples: [Date], from: Date, to: Date, threshold: TimeInterval = gapThreshold) -> [DateInterval] {
        let sorted = samples.sorted()
        var out: [DateInterval] = []
        var last = sorted.last { $0 <= from }
        for t in sorted where t > from && t <= to {
            if t.timeIntervalSince(last ?? from) > threshold { out.append(DateInterval(start: max(last ?? from, from), end: t)) }
            last = t
        }
        if to.timeIntervalSince(last ?? from) > threshold { out.append(DateInterval(start: max(last ?? from, from), end: to)) }
        return mergeAdjacent(out)
    }

    private static func mergeAdjacent(_ spans: [DateInterval]) -> [DateInterval] {
        spans.reduce(into: [DateInterval]()) { acc, s in
            if let last = acc.last, last.end >= s.start { acc[acc.count - 1] = DateInterval(start: last.start, end: max(last.end, s.end)) } else { acc.append(s) }
        }
    }

    // MARK: recording

    /// Write a reading when the numbers changed or the last one is getting old; a steady count needs no row every poll.
    public static func shouldRecord(previous: (at: Date, online: Int, busy: Int)?, online: Int, busy: Int, now: Date, heartbeat: TimeInterval = 120) -> Bool {
        guard let p = previous else { return true }
        return p.online != online || p.busy != busy || now.timeIntervalSince(p.at) >= heartbeat
    }

    // MARK: building

    public static func visibleArchs(_ h: RunnerHistory) -> [String] {
        let hidden = Set(h.hiddenArchs.map(RunnerArch.normalize))
        let all = Set(h.counts.map(\.arch)).union(h.jobs.map(\.arch))
        return all.filter { !hidden.contains(RunnerArch.normalize($0)) }.sorted { (RunnerSummary.archOrder($0), $0) < (RunnerSummary.archOrder($1), $1) }
    }

    private static func span(_ j: GanttJob, from: Date, now: Date) -> (start: Date, end: Date)? {
        guard let s = j.startedAt else { return nil }
        let start = max(s, from), end = min(j.completedAt ?? now, now)
        return end > start ? (start, end) : nil
    }

    public static func build(_ h: RunnerHistory, hours: Int) -> GanttChart {
        let now = h.now
        let from = now.addingTimeInterval(-Double(hours) * 3600)
        let steps = hours * 4
        let archs = visibleArchs(h)
        let spans = h.jobs.filter { archs.contains($0.arch) }.compactMap { j in span(j, from: from, now: now).map { (j, $0) } }

        // repo colours by time occupied in this window, busiest first; past the palette everything is "other"
        let occupied = spans.reduce(into: [String: TimeInterval]()) { $0[$1.0.repoName, default: 0] += $1.1.end.timeIntervalSince($1.1.start) }
        let ranked = occupied.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)
        let slotOf = Dictionary(uniqueKeysWithValues: ranked.enumerated().map { ($1, min($0, paletteSize)) })

        let groups: [GanttGroup] = archs.compactMap { arch in
            let series = CapacitySeries(arch: arch, samples: h.counts)
            let mine = spans.filter { $0.0.arch == arch }
            let lanes = assignLanes(mine.map { $0.1 })
            let segs = zip(mine, lanes).map { GanttSeg(job: $0.0.0, lane: $0.1, start: $0.0.1.start, end: $0.0.1.end, slot: slotOf[$0.0.0.repoName] ?? paletteSize) }
            let capacity: [Int?] = h.capacityEstimated
                ? estimateCapacity(jobs: h.jobs.filter { $0.arch == arch }, from: from, steps: steps, now: now)
                : (0..<steps).map { series.value(at: from.addingTimeInterval((Double($0) + 0.5) * step)) }
            let waiting = h.jobs.filter { $0.arch == arch }
            let queue: [Int] = (0..<steps).map { k in
                let t = from.addingTimeInterval((Double(k) + 0.5) * step)
                return waiting.filter { j in t >= j.queuedAt.addingTimeInterval(queueNoise) && t < (j.startedAt ?? now) }.count
            }
            let group = GanttGroup(arch: arch, lanes: max(1, segs.map { $0.lane + 1 }.max() ?? 0, capacity.compactMap { $0 }.max() ?? 0),
                                   segs: segs, capacity: capacity, queue: queue, series: series, estimated: h.capacityEstimated)
            return segs.isEmpty && (group.maxCapacity ?? 0) == 0 ? nil : group
        }

        var legend = occupied.filter { (slotOf[$0.key] ?? paletteSize) < paletteSize }.map { GanttLegendItem(name: $0.key, slot: slotOf[$0.key] ?? 0, seconds: $0.value) }
            .sorted { ($1.seconds, $0.name) < ($0.seconds, $1.name) }
        let other = occupied.filter { (slotOf[$0.key] ?? paletteSize) >= paletteSize }.reduce(0) { $0 + $1.value }
        if other > 0 { legend.append(GanttLegendItem(name: L("Other"), slot: paletteSize, seconds: other)) }

        // gaps are spans without a runner reading; an organization with no readable runner list has none to miss
        let gaps = h.capacityEstimated ? [] : gaps(samples: h.counts.map(\.ts), from: from, to: now)
        return GanttChart(hours: hours, from: from, to: now, groups: groups, gaps: gaps, legend: legend)
    }

    /// Busy share of the available runners per 15 minute step over `hours`; nil where no runner reading covers the step.
    /// With `estimated` the capacity of each step is the guess from the jobs seen (`estimateCapacity`) instead of the recorded runner counts.
    public static func utilization(jobs: [GanttJob], counts: [RunnerCountSample], hiddenArchs: Set<String> = [], now: Date, hours: Int = 24,
                                   estimated: Bool = false) -> [Double?] {
        let hidden = Set(hiddenArchs.map(RunnerArch.normalize))
        let from = now.addingTimeInterval(-Double(hours) * 3600)
        let minutes = hours * 60
        let series = estimated ? [] : Set(counts.map(\.arch)).filter { !hidden.contains(RunnerArch.normalize($0)) }.map { a in CapacitySeries(arch: a, samples: counts) }
        let guess: [Int?] = estimated
            ? estimateCapacity(jobs: jobs.filter { !hidden.contains(RunnerArch.normalize($0.arch)) }, from: from, steps: hours * 4, now: now)
            : []
        var busy = Array(repeating: 0, count: minutes)
        for j in jobs where !hidden.contains(RunnerArch.normalize(j.arch)) {
            guard let s = span(j, from: from, now: now) else { continue }
            let a = max(0, Int((s.start.timeIntervalSince(from) / 60).rounded(.down))), b = min(minutes - 1, Int((s.end.timeIntervalSince(from) / 60).rounded(.up)) - 1)
            if a <= b { for m in a...b { busy[m] += 1 } }
        }
        let perStep = Int(step / 60)
        return (0..<(minutes / perStep)).map { k in
            var cap = 0.0, used = 0.0, seen = false
            for m in (k * perStep)..<((k + 1) * perStep) {
                let t = from.addingTimeInterval((Double(m) + 0.5) * 60)
                let values = estimated ? (guess[k].map { [$0] } ?? []) : series.compactMap { $0.value(at: t) }
                guard !values.isEmpty else { continue }
                seen = true
                let c = Double(values.reduce(0, +))
                cap += c; used += min(Double(busy[m]), c)
            }
            guard seen else { return nil }
            return cap > 0 ? used / cap : 0
        }
    }

    // MARK: estimated capacity

    /// How far back each step of an estimate looks: a step's capacity is what the hour before its end shows.
    public static let estimateWindow: TimeInterval = 3600

    /// A job that ran on one of the organization's own runners: GitHub-hosted runners ("GitHub Actions 12") are not capacity.
    static func countsAsCapacity(_ j: GanttJob) -> Bool {
        j.startedAt != nil && j.labels.contains { $0.lowercased() == "self-hosted" } && !j.runner.hasPrefix("GitHub Actions")
    }

    /// Runners guessed for one window: the larger of the distinct runner names that held a job in it and the most jobs running at once.
    /// nil when no job ran in the window.
    public static func estimateWindowCapacity(jobs: [GanttJob], from: Date, to: Date, now: Date) -> Int? {
        let spans: [(job: GanttJob, start: Date, end: Date)] = jobs.compactMap { j in
            guard countsAsCapacity(j), let s = j.startedAt else { return nil }
            let start = max(s, from), end = min(j.completedAt ?? now, to)
            return end > start ? (j, start, end) : nil
        }
        guard !spans.isEmpty else { return nil }
        let names = Set(spans.map(\.job.runner).filter { !$0.isEmpty }).count
        // peak overlap: sweep the span edges, ends before starts at the same instant
        let edges = spans.flatMap { [($0.start, 1), ($0.end, -1)] }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        let peak = edges.reduce((now: 0, max: 0)) { acc, e in (acc.now + e.1, max(acc.max, acc.now + e.1)) }.max
        return max(names, peak)
    }

    /// Estimated runner count per 15 minute step, oldest first, for a runner list that cannot be read; nil where no job ran in the hour before the step.
    public static func estimateCapacity(jobs: [GanttJob], from: Date, steps: Int, now: Date) -> [Int?] {
        (0..<steps).map { k in
            let end = from.addingTimeInterval(Double(k + 1) * step)
            return estimateWindowCapacity(jobs: jobs, from: end.addingTimeInterval(-estimateWindow), to: min(end, now), now: now)
        }
    }

    /// The panel row's stand-in for capacity bars: per visible architecture the estimate over the last hour and the jobs running now.
    public static func estimatedNow(jobs: [GanttJob], hiddenArchs: Set<String> = [], now: Date) -> [EstimatedCapacity] {
        let hidden = Set(hiddenArchs.map(RunnerArch.normalize))
        let archs = Set(jobs.filter(countsAsCapacity).map(\.arch)).filter { !hidden.contains(RunnerArch.normalize($0)) }
        return archs.sorted { (RunnerSummary.archOrder($0), $0) < (RunnerSummary.archOrder($1), $1) }.compactMap { arch in
            let mine = jobs.filter { $0.arch == arch }
            guard let total = estimateWindowCapacity(jobs: mine, from: now.addingTimeInterval(-estimateWindow), to: now, now: now) else { return nil }
            let busy = mine.filter { countsAsCapacity($0) && $0.isRunning }.count
            return EstimatedCapacity(arch: arch, total: max(total, busy), busy: busy)
        }
    }

    // MARK: words

    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()

    public static func clockText(_ d: Date) -> String { clock.string(from: d) }

    public static func conclusionText(_ j: GanttJob) -> String {
        if j.isWaiting { return Copy.queued }
        if j.isRunning { return Copy.running }
        switch j.conclusion ?? "" {
        case "success": return Copy.passed
        case "cancelled": return Copy.cancelled
        case "failure", "timed_out", "startup_failure": return Copy.failed
        case let other: return other.isEmpty ? "—" : other
        }
    }

    public static func tip(_ seg: GanttSeg, in group: GanttGroup, now: Date) -> GanttTip {
        let j = seg.job
        let took = Fmt.duration((j.completedAt ?? now).timeIntervalSince(j.startedAt ?? j.queuedAt))
        let count = group.series.value(at: j.startedAt ?? now)
        let runner = j.runner.isEmpty ? "" : (count.map { LF("tip.runner", j.runner, $0) } ?? j.runner)
        return GanttTip(repo: j.repoName, conclusion: conclusionText(j), workflow: j.jobName.isEmpty || j.jobName == j.workflow ? j.workflow : "\(j.workflow) / \(j.jobName)",
                        branch: j.branch,
                        times: LF("tip.times", clockText(j.startedAt ?? j.queuedAt), j.isRunning ? LF("%@ so far", took) : took, Fmt.duration(j.wait(now: now))),
                        runner: runner)
    }
}

/// Which finished runs still need their jobs fetched, and how many requests one poll may spend on that.
public enum Backfill {
    public static let roundCap = 20
    public static let hourlyCeiling = 400
    /// Backfill runs at most this often, however fast the app is polling.
    public static let pace: TimeInterval = 60
    public static let listAgain: TimeInterval = 1800

    /// Requests this poll may spend: at most `roundCap`, a quarter of what is left under the hourly ceiling, nothing at or past it.
    public static func budget(usedThisHour: Int, roundCap: Int = Backfill.roundCap, ceiling: Int = Backfill.hourlyCeiling) -> Int {
        guard usedThisHour < ceiling else { return 0 }
        return min(roundCap, (ceiling - usedThisHour) / 4)
    }

    /// Whether a run that lasted from `start` to `end` overlaps a span nobody was watching.
    public static func overlaps(start: Date, end: Date, windows: [DateInterval]) -> Bool {
        windows.contains { start <= $0.end && end >= $0.start }
    }

    /// Runs finished since the first unwatched span began (a run created a little earlier may still have jobs in it).
    public static func listPath(repo: String, since: Date) -> String {
        let f = ISO8601DateFormatter()
        return "repos/\(repo)/actions/runs?status=completed&per_page=100&created=%3E%3D\(f.string(from: since))"
    }

    /// The first `budget` items to work on now and the rest for later.
    public static func take<T>(_ pending: [T], budget: Int) -> (now: [T], later: [T]) {
        let n = max(0, min(budget, pending.count))
        return (Array(pending.prefix(n)), Array(pending.dropFirst(n)))
    }
}
