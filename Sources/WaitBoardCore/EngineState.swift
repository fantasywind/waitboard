// What moves between devices: the view a holder publishes (relay DESIGN 6.1, type 1) and the full state a new holder warms up from (type 2).
import Foundation

public struct EngineView: Codable, Equatable {
    public static let schema = 1
    public var snapshots: [CheckSnapshot]
    public var closedPRs: [CheckTarget]
    public var trainSnapshots: [CheckSnapshot]
    public var trainData: [TrainData]
    public var discoveredTrains: [TrainConfig]
    public var queue: QueueSnapshot
    public var knownArchs: [String: [String]]
    public var runnerHistories: [RunnerHistory]
    public var failure: GitHubFailure?
    public var lastOK: Date?
    public var polledAt: Date?
    public var nextInterval: TimeInterval
    public var waitState: WaitState
    public var restRate: RateInfo?
    public var graphqlRate: RateInfo?
    public var quotaLow: Bool
    /// Absent until GitHub has answered once; an older holder never sends it.
    public var quota: QuotaInfo?
}

public struct EngineState: Codable, Equatable {
    public static let schema = 1
    public var view: EngineView
    public var trainAskedAt: [String: Date]
    public var queueAskedAt: [String: Date]
    public var runnersAskedAt: [String: Date]
    public var listedAt: [String: Date]
    public var waiterPolledAt: Date?
    public var backfilledAt: Date?
    public var knownJobs: [ActionJob]
    public var deadRepos: [RepoRef]
    public var runnerOrgsGone: [String]
    public var waiters: [WaitRequest]
    public var tracker: RunTrackerState
    /// The summary card planner's memory (the holder runtime fills it in; the engine itself knows nothing about activities). Absent: the previous holder did not say.
    /// Not `live`: the single-CI planner of an older build kept its memory there in another shape, which that build would fail to read in a handoff of this one; it
    /// reads no `liveSummary` and sees "not known", and a build of this version ignores the old key.
    public var liveSummary: LiveHandoff?
    /// The departure log of the last 30 days (at most 64 KiB), so the next holder continues with an increment instead of a backfill. Absent from an older holder.
    public var trainLog: TrainLogSnapshot?
}

public struct RunTrackerState: Codable, Equatable {
    public var runs: [WaitState.Run]
    public var failedJobs: [Int: [String]]
    public var prSnapshots: [CheckSnapshot]
    public var acks: [String: String]
    public var listedAt: [String: Date]
    public var firstSeen: [Int: Date]
}

extension RunTracker {
    func export() -> RunTrackerState {
        RunTrackerState(runs: Array(runs.values), failedJobs: failedJobs, prSnapshots: Array(prSnapshots.values), acks: acks, listedAt: listedAt, firstSeen: firstSeen)
    }
    func `import`(_ s: RunTrackerState) {
        runs = Dictionary(s.runs.map { ($0.id, $0) }) { a, _ in a }; failedJobs = s.failedJobs
        prSnapshots = Dictionary(s.prSnapshots.map { ($0.target.key, $0) }) { a, _ in a }
        acks = s.acks; listedAt = s.listedAt; firstSeen = s.firstSeen
    }
}

extension Engine {
    /// Takes a departure log from another device in, checked against the trains this device knows of.
    @discardableResult
    public func mergeTrainLog(_ s: TrainLogSnapshot, now: Date = Date()) -> Int {
        history.mergeTrainLog(s, knownRepos: Set(trainConfigs.keys), now: now)
    }

    /// False on a follower, while degraded and when the lease fence says it was lost: no request for the departure log may leave.
    public var canRequestGitHub: Bool { mayPoll && mode != .degraded }

    /// Everything a follower needs to draw the board. `now` stamps the wait state.
    public func exportView(now: Date = Date()) -> EngineView {
        EngineView(snapshots: Array(snapshots.values), closedPRs: Array(closedPRs), trainSnapshots: trainSnapshots, trainData: Array(trainData.values),
                   discoveredTrains: discoveredTrains.values.compactMap(\.config), queue: queue, knownArchs: knownArchs.mapValues { $0.sorted() },
                   runnerHistories: Array(runnerHistories.values), failure: failure, lastOK: lastOK, polledAt: polledAt, nextInterval: nextInterval(),
                   waitState: waitState(now: now), restRate: client.restRate, graphqlRate: client.graphqlRate, quotaLow: (client.rateFraction ?? 1) <= 0.10,
                   quota: quota)
    }

    /// Follower: replace the observable state with the holder's.
    public func applyView(_ v: EngineView, now: Date = Date()) {
        let before = queue.runners
        snapshots = Dictionary(v.snapshots.map { ($0.target, $0) }) { a, _ in a }
        closedPRs = Set(v.closedPRs)
        trainSnapshots = v.trainSnapshots
        trainData = Dictionary(v.trainData.map { ($0.repo.lowercased(), $0) }) { a, _ in a }
        discoveredTrains = Dictionary(v.discoveredTrains.map { ($0.repo.lowercased(), (config: Optional($0), at: now)) }) { a, _ in a }
        queue = v.queue
        knownArchs = v.knownArchs.mapValues(Set.init)
        runnerHistories = Dictionary(v.runnerHistories.map { ($0.org, $0) }) { a, _ in a }
        failure = v.failure; lastOK = v.lastOK; polledAt = v.polledAt
        client.seedRates(rest: v.restRate, graphql: v.graphqlRate)
        appliedWaitState = v.waitState
        appliedInterval = v.nextInterval
        appliedQuota = v.quota
        keepRunners(before: before, view: v, now: now)
    }

    /// Holder: the whole warm-start state for a handoff.
    public func exportState(now: Date = Date()) -> EngineState {
        EngineState(view: exportView(now: now), trainAskedAt: trainAskedAt, queueAskedAt: Dictionary(queueAskedAt.map { ($0.key.slug, $0.value) }) { a, _ in a },
                    runnersAskedAt: runnersAskedAt, listedAt: listedAt, waiterPolledAt: waiterPolledAt, backfilledAt: backfilledAt, knownJobs: Array(knownJobs.values),
                    deadRepos: Array(deadRepos), runnerOrgsGone: Array(runnerOrgsGone), waiters: waiters, tracker: tracker.export(), liveSummary: LiveHandoff(),
                    trainLog: history.trainLogSnapshot(now: now))
    }

    /// New holder: continue where the old one stopped (the pacing clocks too, so the first poll does not ask everything again).
    public func importState(_ s: EngineState, now: Date = Date()) {
        applyView(s.view, now: now)
        trainAskedAt = s.trainAskedAt
        queueAskedAt = Dictionary(s.queueAskedAt.compactMap { k, v in RepoRef(slug: k).map { ($0, v) } }) { a, _ in a }
        runnersAskedAt = s.runnersAskedAt; listedAt = s.listedAt; waiterPolledAt = s.waiterPolledAt; backfilledAt = s.backfilledAt
        knownJobs = Dictionary(s.knownJobs.map { ($0.id, $0) }) { a, _ in a }
        deadRepos = Set(s.deadRepos); waiters = s.waiters
        // another device may have taken an organization it cannot see for a user account
        runnerOrgsGone = Set(s.runnerOrgsGone.filter { !hasRunnerHistory($0, now: now) })
        tracker.import(s.tracker)
        if let log = s.trainLog { mergeTrainLog(log, now: now) }
        appliedWaitState = nil; appliedInterval = nil; appliedQuota = nil
    }
}
