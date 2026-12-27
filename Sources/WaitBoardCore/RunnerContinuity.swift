// Runner data stays on screen whoever polls: a follower reads the runner lists itself when the holder's view has none, the last
// known runners survive a failed read or an empty view, and data that could not be refreshed says since when and why.
import Foundation

extension Engine {
    static func runnerProblem(_ f: GitHubFailure) -> String {
        switch f {
        case .forbidden: return "no permission to list runners"
        case .notFound: return "GitHub found no runner list"
        case .rateLimited: return "GitHub quota used up"
        case .notLoggedIn: return "gh is not logged in"
        case .offline, .http, .malformed: return "GitHub could not be read"
        }
    }

    private func runnerOrgsSeen(now: Date) -> [String] { history.runnerOrgs(since: now.addingTimeInterval(-7 * 24 * 3600)) }

    func hasRunnerHistory(_ org: String, now: Date) -> Bool {
        runnerOrgsSeen(now: now).contains { $0.caseInsensitiveCompare(org) == .orderedSame }
    }

    func keepRunners(before: [ActionRunner], view v: EngineView, now: Date) {
        viewRunnerOrgs = Set(v.queue.runners.map(\.org))
        for org in viewRunnerOrgs {
            keptRunners[org] = nil; runnerProblems[org] = nil; runnersReadAt[org] = v.queue.fetchedAt
            if mode == .follower { recordCounts(org: org, runners: v.queue.runners.filter { $0.org == org }, now: now) }
        }
        for (org, runners) in Dictionary(grouping: before, by: \.org) where !viewRunnerOrgs.contains(org) && keptRunners[org] == nil { keptRunners[org] = runners }
        overlayKeptRunners()
        if !keptRunners.isEmpty { refreshRunnerHistories(now: now) }
    }

    private func overlayKeptRunners() {
        for (org, runners) in keptRunners.sorted(by: { $0.key < $1.key }) where !viewRunnerOrgs.contains(org) {
            queue.runners.removeAll { $0.org == org }
            queue.runners += runners
            queue.runnerOrgsDenied.removeAll { $0 == org }
            knownArchs[org, default: []].formUnion(runners.map(\.arch))
        }
    }

    /// Follower only: asks GitHub for the runner lists the holder's view does not carry, each organization at most every 30 s.
    /// True when something changed and the board should be written again.
    @discardableResult
    public func readRunnersAsFollower(now: Date = Date()) -> Bool {
        guard mode == .follower, (client.rateFraction ?? 1) > 0.10 else { return false }
        let seen = runnerOrgsSeen(now: now)
        let owners = Set((appliedWaitState?.runs ?? []).compactMap { RepoRef(slug: $0.repo)?.owner })
        let due = owners.union(knownArchs.keys).union(seen).subtracting(prefs.hiddenRunnerOrgs).subtracting(viewRunnerOrgs)
            .filter { org in !runnerOrgsGone.contains(org) && (followerRunnersAskedAt[org].map { now.timeIntervalSince($0) >= Self.runnersEvery - 2 } ?? true) }
            .sorted()
        guard !due.isEmpty else { return false }
        for org in due {
            followerRunnersAskedAt[org] = now
            switch attempt({ try ActionsFetcher.runners(client: self.client, org: org) }) {
            case .success(let found):
                keptRunners[org] = found; runnersReadAt[org] = now; runnerProblems[org] = nil
                recordCounts(org: org, runners: found, now: now)
            case .failure(let f):
                if f == .notFound, !hasRunnerHistory(org, now: now) { runnerOrgsGone.insert(org) } else { runnerProblems[org] = Self.runnerProblem(f) }
            }
        }
        overlayKeptRunners()
        refreshRunnerHistories(now: now)
        return true
    }

    /// The queue the board is drawn from: an organization that could not be read shows its last answer.
    var queueForBoard: QueueSnapshot {
        var q = queue
        for (org, runners) in keptRunners where runnerProblems[org] != nil && !q.runners.contains(where: { $0.org == org }) { q.runners += runners }
        return q
    }

    func markStaleRunners(_ rows: [RunnerGroupRow]) -> [RunnerGroupRow] {
        let problems = runnerProblems.filter { !prefs.hiddenRunnerOrgs.contains($0.key) }
        guard !problems.isEmpty else { return rows }
        var out = rows.map { row -> RunnerGroupRow in
            var r = row
            if let p = problems[row.org] { r.problem = p; r.asOf = runnersReadAt[row.org] }
            return r
        }
        let shown = Set(rows.map(\.org))
        for (org, problem) in problems.sorted(by: { $0.key < $1.key }) where !shown.contains(org) {
            var row = RunnerGroupRow(id: "stale|\(org)", name: org, busy: 0, total: 0, queued: 0, oldestWait: 0, text: problem, tone: .neutral,
                                     running: [], queue: [], queueMore: 0, others: [], inferred: false, org: org)
            row.problem = problem; row.asOf = runnersReadAt[org]
            out.append(row)
        }
        return out
    }
}
