// Workflow runs for state.json: the recent runs of the watched repos plus whatever `waitboard wait` asked for.
// Listing a repo's runs is an ETag request, so an unchanged list costs no quota. Not thread-safe: Engine drives it from its serial queue.
import Foundation

public final class RunTracker {
    /// Finished runs stay in state.json this long.
    public static let window: TimeInterval = 2 * 3600
    /// A repo nobody is waiting on is listed at most this often unless something in it is running.
    static let idleListEvery: TimeInterval = 300
    /// A repo with something running is listed at most this often for state.json (the panel has its own, faster queue poll; a `waitboard wait` target has the 30 s lane).
    static let hotListEvery: TimeInterval = 60
    static let failedJobLookupsPerPoll = 3
    static let refreshLookupsPerPoll = 4

    /// `.board`: the whole round (watched repos, unfinished runs, failed job names). `.waitersOnly`: just the targets of `waitboard wait`.
    public enum Scope { case board, waitersOnly }

    var runs: [Int: WaitState.Run] = [:]
    var failedJobs: [Int: [String]] = [:]
    var prSnapshots: [String: CheckSnapshot] = [:]
    var acks: [String: String] = [:]
    var listedAt: [String: Date] = [:]
    var firstSeen: [Int: Date] = [:]

    public init() {}

    // MARK: parsing

    public static func parseRun(_ j: [String: Any], repo: String) -> WaitState.Run? {
        guard let id = j["id"] as? Int, let status = j["status"] as? String else { return nil }
        let prs = (j["pull_requests"] as? [[String: Any]]) ?? []
        return WaitState.Run(
            repo: repo, id: id, workflow: (j["name"] as? String) ?? "", headSha: (j["head_sha"] as? String) ?? "",
            branch: (j["head_branch"] as? String) ?? "", event: (j["event"] as? String) ?? "", pr: prs.compactMap { $0["number"] as? Int }.first,
            status: status, conclusion: j["conclusion"] as? String, failedJobs: [], url: (j["html_url"] as? String) ?? "",
            createdAt: Date.parseISO(j["created_at"] as? String), updatedAt: Date.parseISO(j["updated_at"] as? String) ?? Date.parseISO(j["created_at"] as? String) ?? Date())
    }

    public static func parseRuns(_ json: Any, repo: String) -> [WaitState.Run] {
        (((json as? [String: Any])?["workflow_runs"]) as? [[String: Any]] ?? []).compactMap { parseRun($0, repo: repo) }
    }

    public static func isFailure(_ conclusion: String?) -> Bool { ["failure", "timed_out", "startup_failure", "action_required"].contains(conclusion ?? "") }

    static func prKey(_ repo: String, _ n: Int) -> String { "\(repo.lowercased())#\(n)" }

    private func matches(_ r: WaitState.Run, _ w: WaitRequest) -> Bool {
        guard r.repo.lowercased() == w.repo.lowercased(), let sha = w.sha?.lowercased(), !sha.isEmpty, r.headSha.lowercased().hasPrefix(sha) else { return false }
        return w.workflow.map { r.workflow.lowercased() == $0.lowercased() } ?? true
    }

    /// True once the request needs no more polling: its run finished, its runs for the commit all finished, or its PR checks all finished.
    public func satisfied(_ w: WaitRequest, now: Date) -> Bool {
        switch w.kind {
        case .run:
            return w.run.flatMap { runs[$0] }?.isComplete ?? false
        case .sha:
            let mine = runs.values.filter { matches($0, w) }
            guard !mine.isEmpty, mine.allSatisfy(\.isComplete) else { return false }
            // sibling workflows of the same push appear a few seconds apart: give them 30 s unless one workflow was named
            if w.workflow != nil { return true }
            return mine.compactMap { firstSeen[$0.id] }.max().map { now.timeIntervalSince($0) >= 30 } ?? true
        case .pr:
            guard let n = w.pr, let s = prSnapshots[Self.prKey(w.repo, n)] else { return false }
            return !s.prOpen || (!s.checks.isEmpty && s.unfinished.isEmpty)
        }
    }

    public func hasPending(_ waiters: [WaitRequest], now: Date = Date()) -> Bool {
        waiters.contains { !satisfied($0, now: now) && acks[$0.id] != "notFound" }
    }

    // MARK: polling

    /// - repos: watched repos, listed when `hot` (something running there) or when their last listing is old.
    public func poll(client: GitHubClient, repos: [RepoRef], hot: Set<String>, waiters: [WaitRequest], now: Date, scope: Scope = .board) {
        let live = waiters.filter { $0.expiresAt > now }
        acks = acks.filter { k, _ in live.contains { $0.id == k } }
        let board = scope == .board
        let pending = live.filter { !satisfied($0, now: now) }
        // a sha waiter with the full sha asks for exactly that commit's runs; anything else needs the repo's recent list
        func exactSHA(_ w: WaitRequest) -> Bool { w.kind == .sha && (w.sha?.count ?? 0) == 40 }
        let waitRepos = Set(pending.filter { board || ($0.kind == .sha && !exactSHA($0)) }.compactMap(\.repoRef))

        // 1. recent runs of each repo (one ETag request each; an unchanged list answers 304 and costs nothing)
        let tracked = Set(runs.values.filter { !$0.isComplete }.map { $0.repo.lowercased() })
        var toList = Set(waitRepos)
        if board {
            for r in repos {
                let s = r.slug.lowercased()
                let every = hot.contains(s) || tracked.contains(s) ? Self.hotListEvery : Self.idleListEvery
                if listedAt[s].map({ now.timeIntervalSince($0) >= every - 2 }) ?? true { toList.insert(r) }
            }
        }
        var paths: [(RepoRef, String, UsageCategory)] = toList.sorted().map { ($0, "repos/\($0.slug)/actions/runs?per_page=30", waitRepos.contains($0) ? .waitTarget : .runsList) }
        for w in pending where exactSHA(w) {
            if let r = w.repoRef, let sha = w.sha { paths.append((r, "repos/\(r.slug)/actions/runs?head_sha=\(sha)&per_page=30", .waitTarget)) }
        }
        let lists = Parallel.map(paths) { (repo, path, category) in (repo, attempt { try client.rest(path, category: category).json }) }
        var listedNow = Set<Int>()
        for (repo, answer) in lists {
            guard case .success(let json) = answer else { continue }
            if board { listedAt[repo.slug.lowercased()] = now }
            // the list also holds old runs: only those inside the window are worth keeping unless somebody waits for them
            let cutoff = now.addingTimeInterval(-Self.window)
            for r in Self.parseRuns(json, repo: repo.slug) where !r.isComplete || r.updatedAt >= cutoff || live.contains(where: { matches(r, $0) }) {
                absorb(r, now: now); listedNow.insert(r.id)
            }
        }

        // 2. runs that were unfinished and fell off the listing, and run ids somebody waits for that no listing showed
        var lookups: [(String, Int, UsageCategory)] = !board ? [] : runs.values.filter { !$0.isComplete && !listedNow.contains($0.id) }.prefix(Self.refreshLookupsPerPoll).map { ($0.repo, $0.id, .run) }
        for w in live where w.kind == .run && !satisfied(w, now: now) && acks[w.id] != "notFound" {
            if let id = w.run, !listedNow.contains(id), !lookups.contains(where: { $0.1 == id }) { lookups.append((w.repo, id, .waitTarget)) }
        }
        let singles = Parallel.map(lookups) { (repo, id, category) in (repo, id, attempt { try client.rest("repos/\(repo)/actions/runs/\(id)", category: category).json }) }
        for (repo, id, answer) in singles {
            switch answer {
            case .success(let json): if let o = json as? [String: Any], let r = Self.parseRun(o, repo: repo) { absorb(r, now: now) }
            case .failure(.notFound):
                if let w = live.first(where: { $0.kind == .run && $0.run == id }) { acks[w.id] = "notFound" }
                runs[id] = nil
            case .failure: continue
            }
        }

        // 3. pull requests somebody waits for (one GraphQL request for all of them)
        let prTargets: [(WaitRequest, RepoRef, Int)] = pending.compactMap { w in
            guard w.kind == .pr, let r = w.repoRef, let n = w.pr else { return nil }
            return (w, r, n)
        }
        if !prTargets.isEmpty {
            let targets = prTargets.map { CheckTarget.pr($0.1, $0.2) }
            if case .success(let data) = attempt({ try client.graphql(CheckQuery.build(targets), category: .waitTarget) }) {
                let parsed = CheckQuery.parse(data, targets: targets, now: now)
                for (w, r, n) in prTargets {
                    if let s = parsed[.pr(r, n)] { prSnapshots[Self.prKey(r.slug, n)] = s } else { acks[w.id] = "notFound" }
                }
            }
        }

        // 4. names of the failed jobs of failed runs inside the window, looked up once per run and kept
        let cutoff = now.addingTimeInterval(-Self.window)
        let needJobs = runs.values.filter { r in
            r.isComplete && Self.isFailure(r.conclusion) && failedJobs[r.id] == nil && r.updatedAt >= cutoff
                && (board || live.contains { matches(r, $0) || ($0.kind == .run && $0.run == r.id) })
        }.sorted { $0.updatedAt > $1.updatedAt }.prefix(Self.failedJobLookupsPerPoll)
        let jobCategory: UsageCategory = board ? .jobs : .waitTarget
        let jobAnswers = Parallel.map(Array(needJobs)) { r in (r, attempt { try client.rest("repos/\(r.repo)/actions/runs/\(r.id)/jobs?per_page=100", category: jobCategory).json }) }
        for (r, answer) in jobAnswers {
            switch answer {
            case .success(let json):
                let jobs = ((json as? [String: Any])?["jobs"] as? [[String: Any]]) ?? []
                failedJobs[r.id] = jobs.filter { Self.isFailure($0["conclusion"] as? String) }.compactMap { $0["name"] as? String }
            case .failure(.notFound), .failure(.forbidden): failedJobs[r.id] = []
            case .failure: continue
            }
        }

        // 5. forget what left the window
        runs = runs.filter { id, r in !r.isComplete || r.updatedAt >= cutoff || live.contains { w in matches(r, w) || (w.kind == .run && w.run == id) } }
        failedJobs = failedJobs.filter { runs[$0.key] != nil }
        firstSeen = firstSeen.filter { runs[$0.key] != nil }
        let keepPR = Set(live.compactMap { w in w.pr.map { Self.prKey(w.repo, $0) } })
        prSnapshots = prSnapshots.filter { keepPR.contains($0.key) }
    }

    /// A run was just rerun or cancelled: what is held about it is out of date, and its repo is listed again at the next poll.
    func forget(run id: Int, repo: String) {
        runs[id] = nil
        failedJobs[id] = nil
        listedAt[repo.lowercased()] = nil
    }

    private func absorb(_ r: WaitState.Run, now: Date) {
        if firstSeen[r.id] == nil { firstSeen[r.id] = now }
        runs[r.id] = r
    }

    // MARK: output

    public func runEntries(now: Date) -> [WaitState.Run] {
        let cutoff = now.addingTimeInterval(-Self.window)
        return runs.values.filter { !$0.isComplete || $0.updatedAt >= cutoff }
            .map { r -> WaitState.Run in var c = r; c.failedJobs = failedJobs[r.id] ?? []; return c }
            .sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
    }

    public func prEntries() -> [WaitState.PR] {
        prSnapshots.values.compactMap(Self.prEntry).sorted { ($0.repo, $0.number) < ($1.repo, $1.number) }
    }

    /// A PR snapshot as state.json shows it: counts per check status and the names of the failed checks.
    public static func prEntry(_ s: CheckSnapshot) -> WaitState.PR? {
        guard case .pr(let r, let n) = s.target else { return nil }
        var c = WaitState.Counts()
        for k in s.checks {
            switch k.status { case .pass: c.pass += 1; case .fail: c.fail += 1; case .run: c.run += 1; case .queue: c.queue += 1; case .cancelled: c.cancelled += 1 }
        }
        return WaitState.PR(repo: r.slug, number: n, headSha: s.sha, open: s.prOpen, url: s.prURL ?? "", checks: c,
                            failedChecks: s.failed.map(\.name), updatedAt: s.fetchedAt)
    }

    public func waitAcks(for waiters: [WaitRequest]) -> [WaitState.Ack] {
        waiters.map { WaitState.Ack(id: $0.id, status: acks[$0.id] ?? "tracking") }
    }
}
