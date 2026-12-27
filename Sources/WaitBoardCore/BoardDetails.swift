// The details board-summary.json adds for `waitboard runners|status|history --json`. All of it is built from what the engine already holds
// (the last poll, the local history, the session files): no request.
import Foundation

extension Engine {
    static func jobURL(repo: String, runID: Int, jobID: Int) -> String? {
        runID > 0 ? "https://github.com/\(repo)/actions/runs/\(runID)/job/\(jobID)" : nil
    }

    func summaryRunners(_ rows: [RunnerGroupRow]) -> [BoardSummary.Runner] {
        let grouped = Set(rows.filter { !$0.arch.isEmpty }.map { "\($0.org)|\($0.arch)" })
        let first = Dictionary(rows.filter { !$0.arch.isEmpty }.map { ($0.org, $0.arch) }, uniquingKeysWith: { a, _ in a })
        return rows.map { row in
            let mine = row.arch.isEmpty ? [] : queue.runners.filter { r in
                guard r.org == row.org else { return false }
                if r.arch == row.arch { return true }
                return first[row.org] == row.arch && !grouped.contains("\(r.org)|\(r.arch)") && !prefs.isRunnerArchHidden(org: r.org, arch: r.arch)
            }
            let members = mine.sorted { $0.name < $1.name }.map { r -> BoardSummary.Member in
                let job = r.busy ? BoardBuilder.runningActionJob(of: r, in: queue.jobs) : nil
                return BoardSummary.Member(name: r.name, arch: r.arch, status: r.busy ? "busy" : (r.online ? "idle" : "offline"), busy: r.busy, job: job.map {
                    BoardSummary.MemberJob(repo: $0.repo.slug, name: $0.name, startedAt: $0.startedAt ?? $0.createdAt,
                                           url: Self.jobURL(repo: $0.repo.slug, runID: $0.runID, jobID: $0.id))
                })
            }
            var runner = BoardSummary.Runner(org: row.org, arch: row.arch, busy: row.busy, total: row.total, queued: row.queued, oldestWaitSeconds: row.oldestWait,
                                             accessDenied: row.accessDenied, members: members)
            runner.asOf = row.asOf; runner.problem = row.problem
            return runner
        }
    }

    /// An organization that cannot be read and has nothing in memory (after a restart) keeps what the last summary said.
    static func carryingRunners(_ now: [BoardSummary.Runner], from previous: BoardSummary?) -> [BoardSummary.Runner] {
        guard let previous else { return now }
        return now.flatMap { r -> [BoardSummary.Runner] in
            guard let problem = r.problem, r.total == 0, r.arch.isEmpty else { return [r] }
            let old = previous.runners.filter { $0.org == r.org && $0.total > 0 }.map { o -> BoardSummary.Runner in
                var kept = o
                kept.problem = problem; kept.asOf = o.asOf ?? previous.updatedAt
                return kept
            }
            return old.isEmpty ? [r] : old
        }
    }

    /// One entry per run of state.json: its related sessions, and for an unfinished run the queue position and the estimates the panel makes.
    func runFacts(now: Date) -> [BoardSummary.RunFacts] {
        let runs = waitState(now: now).runs
        guard !runs.isEmpty else { return [] }
        let sessions = load.formatUnreadable ? [] : BoardBuilder.trackedSessions(load.sessions, now: now, prefs: prefs)
        let contexts = contexts(for: sessions)
        var owners: [String: [Session]] = [:]
        for s in sessions {
            for pr in s.prRefs.suffix(5) { owners[CheckTarget.pr(pr.repo, pr.number).key.lowercased(), default: []].append(s) }
            if let c = contexts[s.id], let b = c.branch { owners[CheckTarget.branch(c.repo, b).key.lowercased(), default: []].append(s) }
        }
        let history = self.history
        let input = BoardInput(now: now, sessions: [], queue: queue, medianJob: { history.medianJob(labels: $0, now: now) })
        return runs.map { run in
            let slug = run.repo.lowercased()
            var keys: [String] = []
            if let repo = RepoRef(slug: run.repo) {
                if let n = run.pr { keys.append(CheckTarget.pr(repo, n).key) }
                if !run.branch.isEmpty { keys.append(CheckTarget.branch(repo, run.branch).key) }
            }
            keys += snapshots.values.filter { $0.sha == run.headSha && !run.headSha.isEmpty && $0.target.repo.slug.lowercased() == slug }.map(\.target.key).sorted()
            var seen = Set<String>()
            let related = keys.flatMap { owners[$0.lowercased()] ?? [] }.filter { seen.insert($0.id).inserted }
            var facts = BoardSummary.RunFacts(id: run.id, sessions: related.map { BoardSummary.SessionRef(id: $0.id, name: $0.name, ended: $0.phase == .done) })
            guard !run.isComplete else { return facts }
            let queued = queue.jobs.filter { $0.runID == run.id && $0.isQueued }
            let positions = queued.compactMap { job in QueueEstimator.position(of: job, in: queue.jobs).map { (job: job, position: $0) } }
            if let next = positions.min(by: { $0.position < $1.position }) {
                facts.queuePosition = next.position
                facts.estimatedStartAt = BoardBuilder.startEstimate(job: next.job, position: next.position, input: input).map { now.addingTimeInterval($0.start) }
            }
            if run.status == "in_progress", let created = run.createdAt {
                let m = history.medianRun(repo: run.repo, workflow: run.workflow)
                // the panel says nothing once less than a minute of the usual duration is left
                if m.samples >= 5, let med = m.median, med - now.timeIntervalSince(created) > 60 { facts.estimatedDoneAt = created.addingTimeInterval(med) }
            }
            return facts
        }
    }

    func prFacts() -> [BoardSummary.PRFacts] {
        let held = Array(snapshots.values) + Array(tracker.prSnapshots.values)
        var titles: [String: BoardSummary.PRFacts] = [:]
        for s in held {
            guard case .pr(let repo, let number) = s.target, let title = s.prTitle else { continue }
            titles[s.target.key.lowercased()] = BoardSummary.PRFacts(repo: repo.slug, number: number, title: title)
        }
        return titles.values.sorted { ($0.repo, $0.number) < ($1.repo, $1.number) }
    }

    /// Queued and running jobs on the organizations' own runners, as the Gantt chart draws them.
    func liveJobs() -> [BoardSummary.LiveJob] {
        queue.jobs.filter { $0.isSelfHosted && !($0.runnerName ?? "").hasPrefix("GitHub Actions") }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }.map {
            BoardSummary.LiveJob(id: $0.id, runID: $0.runID, repo: $0.repo.slug, name: $0.name, workflow: $0.workflow, branch: $0.headBranch, labels: $0.labels,
                                 runner: $0.runnerName, queuedAt: $0.createdAt, startedAt: $0.isQueued ? nil : ($0.startedAt ?? $0.createdAt))
        }
    }

    /// The latest train comment of each PR the board holds, on the train's PR lists.
    func noted(_ detail: TrainDetail) -> TrainDetail {
        let trusted = trustedTrainAuthors(detail.repo)
        func add(_ pr: TrainDetail.PR) -> TrainDetail.PR {
            let key = "\(detail.repo)#\(pr.number)".lowercased()
            let comment = snapshots.values.first { s in
                if case .pr(let repo, let n) = s.target { return "\(repo.slug)#\(n)".lowercased() == key }
                return false
            }.flatMap { BoardBuilder.latestTrainComment($0, trusted: trusted) }
            var out = pr
            out.note = comment?.body
            out.noteAt = comment?.at
            return out
        }
        var out = detail
        out.waitingPRs = detail.waitingPRs.map(add)
        out.removedPRs = detail.removedPRs.map(add)
        out.members = detail.members.map(add)
        return out
    }
}
