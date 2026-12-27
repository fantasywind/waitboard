// Data coordinator: loads sessions, polls GitHub, keeps the latest snapshots and builds the board.
// Not thread-safe: the app drives every call from one serial queue.
import Foundation

public final class Engine {
    public let client: GitHubClient
    public let history: History
    public let loader: SessionLoader
    /// Where sessions and their git contexts come from. Standalone: the local jobs directory, exactly as before.
    public var source: WatchSource
    public var prefs: Prefs
    /// `.standalone` runs today's code path untouched; relay modes are set only by the app, iOS coordinator or agent loop (relay DESIGN 11.4).
    public var mode: EngineMode = .standalone
    /// Holder only: asked before each batch of requests; false means the lease was lost and nothing more is sent.
    public var fence: (() -> Bool)?
    /// Another device is looking at the board (relay viewers or waits). In standalone it stays false.
    public var externalDemand = false
    public var seenFailures = Set<String>()
    /// Failures marked seen because their run was rerun: they count as new again once the row has stopped failing.
    private var rerunKeys = Set<String>()
    /// "Now" for the reads that take no time argument (`tracked`, `active`). Tests (the golden recorder) drive it; the app keeps the wall clock.
    public var clock: () -> Date = { Date() }
    /// `waitboard wait` requests that are still alive; the app refreshes this from the request files before each poll.
    public var waiters: [WaitRequest] = []
    let tracker = RunTracker()

    var load = SessionLoadResult(sessions: [], total: 0, failures: 0)
    /// `.github/merge-train.json` per watched repo (nil: the repo has none), and when each was last looked up
    var discoveredTrains: [String: (config: TrainConfig?, at: Date)] = [:]
    /// Architectures seen per organization, kept so the settings can list them while that org is hidden
    var knownArchs: [String: Set<String>] = [:]
    var snapshots: [CheckTarget: CheckSnapshot] = [:]
    var closedPRs = Set<CheckTarget>()
    var trainSnapshots: [CheckSnapshot] = []
    /// Per merge train repo (lowercased slug): what GitHub last said, and when it was last asked
    var trainData: [String: TrainData] = [:]
    var trainAskedAt: [String: Date] = [:]
    /// The departure log of the merge train repos; nil (tests, the CLI) means none is kept.
    public var trainLog: TrainLogRecorder?
    var queue = QueueSnapshot.empty
    var failure: GitHubFailure?
    var lastOK: Date?
    var knownJobs: [Int: ActionJob] = [:]
    var deadRepos = Set<RepoRef>()
    var runnerOrgsGone = Set<String>()
    var polledAt: Date?
    public var polledAtDate: Date? { polledAt }
    var waiterPolledAt: Date?
    /// Last runner-count row written per "org|arch", so a steady count is not written on every poll
    var lastCounts: [String: (at: Date, online: Int, busy: Int)] = [:]
    /// Repos the queue was polled for this round, and the finished runs still to be looked up for the Gantt chart
    var queueRepos: [RepoRef] = []
    var queueAskedAt: [RepoRef: Date] = [:]
    var runnersAskedAt: [String: Date] = [:]
    /// Each organization's runner list is fetched at most this often.
    static let runnersEvery: TimeInterval = 30
    /// Last known runners kept beyond the poll or view that brought them (see RunnerContinuity.swift)
    var keptRunners: [String: [ActionRunner]] = [:]
    var runnersReadAt: [String: Date] = [:]
    var runnerProblems: [String: String] = [:]
    var followerRunnersAskedAt: [String: Date] = [:]
    /// Organizations whose runners the last applied view carried
    var viewRunnerOrgs = Set<String>()
    var pendingRuns: [BackfillRun] = []
    var listedAt: [String: Date] = [:]
    var backfilledAt: Date?
    var runnerHistories: [String: RunnerHistory] = [:]
    /// Follower: the holder's wait state and poll interval as last applied.
    var appliedWaitState: WaitState?
    var appliedInterval: TimeInterval?
    var appliedQuota: QuotaInfo?

    struct BackfillRun: Equatable { let repo: RepoRef; let id: Int; let workflow: String; let branch: String; let createdAt: Date }

    public init(client: GitHubClient, history: History = History(), loader: SessionLoader = SessionLoader(), prefs: Prefs = Prefs(), source: WatchSource? = nil) {
        self.client = client; self.history = history; self.loader = loader; self.prefs = prefs
        self.source = source ?? LocalWatchSource(loader: loader)
    }

    /// False for a follower and when the holder lost its lease: no request may leave.
    var mayPoll: Bool {
        switch mode {
        case .standalone, .degraded: return true
        case .holder: return fence?() ?? true
        case .follower: return false
        }
    }

    public var githubFailure: GitHubFailure? { failure }

    // MARK: sessions

    /// True when what was loaded differs from the previous load.
    @discardableResult
    public func reloadSessions() -> Bool {
        let next = source.load()
        defer { load = next }
        return next != load
    }
    /// The sessions as last loaded (what a Mac publishes in its manifest).
    public func loadedSessions() -> SessionLoadResult { load }

    public var tracked: [Session] { BoardBuilder.trackedSessions(load.sessions, now: clock(), prefs: prefs) }

    public func contexts(for sessions: [Session]) -> [String: GitContext] {
        source.contexts(for: sessions)
    }

    // MARK: planning

    /// What to ask GitHub about: each tracked session's recent PRs and its branch head.
    public func plan(sessions: [Session], contexts: [String: GitContext]) -> [CheckTarget] {
        var seen = Set<CheckTarget>()
        var out: [CheckTarget] = []
        func add(_ t: CheckTarget) { if !closedPRs.contains(t), seen.insert(t).inserted { out.append(t) } }
        let ordered = sessions.sorted { ($0.phase == .done ? 1 : 0, -($0.updatedAt ?? .distantPast).timeIntervalSince1970) < ($1.phase == .done ? 1 : 0, -($1.updatedAt ?? .distantPast).timeIntervalSince1970) }
        for s in ordered {
            s.prRefs.suffix(5).forEach { add(.pr($0.repo, $0.number)) }
            if let c = contexts[s.id], let b = c.branch { add(.branch(c.repo, b)) }
        }
        return Array(out.prefix(80))
    }

    /// Every organization runners could come from, with the architectures seen there so far.
    public func runnerCatalog() -> [(org: String, archs: [String])] {
        let orgs = Set(watchedRepos(sessions: tracked, contexts: contexts(for: tracked)).map(\.owner))
            .union(knownArchs.keys).subtracting(runnerOrgsGone)
        return orgs.sorted().map { ($0, (knownArchs[$0] ?? []).sorted()) }
    }

    public func watchedRepos(sessions: [Session], contexts: [String: GitContext]) -> [RepoRef] {
        var set = Set(sessions.compactMap { contexts[$0.id]?.repo })
        prefs.extraRepos.compactMap(RepoRef.init(slug:)).forEach { set.insert($0) }
        prefs.removedRepos.compactMap(RepoRef.init(slug:)).forEach { set.remove($0) }
        return set.sorted()
    }

    // MARK: polling

    /// One full GitHub cycle. Failures are recorded per source; what was fetched earlier stays.
    public func poll(now: Date = Date()) {
        guard mayPoll else { return }
        polledAt = now
        let sessions = tracked
        let ctx = contexts(for: sessions)
        pollChecks(sessions: sessions, contexts: ctx, now: now)
        releaseRerunKeys()
        guard failure != .notLoggedIn, mayPoll else { return }
        pollTrain(now: now)
        guard mayPoll else { return }
        pollQueue(repos: watchedRepos(sessions: sessions, contexts: ctx), now: now)
        guard mayPoll else { return }
        backfill(now: now)
        guard mayPoll else { return }
        pollRuns(now: now)
        refreshRunnerHistories(now: now)
        guard mayPoll else { return }
        // after everything on screen: a few lookups per poll, so the first poll is not held up
        discoverTrains(repos: watchedRepos(sessions: sessions, contexts: ctx), now: now)
        // after the discovery, so a repo that just turned out to have a train is shown in the same round
        guard mayPoll else { return }
        pollTrainStatus(now: now)
        history.purge(olderThanDays: prefs.historyDays, now: now)
    }

    /// Applies a rerun or cancel made from the command line. The caller wakes its own poll.
    public func runChanged(_ change: RunChangedRequest) {
        tracker.forget(run: change.runID, repo: change.repo)
        seenFailures.formUnion(change.failureKeys)
        rerunKeys.formUnion(change.failureKeys)
    }

    func releaseRerunKeys() {
        guard !rerunKeys.isEmpty else { return }
        let recovered = Set(snapshots.values.filter { $0.failed.isEmpty }.map { "\($0.target.key):\($0.sha)" }).intersection(rerunKeys)
        seenFailures.subtract(recovered)
        rerunKeys.subtract(recovered)
    }

    /// Recent workflow runs and the targets of `waitboard wait`. Their requests count against the same usage budget as everything else.
    private func pollRuns(now: Date) {
        guard failure != .notLoggedIn else { return }
        let sessions = tracked
        let watched = watchedRepos(sessions: sessions, contexts: contexts(for: sessions))
        waiterPolledAt = now
        tracker.poll(client: client, repos: Array(watched.prefix(12)), hot: hotRepos(), waiters: waiters, now: now)
    }

    /// Repos (lowercased slugs) where something is queued or running, or a tracked PR has unfinished checks: these are looked at every round.
    private func hotRepos() -> Set<String> {
        var hot = Set(queue.jobs.map { $0.repo.slug.lowercased() })
        hot.formUnion(knownJobs.values.map { $0.repo.slug.lowercased() })
        for s in snapshots.values where !s.unfinished.isEmpty { hot.insert(s.target.repo.slug.lowercased()) }
        return hot
    }

    /// How often the targets of `waitboard wait` are looked at between board polls.
    public static let waiterEvery: TimeInterval = 30

    /// Only the wait targets (the few runs or PRs somebody waits for, not the board): used when a new request arrives and by the fast lane.
    /// What it asks is counted as wait-target.
    public func pollWaiters(now: Date = Date()) {
        guard !waiters.isEmpty, failure != .notLoggedIn, mayPoll else { return }
        waiterPolledAt = now
        tracker.poll(client: client, repos: [], hot: [], waiters: waiters, now: now, scope: .waitersOnly)
    }

    /// True when a wait target is unfinished and its last look is `waiterEvery` old. Below 10% of the account quota the fast lane stays off:
    /// the targets then follow the (slowed) main poll.
    public func waitersDue(now: Date = Date()) -> Bool {
        guard mayPoll, !waiters.isEmpty, tracker.hasPending(waiters, now: now), (client.rateFraction ?? 1) > 0.10 else { return false }
        return waiterPolledAt.map { now.timeIntervalSince($0) >= Self.waiterEvery - 0.5 } ?? true
    }

    /// What `waitboard wait` reads. Written after each poll.
    public func waitState(now: Date = Date()) -> WaitState {
        if mode == .follower, let w = appliedWaitState { return w }
        func quota(_ r: RateInfo?) -> WaitState.Quota? { r.map { WaitState.Quota(limit: $0.limit, remaining: $0.remaining, resetAt: $0.resetAt) } }
        return WaitState(updatedAt: now, pollInterval: nextInterval(), pid: ProcessInfo.processInfo.processIdentifier, runs: tracker.runEntries(now: now), prs: tracker.prEntries(),
                         rate: WaitState.Rate(rest: quota(client.restRate), graphql: quota(client.graphqlRate)), waits: tracker.waitAcks(for: waiters), trains: trainStates(now: now))
    }

    private func pollChecks(sessions: [Session], contexts: [String: GitContext], now: Date) {
        let targets = load.formatUnreadable ? unreadableTargets() : plan(sessions: sessions, contexts: contexts)
        var fetched: [CheckTarget: CheckSnapshot] = [:]
        do {
            let chunks = stride(from: 0, to: targets.count, by: 20).map { Array(targets[$0..<min($0 + 20, targets.count)]) }
            let answers = Parallel.map(chunks) { chunk in attempt { (chunk, try self.client.graphql(CheckQuery.build(chunk), category: .prGraphql)) } }
            for answer in answers {
                let (chunk, data) = try answer.get()
                fetched.merge(CheckQuery.parse(data, targets: chunk, now: now)) { $1 }
            }
            failure = nil
            lastOK = now
            for t in targets {
                if let s = fetched[t] {
                    if case .pr = t, !s.prOpen { closedPRs.insert(t) } else { snapshots[t] = s }
                } else if case .branch = t { snapshots[t] = nil }
            }
            let keep = Set(targets)
            snapshots = snapshots.filter { keep.contains($0.key) && !closedPRs.contains($0.key) }
        } catch let f as GitHubFailure {
            failure = f
        } catch {
            failure = .offline
        }
    }

    /// With unreadable sessions there is nothing to map from: fall back to your open PRs in the watched repos.
    private func unreadableTargets() -> [CheckTarget] {
        let wanted = Set(prefs.extraRepos.compactMap(RepoRef.init(slug:)))
        guard let data = try? client.graphql("query { viewer { pullRequests(first: 30, states: OPEN, orderBy: {field: UPDATED_AT, direction: DESC}) { nodes { number repository { nameWithOwner } } } } }", category: .prGraphql),
              let nodes = (((data["viewer"] as? [String: Any])?["pullRequests"] as? [String: Any])?["nodes"]) as? [[String: Any]] else { return [] }
        return nodes.compactMap { n in
            guard let num = n["number"] as? Int, let slug = (n["repository"] as? [String: Any])?["nameWithOwner"] as? String,
                  let repo = RepoRef(slug: slug), wanted.isEmpty || wanted.contains(repo) else { return nil }
            return .pr(repo, num)
        }
    }

    /// Merge train configs in effect: repos with a config file, then hand-added ones.
    public var trainConfigs: [String: TrainConfig] {
        TrainConfig.effective(discovered: discoveredTrains.values.compactMap(\.config), manual: prefs.trainRepos)
    }

    /// Repos that opted in with a config file, for the settings list.
    public var detectedTrainRepos: [String] { discoveredTrains.values.compactMap(\.config?.repo).sorted() }

    /// Look for `.github/merge-train.json` in each watched repo, at most once an hour per repo (ETag keeps repeats free).
    private func discoverTrains(repos: [RepoRef], now: Date) {
        let due = repos.filter { r in discoveredTrains[r.slug.lowercased()].map { now.timeIntervalSince($0.at) >= 3600 } ?? true }
        let answers = Parallel.map(Array(due.prefix(8))) { repo in (repo, attempt { try self.client.rest("repos/\(repo.slug)/contents/.github/merge-train.json", category: .discovery) }) }
        for (repo, answer) in answers {
            let key = repo.slug.lowercased()
            switch answer {
            case .success(let r): discoveredTrains[key] = (TrainConfig.fromContents(r.json, repo: repo.slug), now)
            case .failure(.notFound): discoveredTrains[key] = (nil, now)
            case .failure: continue
            }
        }
    }

    /// Whose train comments count for a repo (see TrainLog.trustedAuthors).
    func trustedTrainAuthors(_ repo: String) -> Set<String> {
        let data = trainData[repo.lowercased()]
        return TrainLog.trustedAuthors([data?.train?.author, data?.closedTrainAuthor], integrators: history.trainIntegrators(repo: repo))
    }

    /// Train PRs referenced by the latest 🚂 comment of a train-labelled PR ("Train #120").
    private func pollTrain(now: Date) {
        let trains = trainConfigs
        let wanted: [CheckTarget] = snapshots.values.compactMap { s in
            guard s.prOpen, let c = trains[s.target.repo.slug.lowercased()], !c.labels.isDisjoint(with: s.labels), let body = BoardBuilder.latestTrainComment(s, trusted: trustedTrainAuthors(s.target.repo.slug))?.body,
                  let n = BoardBuilder.firstPRNumber(body) else { return nil }
            return CheckTarget.pr(s.target.repo, n)
        }
        let targets = Array(Set(wanted)).sorted { $0.key < $1.key }
        guard !targets.isEmpty else { trainSnapshots = []; return }
        if let data = try? client.graphql(CheckQuery.build(targets), category: .train) {
            trainSnapshots = Array(CheckQuery.parse(data, targets: targets, now: now).values)
        }
    }

    /// Every merge train repo is looked at, whether or not you have a PR on it: each minute while a train is out or PRs wait, every 5 minutes otherwise.
    private func pollTrainStatus(now: Date) {
        let configs = trainConfigs
        trainData = trainData.filter { configs[$0.key] != nil }
        trainAskedAt = trainAskedAt.filter { configs[$0.key] != nil }
        let due = configs.values.sorted { $0.id < $1.id }.filter { TrainFetcher.due(trainData[$0.id], asked: trainAskedAt[$0.id], now: now) }
        let asked = due.prefix(6).map { (config: $0, integrators: history.trainIntegrators(repo: $0.repo)) }
        let answers = Parallel.map(asked) { a in
            (a.config, TrainFetcher.fetch(client: self.client, config: a.config, previous: self.trainData[a.config.id], now: now, integrators: a.integrators))
        }
        for (c, answer) in answers {
            trainAskedAt[c.id] = now
            switch answer {
            case .success(let d):
                trainLog?.observe(config: c, previous: trainData[c.id], current: d, now: now)
                trainData[c.id] = d
            case .failure(let f): if case .rateLimited = f { failure = f }
            }
        }
    }

    /// The train PR now on the road for a repo, if any.
    public func openTrain(repo: String) -> TrainPRInfo? { trainData[repo.lowercased()]?.train }

    /// What `waitboard train` prints: one entry per merge train repo, interpreted the way the panel does.
    public func trainStates(now: Date = Date()) -> [WaitState.Train] {
        TrainStatusBuilder.rows(Array(trainData.values), now: now, prefs: prefs).map { WaitState.Train($0, data: trainData[$0.id]) }
    }

    private func pollQueue(repos: [RepoRef], now: Date) {
        let liveRepos = repos.prefix(12).filter { !deadRepos.contains($0) }
        // a repo with nothing going on is asked about its queue only every few minutes; anything running or checking is asked every round
        let hot = hotRepos()
        let jobRepos = QueuePacing.due(liveRepos, hot: hot, lastAsked: queueAskedAt, now: now)
        for r in jobRepos { queueAskedAt[r] = now }
        let skipped = Set(prefs.hiddenRunnerOrgs)
        let orgs = Set(repos.map(\.owner)).sorted().filter { !runnerOrgsGone.contains($0) && !skipped.contains($0) }
        // runner counts move slowly next to the 15 s CI pace: ask each organization at most every 30 s and show the last answer in between
        let orgsDue = orgs.filter { runnersAskedAt[$0].map { now.timeIntervalSince($0) >= Self.runnersEvery - 2 } ?? true }
        for o in orgsDue { runnersAskedAt[o] = now }
        // repos and orgs are independent of each other: ask for all of them at once, one failure only costs its own piece
        var jobAnswers: [(RepoRef, Result<[ActionJob], GitHubFailure>)] = []
        var runnerAnswers: [(String, Result<[ActionRunner], GitHubFailure>)] = []
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            jobAnswers = Parallel.map(jobRepos) { repo in (repo, attempt { try ActionsFetcher.jobs(client: self.client, repo: repo) }) }
        }
        DispatchQueue.global().async(group: group) {
            runnerAnswers = Parallel.map(orgsDue) { org in (org, attempt { try ActionsFetcher.runners(client: self.client, org: org) }) }
        }
        group.wait()

        var jobs: [ActionJob] = []
        for (repo, answer) in jobAnswers {
            switch answer {
            case .success(let found): jobs += found
            case .failure(let f):
                if f == .notFound || f == .forbidden { deadRepos.insert(repo) }
                else {
                    if case .rateLimited = f { failure = f }
                    // not looked at this time: keep what was known so those jobs do not read as finished
                    jobs += knownJobs.values.filter { $0.repo == repo }
                }
            }
        }
        var runners: [ActionRunner] = queue.runners.filter { r in orgs.contains(r.org) && !orgsDue.contains(r.org) }
        var denied: [String] = queue.runnerOrgsDenied.filter { o in orgs.contains(o) && !orgsDue.contains(o) }
        for (org, answer) in runnerAnswers {
            switch answer {
            case .success(let found):
                knownArchs[org, default: []].formUnion(found.map(\.arch))  // already normalized by ActionRunner.arch
                recordCounts(org: org, runners: found, now: now)
                runners += found
                runnersReadAt[org] = now; runnerProblems[org] = nil; keptRunners[org] = nil
            case .failure(let f):
                // what is asked next stays as in the TypeScript engine; the last answer is only kept for the board
                if f == .forbidden { denied.append(org) }
                if f == .notFound { runnerOrgsGone.insert(org) }   // a user account, not an organization
                let known = queue.runners.filter { $0.org == org }
                if !known.isEmpty { keptRunners[org] = known }
                if keptRunners[org] != nil, f != .forbidden { runnerProblems[org] = Self.runnerProblem(f) }
            }
        }
        queueRepos = Array(liveRepos)
        reconcile(current: jobs, now: now)
        queue = QueueSnapshot(jobs: jobs, runners: runners, runnerOrgsDenied: denied, fetchedAt: now)
    }

    /// Jobs that left the queued/in-progress lists have finished: look each up once for its real timings.
    private func reconcile(current: [ActionJob], now: Date) {
        let cur = Set(current.map(\.id))
        let gone = Reconcile.vanished(previous: Set(knownJobs.keys), current: cur)
        let lookedUp = Parallel.map(Array(gone.prefix(8))) { id -> (Int, ActionJob, [String: Any])? in
            guard let old = self.knownJobs[id], let j = try? self.client.rest("repos/\(old.repo.slug)/actions/jobs/\(id)", category: .reconcile).json as? [String: Any] else { return nil }
            return (id, old, j)
        }
        for case let (id, old, j)? in lookedUp {
            guard let start = Date.parseISO(j["started_at"] as? String), let end = Date.parseISO(j["completed_at"] as? String) else { continue }
            history.recordJob(id: id, repo: old.repo.slug, labels: old.labels, workflow: old.workflow,
                              queuedAt: old.createdAt, startedAt: start, completedAt: end,
                              runnerName: (j["runner_name"] as? String) ?? old.runnerName, jobName: (j["name"] as? String) ?? old.name,
                              runID: old.runID, headBranch: (j["head_branch"] as? String) ?? old.headBranch, conclusion: j["conclusion"] as? String)
        }
        let goneRuns = Set(knownJobs.values.filter { gone.contains($0.id) }.map(\.runID)).subtracting(current.map(\.runID))
        let ranUp = Parallel.map(Array(goneRuns.prefix(6))) { rid -> (Int, ActionJob, [String: Any])? in
            guard let old = self.knownJobs.values.first(where: { $0.runID == rid }),
                  let r = try? self.client.rest("repos/\(old.repo.slug)/actions/runs/\(rid)", category: .reconcile).json as? [String: Any] else { return nil }
            return (rid, old, r)
        }
        for case let (rid, old, r)? in ranUp {
            guard let start = Date.parseISO(r["run_started_at"] as? String), let end = Date.parseISO(r["updated_at"] as? String) else { continue }
            history.recordRun(id: rid, repo: old.repo.slug, workflow: old.workflow, duration: end.timeIntervalSince(start),
                              success: (r["conclusion"] as? String) == "success")
        }
        knownJobs = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
    }

    // MARK: runner history

    /// One row per architecture of the organization, read from the runner list this poll already fetched (no extra request).
    func recordCounts(org: String, runners: [ActionRunner], now: Date) {
        let present = runners.filter { $0.online || $0.busy }
        // sorted: a Set walks in a different order every launch, and samples of one instant would be stored in that order
        for arch in knownArchs[org, default: []].union(present.map(\.arch)).sorted() {
            let mine = present.filter { $0.arch == arch }
            let key = "\(org)|\(arch)"
            let busy = mine.filter(\.busy).count
            guard Gantt.shouldRecord(previous: lastCounts[key], online: mine.count, busy: busy, now: now) else { continue }
            history.recordRunnerCount(org: org, arch: arch, online: mine.count, busy: busy, at: now)
            lastCounts[key] = (now, mine.count, busy)
        }
    }

    /// Fill the spans the app was closed for: finished runs of the watched repos, their jobs fetched once and cached for good.
    /// A poll spends at most `Backfill.budget` requests and none once the hour is nearly used, so the poll rate never drops for this.
    private func backfill(now: Date) {
        guard failure == nil, client.rateFraction.map({ $0 > 0.3 }) ?? true, backfilledAt.map({ now.timeIntervalSince($0) >= Backfill.pace }) ?? true else { return }
        var budget = Backfill.budget(usedThisHour: usedThisHour)
        guard budget > 0 else { return }
        backfilledAt = now
        let from = now.addingTimeInterval(-24 * 3600)
        var windows: [String: [DateInterval]] = [:]
        for org in Set(queue.runners.map(\.org)) {
            let spans = Gantt.gaps(samples: history.runnerCounts(org: org, since: from.addingTimeInterval(-Gantt.gapThreshold)).map(\.ts), from: from, to: now)
            if !spans.isEmpty { windows[org.lowercased()] = spans }
        }
        guard !windows.isEmpty else { pendingRuns = []; return }

        // 1. look for runs that finished inside a span nobody was watching (at most half the budget)
        let due = queueRepos.filter { windows[$0.owner.lowercased()] != nil && listedAt[$0.slug].map { now.timeIntervalSince($0) >= Backfill.listAgain } ?? true }
        let listing = Backfill.take(due, budget: max(1, budget / 2)).now
        budget -= listing.count
        let lists = Parallel.map(listing) { repo -> (RepoRef, Result<RESTResultBox, GitHubFailure>) in
            let since = (windows[repo.owner.lowercased()] ?? []).map(\.start).min()?.addingTimeInterval(-3 * 3600) ?? from
            return (repo, attempt { RESTResultBox(json: try self.client.rest(Backfill.listPath(repo: repo.slug, since: since), category: .backfill).json) })
        }
        for (repo, answer) in lists {
            guard case .success(let box) = answer else {
                if case .failure(.rateLimited) = answer { failure = .rateLimited(resetAt: client.restRate?.resetAt) }
                continue
            }
            listedAt[repo.slug] = now
            let runs = ((box.json as? [String: Any])?["workflow_runs"] as? [[String: Any]] ?? []).compactMap { r -> BackfillRun? in
                guard let id = r["id"] as? Int, let end = Date.parseISO(r["updated_at"] as? String),
                      let start = Date.parseISO(r["run_started_at"] as? String) ?? Date.parseISO(r["created_at"] as? String),
                      Backfill.overlaps(start: start, end: end, windows: windows[repo.owner.lowercased()] ?? []) else { return nil }
                return BackfillRun(repo: repo, id: id, workflow: (r["name"] as? String) ?? "", branch: (r["head_branch"] as? String) ?? "", createdAt: start)
            }
            let fresh = Set(runs.map(\.id)).subtracting(history.backfilledRuns(among: runs.map(\.id)))
            pendingRuns += runs.filter { fresh.contains($0.id) && !pendingRuns.contains($0) }
        }

        // 2. fetch the jobs of the pending runs with what is left of the budget
        let (batch, later) = Backfill.take(pendingRuns, budget: budget)
        pendingRuns = later
        let fetched = Parallel.map(batch) { run -> (BackfillRun, Result<RESTResultBox, GitHubFailure>) in
            (run, attempt { RESTResultBox(json: try self.client.rest("repos/\(run.repo.slug)/actions/runs/\(run.id)/jobs?per_page=100", category: .backfill).json) })
        }
        for (run, answer) in fetched {
            switch answer {
            case .success(let box):
                let jobs = ActionsParser.jobs(box.json, repo: run.repo, run: ["id": run.id, "name": run.workflow, "head_branch": run.branch], includeCompleted: true)
                for j in jobs where j.isSelfHosted && j.status == "completed" {
                    guard let start = j.startedAt, let end = j.completedAt, let runner = j.runnerName, !runner.hasPrefix("GitHub Actions") else { continue }
                    history.recordJob(id: j.id, repo: run.repo.slug, labels: j.labels, workflow: run.workflow, queuedAt: j.createdAt, startedAt: start, completedAt: end,
                                      runnerName: runner, jobName: j.name, runID: run.id, headBranch: run.branch, conclusion: j.conclusion, seenAt: end)
                }
                history.markBackfilled(runID: run.id, repo: run.repo.slug, createdAt: run.createdAt)
            case .failure(.notFound), .failure(.forbidden):
                history.markBackfilled(runID: run.id, repo: run.repo.slug, createdAt: run.createdAt)
            case .failure(.rateLimited):
                failure = .rateLimited(resetAt: client.restRate?.resetAt)
                pendingRuns.append(run)
            case .failure: pendingRuns.append(run)
            }
        }
    }

    private struct RESTResultBox { let json: Any }

    /// Jobs and runner counts of the last day per organization, as the panel's usage line and the Gantt chart draw them.
    func refreshRunnerHistories(now: Date) {
        let from = now.addingTimeInterval(-24 * 3600)
        var out: [String: RunnerHistory] = [:]
        let refused = Set(queue.runnerOrgsDenied)
        for org in Set(queue.runners.map(\.org)).union(refused).sorted() {
            var jobs = Dictionary(uniqueKeysWithValues: history.ganttJobs(org: org, since: from).map { ($0.id, $0) })
            for j in queue.jobs where j.isSelfHosted && j.repo.owner.lowercased() == org.lowercased() && !(j.runnerName ?? "").hasPrefix("GitHub Actions") {
                jobs[j.id] = GanttJob(id: j.id, repo: j.repo.slug, labels: j.labels, workflow: j.workflow, jobName: j.name, branch: j.headBranch, runner: j.runnerName ?? "",
                                      conclusion: nil, queuedAt: j.createdAt, startedAt: j.isQueued ? nil : (j.startedAt ?? j.createdAt), completedAt: nil)
            }
            // no runner list for a refused organization: the architectures come from its jobs
            let archs = knownArchs[org, default: []].union(jobs.values.map(\.arch))
            let hidden = Set(archs.filter { prefs.isRunnerArchHidden(org: org, arch: $0) })
            let counts = history.runnerCounts(org: org, since: from.addingTimeInterval(-Gantt.gapThreshold))
            out[org] = RunnerHistory(org: org, jobs: jobs.values.sorted { ($0.queuedAt, $0.id) < ($1.queuedAt, $1.id) }, counts: counts, hiddenArchs: hidden, now: now,
                                      capacityEstimated: refused.contains(org))
        }
        runnerHistories = out
    }

    // MARK: output

    public var active: Bool {
        snapshots.values.contains { !$0.unfinished.isEmpty } || !queue.jobs.isEmpty || tracker.hasPending(waiters, now: clock()) || externalDemand
    }

    public func nextInterval() -> TimeInterval {
        if mode == .follower, let i = appliedInterval { return i }
        return PollPolicy.interval(active: active, rateFraction: client.rateFraction, usedThisHour: usedThisHour,
                            activeSeconds: prefs.activePollSeconds, idleSeconds: prefs.idlePollSeconds)
    }

    /// The account quota for a screen: the holder's own reading, or the one its view carried when this is a follower.
    public var quota: QuotaInfo? {
        if mode == .follower { return appliedQuota }
        return QuotaInfo.of(rest: client.restRate, graphql: client.graphqlRate, usedThisHour: usedThisHour)
    }

    public var usedThisHour: Int { let u = client.usage.hourly(); return u.graphqlPoints + u.restCalls }

    public func board(now: Date = Date()) -> BoardState {
        let sessions = load.sessions
        let ctx = contexts(for: BoardBuilder.trackedSessions(sessions, now: now, prefs: prefs))
        let history = self.history
        let queue = queueForBoard
        let input = BoardInput(
            now: now, sessions: sessions, formatUnreadable: load.formatUnreadable, cliVersions: load.cliVersions, contexts: ctx,
            snapshots: snapshots, trainSnapshots: trainSnapshots, queue: queue, githubFailure: failure, lastGitHubOK: lastOK,
            prefs: prefs, seenFailures: seenFailures,
            medianJob: { history.medianJob(labels: $0, now: now) }, medianRun: { history.medianRun(repo: $0, workflow: $1) },
            trains: trainConfigs, trainData: Array(trainData.values),
            trainIntegrators: Dictionary(uniqueKeysWithValues: trainConfigs.keys.map { ($0, history.trainIntegrators(repo: $0)) }))
        var board = BoardBuilder.build(input)
        board.runners = markStaleRunners(board.runners)
        board.runnerHistory = runnerHistories
        board.quota = quota
        return board
    }

    public var sessionSummary: (total: Int, running: Int, versions: [String]) {
        (load.total, load.sessions.filter { $0.phase == .working }.count, load.cliVersions)
    }
}
