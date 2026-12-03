// Data coordinator: loads sessions, polls GitHub, keeps the latest snapshots and builds the board.
// Not thread-safe: the app drives every call from one serial queue.
import Foundation

public final class Engine {
    public let client: GitHubClient
    public let history: History
    public let loader: SessionLoader
    public var prefs: Prefs
    public var seenFailures = Set<String>()

    private var load = SessionLoadResult(sessions: [], total: 0, failures: 0)
    /// `.github/merge-train.json` per watched repo (nil: the repo has none), and when each was last looked up
    private var discoveredTrains: [String: (config: TrainConfig?, at: Date)] = [:]
    /// Architectures seen per organization, kept so the settings can list them while that org is hidden
    private var knownArchs: [String: Set<String>] = [:]
    private var snapshots: [CheckTarget: CheckSnapshot] = [:]
    private var closedPRs = Set<CheckTarget>()
    private var trainSnapshots: [CheckSnapshot] = []
    private var queue = QueueSnapshot.empty
    private var failure: GitHubFailure?
    private var lastOK: Date?
    private var knownJobs: [Int: ActionJob] = [:]
    private var deadRepos = Set<RepoRef>()
    private var runnerOrgsGone = Set<String>()
    private var polledAt: Date?

    public init(client: GitHubClient = GitHubClient(), history: History = History(), loader: SessionLoader = SessionLoader(), prefs: Prefs = Prefs()) {
        self.client = client; self.history = history; self.loader = loader; self.prefs = prefs
    }

    public var githubFailure: GitHubFailure? { failure }

    // MARK: sessions

    public func reloadSessions() { load = loader.load() }

    public var tracked: [Session] { BoardBuilder.trackedSessions(load.sessions, now: Date(), prefs: prefs) }

    public func contexts(for sessions: [Session]) -> [String: GitContext] {
        var out: [String: GitContext] = [:]
        for s in sessions { if let c = RepoResolver.resolve(cwd: s.cwd) { out[s.id] = c } }
        return out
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
        polledAt = now
        let sessions = tracked
        let ctx = contexts(for: sessions)
        pollChecks(sessions: sessions, contexts: ctx, now: now)
        guard failure != .notLoggedIn else { return }
        pollTrain(now: now)
        pollQueue(repos: watchedRepos(sessions: sessions, contexts: ctx), now: now)
        // after everything on screen: a few lookups per poll, so the first poll is not held up
        discoverTrains(repos: watchedRepos(sessions: sessions, contexts: ctx), now: now)
        history.purge(olderThanDays: prefs.historyDays, now: now)
    }

    private func pollChecks(sessions: [Session], contexts: [String: GitContext], now: Date) {
        let targets = load.formatUnreadable ? unreadableTargets() : plan(sessions: sessions, contexts: contexts)
        var fetched: [CheckTarget: CheckSnapshot] = [:]
        do {
            for chunk in stride(from: 0, to: targets.count, by: 20).map({ Array(targets[$0..<min($0 + 20, targets.count)]) }) {
                let data = try client.graphql(CheckQuery.build(chunk))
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
        guard let data = try? client.graphql("query { viewer { pullRequests(first: 30, states: OPEN, orderBy: {field: UPDATED_AT, direction: DESC}) { nodes { number repository { nameWithOwner } } } } }"),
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
        for repo in due.prefix(4) {
            let key = repo.slug.lowercased()
            do {
                let r = try client.rest("repos/\(repo.slug)/contents/.github/merge-train.json")
                discoveredTrains[key] = (TrainConfig.fromContents(r.json, repo: repo.slug), now)
            } catch GitHubFailure.notFound {
                discoveredTrains[key] = (nil, now)
            } catch {
                break
            }
        }
    }

    /// Train PRs referenced by the latest 🚂 comment of a train-labelled PR ("Train #120").
    private func pollTrain(now: Date) {
        let trains = trainConfigs
        let wanted: [CheckTarget] = snapshots.values.compactMap { s in
            guard s.prOpen, let c = trains[s.target.repo.slug.lowercased()], !c.labels.isDisjoint(with: s.labels), let body = BoardBuilder.latestTrainComment(s),
                  let n = BoardBuilder.firstPRNumber(body) else { return nil }
            return CheckTarget.pr(s.target.repo, n)
        }
        let targets = Array(Set(wanted)).sorted { $0.key < $1.key }
        guard !targets.isEmpty else { trainSnapshots = []; return }
        if let data = try? client.graphql(CheckQuery.build(targets)) {
            trainSnapshots = Array(CheckQuery.parse(data, targets: targets, now: now).values)
        }
    }

    private func pollQueue(repos: [RepoRef], now: Date) {
        var jobs: [ActionJob] = []
        for repo in repos.prefix(12) where !deadRepos.contains(repo) {
            do { jobs += try ActionsFetcher.jobs(client: client, repo: repo) }
            catch GitHubFailure.notFound, GitHubFailure.forbidden { deadRepos.insert(repo) }
            catch let f as GitHubFailure { if case .rateLimited = f { failure = f }; break }
            catch { break }
        }
        var runners: [ActionRunner] = []
        var denied: [String] = []
        let skipped = Set(prefs.hiddenRunnerOrgs)
        for org in Set(repos.map(\.owner)).sorted() where !runnerOrgsGone.contains(org) && !skipped.contains(org) {
            do {
                let found = try ActionsFetcher.runners(client: client, org: org)
                knownArchs[org, default: []].formUnion(found.map(\.arch))  // already normalized by ActionRunner.arch
                runners += found
            }
            catch GitHubFailure.forbidden { denied.append(org) }
            catch GitHubFailure.notFound { runnerOrgsGone.insert(org) }   // a user account, not an organization
            catch { break }
        }
        reconcile(current: jobs, now: now)
        queue = QueueSnapshot(jobs: jobs, runners: runners, runnerOrgsDenied: denied, fetchedAt: now)
    }

    /// Jobs that left the queued/in-progress lists have finished: look each up once for its real timings.
    private func reconcile(current: [ActionJob], now: Date) {
        let cur = Set(current.map(\.id))
        let gone = Reconcile.vanished(previous: Set(knownJobs.keys), current: cur)
        for id in gone.prefix(8) {
            guard let old = knownJobs[id], let j = try? client.rest("repos/\(old.repo.slug)/actions/jobs/\(id)").json as? [String: Any],
                  let start = Date.parseISO(j["started_at"] as? String), let end = Date.parseISO(j["completed_at"] as? String) else { continue }
            history.recordJob(id: id, repo: old.repo.slug, labels: old.labels, workflow: old.workflow,
                              queuedAt: old.createdAt, startedAt: start, completedAt: end)
        }
        let goneRuns = Set(knownJobs.values.filter { gone.contains($0.id) }.map(\.runID)).subtracting(current.map(\.runID))
        for rid in goneRuns.prefix(6) {
            guard let old = knownJobs.values.first(where: { $0.runID == rid }),
                  let r = try? client.rest("repos/\(old.repo.slug)/actions/runs/\(rid)").json as? [String: Any],
                  let start = Date.parseISO(r["run_started_at"] as? String), let end = Date.parseISO(r["updated_at"] as? String) else { continue }
            history.recordRun(id: rid, repo: old.repo.slug, workflow: old.workflow, duration: end.timeIntervalSince(start),
                              success: (r["conclusion"] as? String) == "success")
        }
        knownJobs = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
    }

    // MARK: output

    public var active: Bool {
        snapshots.values.contains { !$0.unfinished.isEmpty } || !queue.jobs.isEmpty
    }

    public func nextInterval() -> TimeInterval {
        PollPolicy.interval(active: active, rateFraction: client.rateFraction, usedThisHour: usedThisHour,
                            activeSeconds: prefs.activePollSeconds, idleSeconds: prefs.idlePollSeconds)
    }

    public var usedThisHour: Int { let u = client.usage.hourly(); return u.graphqlPoints + u.restCalls }

    public func board(now: Date = Date()) -> BoardState {
        let sessions = load.sessions
        let ctx = contexts(for: BoardBuilder.trackedSessions(sessions, now: now, prefs: prefs))
        let history = self.history
        let input = BoardInput(
            now: now, sessions: sessions, formatUnreadable: load.formatUnreadable, cliVersions: load.cliVersions, contexts: ctx,
            snapshots: snapshots, trainSnapshots: trainSnapshots, queue: queue, githubFailure: failure, lastGitHubOK: lastOK,
            prefs: prefs, seenFailures: seenFailures,
            medianJob: { history.medianJob(labels: $0, now: now) }, medianRun: { history.medianRun(repo: $0, workflow: $1) },
            trains: trainConfigs)
        return BoardBuilder.build(input)
    }

    public var sessionSummary: (total: Int, running: Int, versions: [String]) {
        (load.total, load.sessions.filter { $0.phase == .working }.count, load.cliVersions)
    }
}
