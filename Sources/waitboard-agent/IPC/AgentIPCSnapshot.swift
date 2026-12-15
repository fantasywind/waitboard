// What the agent says over local IPC (protocol 1.0): counts and states only.
// Nothing here carries a repo name, branch, PR or workflow title, failed job name, URL or message text: those can belong to a private repo.
// Fields that were left out on purpose: WaitState.Run.{repo,workflow,branch,failedJobs,url}, PR.{repo,failedChecks,url}, Failure.{key,title,detail,url},
// Runner.org, Train.{repo,driver,trainURL}. Every id below is a fixed word or a numeric GitHub run id.
#if os(macOS)
import Foundation
import LilasIPC
import WaitBoardCore
import WaitBoardHost

public struct AgentFacts: Equatable {
    public var pollCount: Int?
    public var githubRequestsThisHour: Int?
    public var relayPaired: Bool
    public init(pollCount: Int? = nil, githubRequestsThisHour: Int? = nil, relayPaired: Bool = false) {
        self.pollCount = pollCount; self.githubRequestsThisHour = githubRequestsThisHour; self.relayPaired = relayPaired
    }
}

public enum AgentIPCSnapshot {
    public static let metricNames = [
        "github.rest.remaining", "github.rest.limit", "github.graphql.remaining", "github.requests.hour", "poll.interval.seconds",
        "ci.runs.running", "ci.runs.failed", "prs.open", "failures.unseen", "runners.busy", "runners.total", "runners.queued",
    ]
    public static let itemKinds = ["ci-runs", "pull-requests", "runners", "failures", "trains"]
    public static let eventTypes = ["build-failed", "build-passed", "train-removed"]

    /// A state older than a few poll intervals means the poller is stuck or stopped.
    static func isFresh(_ s: WaitState, now: Date) -> Bool { s.isFresh(now: now) }

    public static func status(state: WaitState?, summary: BoardSummary?, facts: AgentFacts, now: Date = Date()) -> StatusResult {
        guard let s = state else {
            return StatusResult(health: .degraded, summary: "No board state yet", metrics: [], items: [])
        }
        let runners = summary?.runners ?? [], failures = summary?.failures ?? []
        let running = s.runs.filter { !$0.isComplete }.count
        let failed = s.runs.filter { $0.isComplete && RunTracker.isFailure($0.conclusion) }.count
        let prsOpen = s.prs.filter(\.open).count
        let unseen = failures.filter { !$0.seen }.count
        let busy = runners.reduce(0) { $0 + $1.busy }, total = runners.reduce(0) { $0 + $1.total }, queued = runners.reduce(0) { $0 + $1.queued }

        var metrics: [Metric] = []
        func add(_ name: String, _ value: Double?, _ unit: String? = nil) { if let value { metrics.append(Metric(name: name, value: value, unit: unit)) } }
        add("github.rest.remaining", s.rate.rest.map { Double($0.remaining) }, "requests")
        add("github.rest.limit", s.rate.rest.map { Double($0.limit) }, "requests")
        add("github.graphql.remaining", s.rate.graphql.map { Double($0.remaining) }, "points")
        add("github.requests.hour", facts.githubRequestsThisHour.map(Double.init), "requests")
        add("poll.interval.seconds", s.pollInterval, "s")
        add("ci.runs.running", Double(running)); add("ci.runs.failed", Double(failed)); add("prs.open", Double(prsOpen)); add("failures.unseen", Double(unseen))
        add("runners.busy", Double(busy)); add("runners.total", Double(total)); add("runners.queued", Double(queued))

        let trainPhases = Dictionary(grouping: s.trains, by: \.phase).mapValues(\.count)
        let trainState = trainPhases["failed", default: 0] > 0 ? "failed"
            : s.trains.contains { !["idle", "released"].contains($0.phase) } ? "active" : "idle"
        let items = [
            Item(id: "ci-runs", title: "CI runs", state: failed > 0 ? "failed" : running > 0 ? "running" : "idle", badges: ["running:\(running)", "failed:\(failed)"]),
            Item(id: "pull-requests", title: "Pull requests", state: prsOpen > 0 ? "open" : "idle", badges: ["open:\(prsOpen)"]),
            Item(id: "runners", title: "Runners", state: queued > 0 ? "queued" : busy > 0 ? "busy" : "idle", badges: ["busy:\(busy)/\(total)", "queued:\(queued)"]),
            Item(id: "failures", title: "Unseen failures", state: unseen > 0 ? "attention" : "clear", badges: ["unseen:\(unseen)"], actions: unseen > 0 ? ["ack"] : []),
            Item(id: "trains", title: "Merge trains", state: trainState, badges: trainPhases.keys.sorted().map { "\($0):\(trainPhases[$0] ?? 0)" }),
        ]
        let fresh = isFresh(s, now: now)
        let degraded = !fresh || (s.source?.degraded ?? false)
        return StatusResult(
            health: degraded ? .degraded : .ok,
            summary: "\(running) running, \(failed) failed, \(unseen) unseen" + (fresh ? "" : " (stale)"),
            metrics: metrics, items: items)
    }

    /// Run ids that finished since `previous`, and the trains that are gone. The first look (nil previous) only learns, so a restart does not replay history.
    public static func events(previous: WaitState?, current: WaitState, now: Date = Date()) -> [Event] {
        guard let previous else { return [] }
        let ms = now.timeIntervalSince1970 * 1000
        let before = Dictionary(previous.runs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Event] = []
        for run in current.runs where run.isComplete && before[run.id]?.isComplete == false {
            if RunTracker.isFailure(run.conclusion) {
                out.append(Event(id: "build-failed-\(run.id)", source: "waitboard", type: "build-failed", severity: .warning, title: "Build failed", body: "A CI run failed", actions: ["ack"], ts: ms))
            } else if run.conclusion == "success" {
                out.append(Event(id: "build-passed-\(run.id)", source: "waitboard", type: "build-passed", severity: .info, title: "Build passed", body: "A CI run passed", ts: ms))
            }
        }
        let kept = Set(current.trains.map(\.repo))
        for (index, train) in previous.trains.enumerated() where !kept.contains(train.repo) {
            out.append(Event(id: "train-removed-\(Int(ms))-\(index)", source: "waitboard", type: "train-removed", severity: .notice, title: "Train removed", body: "A merge train is no longer watched", ts: ms))
        }
        return out
    }
}
#endif
