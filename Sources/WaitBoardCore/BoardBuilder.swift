// Turns sessions + GitHub data into the board: rows, runner groups and the menu bar status.
import Foundation

public struct BoardInput {
    public var now: Date
    public var sessions: [Session]
    public var formatUnreadable: Bool
    public var cliVersions: [String]
    public var contexts: [String: GitContext]
    public var snapshots: [CheckTarget: CheckSnapshot]
    public var trainSnapshots: [CheckSnapshot]
    public var queue: QueueSnapshot
    public var githubFailure: GitHubFailure?
    public var lastGitHubOK: Date?
    public var prefs: Prefs
    public var seenFailures: Set<String>
    public var medianJob: (_ labels: [String]) -> (median: Double?, samples: Int)
    public var medianRun: (_ repo: String, _ workflow: String) -> (median: Double?, samples: Int)
    /// Merge train config per repo (TrainConfig.id); nil: the hand-added repos in prefs
    public var trains: [String: TrainConfig]?
    /// What GitHub said about each merge train repo (see TrainFetcher)
    public var trainData: [TrainData]
    /// Known integrator accounts per repo (lowercased slug), from the departure log
    public var trainIntegrators: [String: Set<String>]
    /// Whose train comments count for a repo (see TrainLog.trustedAuthors)
    public func trustedTrainAuthors(_ repo: RepoRef) -> Set<String> {
        let slug = repo.slug.lowercased()
        let data = trainData.first { $0.id == slug }
        return TrainLog.trustedAuthors([data?.train?.author, data?.closedTrainAuthor], integrators: trainIntegrators[slug] ?? [])
    }
    public var trainConfigs: [String: TrainConfig] { trains ?? TrainConfig.effective(discovered: [], manual: prefs.trainRepos) }

    public init(now: Date, sessions: [Session], formatUnreadable: Bool = false, cliVersions: [String] = [],
                contexts: [String: GitContext] = [:], snapshots: [CheckTarget: CheckSnapshot] = [:],
                trainSnapshots: [CheckSnapshot] = [], queue: QueueSnapshot = .empty, githubFailure: GitHubFailure? = nil,
                lastGitHubOK: Date? = nil, prefs: Prefs = Prefs(), seenFailures: Set<String> = [],
                medianJob: @escaping ([String]) -> (median: Double?, samples: Int) = { _ in (nil, 0) },
                medianRun: @escaping (String, String) -> (median: Double?, samples: Int) = { _, _ in (nil, 0) },
                trains: [String: TrainConfig]? = nil, trainData: [TrainData] = [],
                trainIntegrators: [String: Set<String>] = [:]) {
        self.now = now; self.sessions = sessions; self.formatUnreadable = formatUnreadable; self.cliVersions = cliVersions
        self.contexts = contexts; self.snapshots = snapshots; self.trainSnapshots = trainSnapshots; self.queue = queue
        self.githubFailure = githubFailure; self.lastGitHubOK = lastGitHubOK; self.prefs = prefs
        self.seenFailures = seenFailures; self.medianJob = medianJob; self.medianRun = medianRun
        self.trains = trains; self.trainData = trainData; self.trainIntegrators = trainIntegrators
    }
}

public enum BoardBuilder {
    static let failureWindow: TimeInterval = 6 * 3600
    /// How long a finished session's PRs stay on the board: long enough to see overnight CI results
    static let finishedSessionWindow: TimeInterval = 24 * 3600

    /// Sessions whose CI should still be tracked: running ones, plus finished ones inside the window.
    public static func trackedSessions(_ sessions: [Session], now: Date, prefs: Prefs) -> [Session] {
        let window = finishedSessionWindow
        return sessions.filter { s in
            if s.phase != .done { return true }
            let end = s.lastTerminalAt ?? s.updatedAt ?? .distantPast
            return now.timeIntervalSince(end) < window
        }
    }

    public static func build(_ input: BoardInput) -> BoardState {
        let now = input.now, prefs = input.prefs
        var board = BoardState(updatedAt: input.lastGitHubOK ?? now)
        let tracked = trackedSessions(input.sessions, now: now, prefs: prefs)

        // 1. map each snapshot to the sessions that own it
        var owners: [String: [Session]] = [:]
        if !input.formatUnreadable {
            for s in tracked {
                for pr in s.prRefs.suffix(5) { owners[CheckTarget.pr(pr.repo, pr.number).key, default: []].append(s) }
                if let ctx = input.contexts[s.id], let b = ctx.branch { owners[CheckTarget.branch(ctx.repo, b).key, default: []].append(s) }
            }
        }
        let trains = input.trainConfigs
        let openPRs = input.snapshots.values.filter { if case .pr = $0.target { return $0.prOpen } else { return false } }
        func isTrain(_ s: CheckSnapshot) -> Bool {
            guard let c = trains[s.target.repo.slug.lowercased()] else { return false }
            return !c.labels.isDisjoint(with: s.labels)
        }
        func redundantBranch(_ s: CheckSnapshot) -> Bool {
            guard case .branch(let repo, let b) = s.target else { return false }
            return openPRs.contains { $0.target.repo == repo && ($0.sha == s.sha || $0.headRef == b) }
        }

        var ciRows: [CIRow] = []
        var results: [CIResult] = []
        let ordered = input.snapshots.values.sorted { $0.target.key < $1.target.key }
        for snap in ordered {
            guard !snap.checks.isEmpty, !isTrain(snap), snap.prOpen, !redundantBranch(snap) else { continue }
            let sessionList = owners[snap.target.key] ?? []
            if sessionList.isEmpty && !input.formatUnreadable { continue }
            let names = sessionList.map(\.name)
            let label = labelFor(snap)
            let result = makeResult(snap, sessions: sessionList, names: names, label: label)
            results.append(result)
            guard let row = makeCIRow(snap, sessions: sessionList, input: input, label: label) else { continue }
            ciRows.append(row)
        }
        // A merge train's own PR is a CI run too: one row per train, its sessions are those of the members riding it.
        for train in input.trainSnapshots.sorted(by: { $0.target.key < $1.target.key }) where !train.checks.isEmpty {
            guard case .pr(let repo, let number) = train.target else { continue }
            let riders = ordered.filter { snap in
                snap.prOpen && isTrain(snap) && snap.target.repo == repo
                    && (latestTrainComment(snap, trusted: input.trustedTrainAuthors(repo))?.body).flatMap(firstPRNumber) == number
            }
            let sessionList = riders.flatMap { owners[$0.target.key] ?? [] }
            guard let row = makeCIRow(train, sessions: sessionList, input: input, label: labelFor(train)) else { continue }
            ciRows.append(row)
        }
        let rank: [Tone: Int] = [.fail: 0, .queue: 1, .run: 2]
        board.ci = ciRows.sorted { (rank[$0.tone] ?? 3, $0.elapsedSort) < (rank[$1.tone] ?? 3, $1.elapsedSort) }
        board.results = results
        board.failureKeys = board.ci.compactMap(\.failureKey)

        // 2. merge train
        for snap in ordered where snap.prOpen && isTrain(snap) {
            guard let sessionList = owners[snap.target.key], !sessionList.isEmpty else { continue }
            board.train.append(makeTrainRow(snap, sessions: sessionList, input: input))
        }
        board.train.sort { $0.id < $1.id }
        let trainRepos = Set(board.train.map(\.repo)).sorted()
        board.trainRepo = trainRepos.isEmpty ? nil : trainRepos.joined(separator: "、")

        board.trainStatus = TrainStatusBuilder.rows(input.trainData, now: now, prefs: prefs)

        // 3. runners
        board.runners = runnerGroups(input)
        board.runnerFull = board.runners.contains { $0.total > 0 && $0.busy >= $0.total && $0.queued > 0 }

        // 4. degradation banners
        board.banners = banners(input)

        // 5. menu bar item
        let unseenFail = board.ci.contains { $0.tone == .fail && !$0.stale && !input.seenFailures.contains($0.failureKey ?? "") }
        board.menu = MenuStatus(
            // One dot per CI run = one per CI row; a merge train has its own row, shared by all its members.
            running: board.ci.filter { $0.tone == .run }.count,
            queued: board.ci.filter { $0.tone == .queue }.count,
            unseenFailure: unseenFail, offline: input.githubFailure != nil)

        return board
    }

    // MARK: - CI rows

    static func labelFor(_ s: CheckSnapshot) -> String {
        switch s.target {
        case .pr(let r, let n): return "\(r.name) #\(n)"
        case .branch(let r, let b): return "\(r.name) \(b)"
        }
    }

    static func makeResult(_ s: CheckSnapshot, sessions: [Session], names: [String], label: String) -> CIResult {
        let outcome: CIResult.Outcome
        if !s.failed.isEmpty { outcome = .failed }
        else if !s.unfinished.isEmpty { outcome = .pending }
        else if s.checks.allSatisfy({ $0.status == .pass }) { outcome = .passed }
        else { outcome = .other }
        let key = sessions.first?.name ?? s.target.repo.name
        return CIResult(key: s.target.key, sha: s.sha, outcome: outcome, failedNames: s.failed.map(\.name), checkCount: s.checks.count,
                        finishedAt: s.finishedAt, startedAt: s.startedAt, sessionKey: key, sessionNames: names, label: label,
                        prURL: s.prURL ?? commitURL(s), runURL: s.failed.first?.runURL ?? s.checks.compactMap(\.runURL).first)
    }

    static func commitURL(_ s: CheckSnapshot) -> String? {
        s.sha.isEmpty ? nil : "https://github.com/\(s.target.repo.slug)/commit/\(s.sha)"
    }

    static func makeCIRow(_ s: CheckSnapshot, sessions: [Session], input: BoardInput, label: String) -> CIRow? {
        let now = input.now
        let failed = s.failed, unfinished = s.unfinished
        let recentFail = !failed.isEmpty && now.timeIntervalSince(s.finishedAt ?? s.committedAt ?? s.fetchedAt) < failureWindow
        guard !unfinished.isEmpty || recentFail else { return nil }

        let queuedJobs = input.queue.jobs.filter { $0.repo == s.target.repo && $0.headSHA == s.sha && $0.isQueued }
        let tone: Tone = !failed.isEmpty ? .fail : (s.checks.contains { $0.status == .run } ? .run : .queue)
        let start = ([s.startedAt] + queuedJobs.map { Optional($0.createdAt) }).compactMap { $0 }.min() ?? s.committedAt ?? s.fetchedAt
        let passed = s.checks.filter { $0.status == .pass }.count

        var parts: [String] = []
        var rowParts: [String] = []
        var eta: String?
        var etaSeconds: TimeInterval?
        let positions = queuedJobs.compactMap { QueueEstimator.position(of: $0, in: input.queue.jobs) }
        switch tone {
        case .fail:
            parts = [Copy.failed, failed.count == 1 ? failed[0].name : LF("%1$@ and others (%2$d)", failed[0].name, failed.count)]
            rowParts = Array(parts.prefix(2))
            if !unfinished.isEmpty { parts.append(LF("%d not finished", unfinished.count)) }
        case .queue:
            parts = [Copy.queued]
            rowParts = [Copy.queued]
            if passed > 0 { parts.append(LF("%d/%d passed", passed, s.checks.count)) }
            if let p = positions.min(), let job = queuedJobs.first(where: { QueueEstimator.position(of: $0, in: input.queue.jobs) == p }) {
                parts.append(LF("#%d in queue", p))
                rowParts.append(LF("#%d in queue", p))
                let est = startEstimate(job: job, position: p, input: input)
                if let est { parts.append(LF("starts in %@", Fmt.estimate(est.start))); eta = est.explain }
            }
        default:
            parts = [Copy.running, LF("%d/%d passed", passed, s.checks.count)]
            rowParts = [Copy.running, LF("%d/%d passed", passed, s.checks.count)]
            if let wf = s.checks.first(where: { $0.status == .run })?.workflow ?? s.checks.compactMap(\.workflow).first {
                let m = input.medianRun(s.target.repo.slug, wf)
                if m.samples >= 5, let med = m.median {
                    let remain = med - now.timeIntervalSince(start)
                    if remain > 60 { parts.append(LF("done in %@", Fmt.estimate(remain))); etaSeconds = remain }
                    eta = LF("Estimated from the median of this workflow's last %1$d successful runs (%2$@).", m.samples, Fmt.approx(med))
                }
            }
        }

        let stale = input.githubFailure != nil
        if stale {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            parts.append(LF("data as of %@", f.string(from: s.fetchedAt)))
            rowParts.append(LF("data as of %@", f.string(from: s.fetchedAt)))
        }
        let status = Copy.status(parts)
        let ended = !sessions.isEmpty && sessions.allSatisfy { $0.phase == .done }
        let sessionText = waitingText(sessions, repoName: s.target.repo.name, ended: ended)

        let checks = s.checks.sorted { orderRank($0.status) < orderRank($1.status) }.map { c -> CheckRow in
            let t: String
            switch c.status {
            case .pass, .fail, .cancelled: t = c.duration.map(Fmt.clock) ?? "—"
            case .run: t = c.startedAt.map { LF("%@ so far", Fmt.duration(now.timeIntervalSince($0))) } ?? Copy.running
            case .queue: t = LF("queue.wait", Fmt.duration(now.timeIntervalSince(start)))
            }
            return CheckRow(name: c.name, status: c.status, timeText: t, url: c.url)
        }
        let title: String
        switch s.target {
        case .pr(let r, let n): title = "\(r.name) · #\(n)"
        case .branch(let r, let b): title = "\(r.name) · \(b)"
        }
        let oldestQueued = queuedJobs.min { $0.createdAt < $1.createdAt }
        let arch = oldestQueued.map { RunnerArch.of(labels: $0.labels) }
        var row = CIRow(
            id: s.target.key, sha: s.sha, title: title, subtitle: s.prTitle ?? s.headline, elapsedText: Fmt.duration(now.timeIntervalSince(start)), statusText: status, rowStatus: Copy.status(rowParts),
            tone: tone, segments: s.checks.map(\.status).sorted { segmentRank($0) < segmentRank($1) }, sessionText: sessionText, checks: checks,
            etaText: eta, prURL: s.prURL ?? commitURL(s),
            runURL: failed.first?.runURL ?? unfinished.compactMap(\.runURL).first ?? s.checks.compactMap(\.runURL).first,
            stale: stale, notifyOn: input.prefs.markedTargets.contains(s.target.key),
            failureKey: tone == .fail ? "\(s.target.key):\(s.sha)" : nil, elapsedSort: -now.timeIntervalSince(start))
        row.etaSeconds = etaSeconds
        row.runnerLabel = arch == RunnerArch.other ? nil : arch
        row.waitedSeconds = oldestQueued.map { max(0, now.timeIntervalSince($0.createdAt)) }
        return row
    }

    /// Progress bar order: passed, failed, running, queued.
    static func segmentRank(_ s: CheckStatus) -> Int {
        switch s { case .pass: return 0; case .fail: return 1; case .run: return 2; case .queue: return 3; case .cancelled: return 4 }
    }

    /// The sessions related to a row. A session named like the repo is left out (the title says it already); empty hides the line.
    static func waitingText(_ sessions: [Session], repoName: String, ended: Bool) -> String {
        if sessions.isEmpty { return L("No matching session") }
        let names = sessions.map(\.name).filter { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(repoName) != .orderedSame }
        if names.isEmpty { return ended ? L("Related sessions ended") : "" }
        return ended ? Copy.status([Copy.related(names), L("Ended")]) : Copy.related(names)
    }

    static func orderRank(_ s: CheckStatus) -> Int {
        switch s { case .fail: return 0; case .run: return 1; case .queue: return 2; case .pass: return 3; case .cancelled: return 4 }
    }

    /// Start estimate for a queued job from runners and history; `explain` is the "how it is computed" text.
    static func startEstimate(job: ActionJob, position: Int, input: BoardInput) -> (start: TimeInterval, explain: String)? {
        let usable = input.queue.runners.filter { $0.online && $0.org.lowercased() == job.repo.owner.lowercased() && $0.accepts(job.labels) }
        let hist = input.medianJob(job.labels)
        guard let start = QueueEstimator.startEstimate(ahead: position - 1, runners: usable.count, medianJob: hist.median, samples: hist.samples),
              let med = hist.median else { return nil }
        let explain = LF("%1$d jobs ahead ÷ %2$d usable runners × median job %3$@ (last 7 days, same runner labels) ≈ starts in %4$@.", position - 1, usable.count, Fmt.approx(med), Fmt.estimate(start))
        return (start, explain)
    }

    // MARK: - Train

    static func latestTrainComment(_ s: CheckSnapshot, trusted: Set<String>) -> TrainComment? {
        s.comments.last { TrainLog.isTrusted($0.author, trusted) && $0.body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("🚂") }
    }

    static func makeTrainRow(_ s: CheckSnapshot, sessions: [Session], input: BoardInput) -> TrainRow {
        guard case .pr(let repo, let number) = s.target else { fatalError("train rows come from PR snapshots") }
        let config = input.trainConfigs[repo.slug.lowercased()] ?? TrainConfig(repo: repo.slug)
        let failedLabel = config.failedLabel
        let names = sessions.map(\.name)
        let latest = latestTrainComment(s, trusted: input.trustedTrainAuthors(repo))
        let common = (prTitle: s.prTitle ?? s.headline, note: latest?.body ?? "")
        let since = latest?.at
        let timeText = since.map { Fmt.duration(max(0, input.now.timeIntervalSince($0))) } ?? ""
        let title = "\(repo.name) · #\(number)"
        let note = latest.map { String($0.body.split(separator: "\n").first ?? "").trimmingCharacters(in: .whitespaces) }
        let out = s.labels.contains(failedLabel) || (note.map(TrainNote.isRemoval) ?? false)
        if out {
            let text = note.map(TrainNote.dropReason).flatMap { $0.isEmpty ? nil : $0 } ?? ""
            return TrainRow(id: s.target.key, title: title, posText: Copy.trainRemoved, text: text, tone: .warn, url: s.prURL, timeText: timeText, repo: repo.slug,
                            prTitle: common.prTitle, note: common.note, sessionNames: names)
        }
        var parts = [note.map(TrainNote.boardedText) ?? ""]
        var tone: Tone = .run
        if let n = note, let num = firstPRNumber(n), let train = input.trainSnapshots.first(where: {
            if case .pr(_, let m) = $0.target { return m == num } else { return false }
        }) {
            let done = train.checks.filter { $0.status == .pass }.count
            if !train.failed.isEmpty { parts.append("CI \(Copy.failed)"); tone = .fail }
            else if train.unfinished.isEmpty && !train.checks.isEmpty { parts.append("CI \(Copy.passed)"); tone = .pass }
            else { parts.append("CI \(Copy.running) " + LF("%d/%d passed", done, train.checks.count)) }
        }
        return TrainRow(id: s.target.key, title: title, posText: Copy.trainBoarded, text: Copy.status(parts), tone: tone, url: s.prURL, timeText: timeText, repo: repo.slug,
                        prTitle: common.prTitle, note: common.note, sessionNames: names)
    }

    static func firstPRNumber(_ text: String) -> Int? {
        // "#104", or a PR URL ("…/pull/104") as older integrators wrote it.
        for pattern in ["#(\\d+)", "/pull/(\\d+)"] {
            if let re = try? NSRegularExpression(pattern: pattern),
               let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let r = Range(m.range(at: 1), in: text) { return Int(text[r]) }
        }
        return nil
    }

    // MARK: - Runners

    /// The job a busy runner is running: the newest started job of that organization reported on a runner of that name.
    static func runningJob(of runner: ActionRunner, in jobs: [ActionJob]) -> RunnerMemberJob? {
        runningActionJob(of: runner, in: jobs).map { RunnerMemberJob(repo: $0.repo.name, name: $0.name, startedAt: $0.startedAt ?? $0.createdAt) }
    }

    static func runningActionJob(of runner: ActionRunner, in jobs: [ActionJob]) -> ActionJob? {
        jobs.filter { !$0.isQueued && $0.runnerName == runner.name && $0.repo.owner.lowercased() == runner.org.lowercased() }
            .max { ($0.startedAt ?? $0.createdAt, $0.id) < ($1.startedAt ?? $1.createdAt, $1.id) }
    }

    static func runnerGroups(_ input: BoardInput) -> [RunnerGroupRow] {
        let now = input.now
        let q = input.queue
        var groups: [String: [ActionRunner]] = [:]
        for r in q.runners where r.online || r.busy { groups["\(r.org)|\(r.arch)", default: []].append(r) }
        var rows: [RunnerGroupRow] = []
        var claimed = Set<Int>()
        for key in groups.keys.sorted() {
            let members = groups[key]!
            let org = members[0].org
            let names = Set(members.map(\.name))
            let queued = q.jobs.filter { job in job.isQueued && job.isSelfHosted && job.repo.owner.lowercased() == org.lowercased() && members.contains { m in m.accepts(job.labels) } }
                .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            queued.forEach { claimed.insert($0.id) }
            let running = q.jobs.filter { !$0.isQueued && ($0.runnerName.map(names.contains) ?? false) }
            let busy = members.filter(\.busy).count
            let oldest = queued.map { now.timeIntervalSince($0.createdAt) }.max() ?? 0
            let text = Copy.status([RunnerSummary.archText(busy: busy, total: members.count, arch: members[0].arch),
                                    queued.isEmpty ? "" : RunnerSummary.queueText(count: queued.count, oldest: oldest)])
            let tone: Tone = (busy >= members.count && !queued.isEmpty) ? .warn : (busy > 0 ? .run : .neutral)
            let table = q.runners.filter { $0.org == org }.sorted { $0.name < $1.name }.map {
                RunnerMember(name: $0.name, arch: $0.arch, status: $0.busy ? L("Busy") : ($0.online ? L("Idle") : L("Offline")), busy: $0.busy,
                             job: $0.busy ? runningJob(of: $0, in: q.jobs) : nil)
            }
            let others = q.runners.filter { $0.org == org && !names.contains($0.name) }.map {
                RunnerLine(left: $0.name, right: "\(L($0.arch)) · " + ($0.busy ? L("Busy") : ($0.online ? L("Idle") : L("Offline"))))
            }
            rows.append(RunnerGroupRow(
                id: key, name: "\(org) · \(members[0].arch)", busy: busy, total: members.count, queued: queued.count, oldestWait: oldest,
                text: text, tone: tone,
                running: running.map { RunnerLine(left: $0.runnerName ?? "", right: "\($0.repo.name) · \($0.name) · " + LF("%@ so far", Fmt.duration(now.timeIntervalSince($0.startedAt ?? $0.createdAt)))) },
                queue: queued.prefix(5).enumerated().map { i, j in
                    RunnerLine(left: "\(i + 1)  \(j.repo.name) #\(j.runNumber) · \(j.name)", right: Fmt.duration(now.timeIntervalSince(j.createdAt)))
                },
                queueMore: max(0, queued.count - 5), others: others, inferred: true, org: org, arch: members[0].arch, members: table, queuedJobIDs: Set(queued.map(\.id))))
        }
        // queued self-hosted jobs of orgs whose runners we cannot read: show the line only
        let rest = q.jobs.filter { $0.isQueued && $0.isSelfHosted && !claimed.contains($0.id) }
        let denied = Set(q.runnerOrgsDenied.map { $0.lowercased() })
        for (org, jobs) in Dictionary(grouping: rest, by: { $0.repo.owner }).sorted(by: { $0.key < $1.key }) {
            let oldest = jobs.map { now.timeIntervalSince($0.createdAt) }.max() ?? 0
            let sorted = jobs.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            let refused = denied.contains(org.lowercased())
            // a refused runner list is a permission fact, not a problem with the queue: no warning tone and no "unreadable"
            rows.append(RunnerGroupRow(
                id: "queue|\(org)", name: "\(org) · \(Copy.queued)", busy: 0, total: 0, queued: jobs.count, oldestWait: oldest,
                text: refused ? RunnerSummary.queueText(count: jobs.count, oldest: oldest)
                              : Copy.status([RunnerSummary.queueText(count: jobs.count, oldest: oldest), L("runners unreadable")]),
                tone: refused ? .neutral : .warn, running: [],
                queue: sorted.prefix(5).enumerated().map { i, j in
                    RunnerLine(left: "\(i + 1)  \(j.repo.name) #\(j.runNumber) · \(j.name)", right: Fmt.duration(now.timeIntervalSince(j.createdAt)))
                }, queueMore: max(0, jobs.count - 5), others: [], inferred: true, org: org, queuedJobIDs: Set(jobs.map(\.id)), accessDenied: refused))
        }
        // a refused organization with nothing queued still gets its row, so the missing permission is visible where the runners would be
        let shown = Set(rows.map { $0.org.lowercased() })
        for org in q.runnerOrgsDenied.sorted() where !shown.contains(org.lowercased()) {
            rows.append(RunnerGroupRow(
                id: "denied|\(org)", name: "\(org) · \(L("No runner list access"))", busy: 0, total: 0, queued: 0, oldestWait: 0,
                text: L("No runner list access"), tone: .neutral, running: [], queue: [], queueMore: 0, others: [], inferred: false, org: org, accessDenied: true))
        }
        let hiddenOrgs = Set(input.prefs.hiddenRunnerOrgs)
        return rows.filter { !hiddenOrgs.contains($0.org) && !input.prefs.isRunnerArchHidden(org: $0.org, arch: $0.arch) }
    }

    // MARK: - Banners

    static func banners(_ input: BoardInput) -> [Banner] {
        var out: [Banner] = []
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        switch input.githubFailure {
        case .notLoggedIn?:
            out.append(Banner(kind: .githubLogin, title: L("Can't read GitHub: gh is not logged in"),
                              text: L("Run the command below in a terminal to log in. WaitBoard reconnects on its own. Session status is not affected."), command: "gh auth login"))
        case .rateLimited(let reset)?:
            let title = reset.map { LF("GitHub API quota used up, back at %@", f.string(from: $0)) } ?? L("GitHub API quota used up, back later")
            out.append(Banner(kind: .rateLimited, title: title,
                              text: LF("CI status is frozen at %@ and greyed out.", input.lastGitHubOK.map { f.string(from: $0) } ?? "—"), command: nil))
        case .some:
            out.append(Banner(kind: .offline, title: L("Can't reach GitHub"),
                              text: LF("CI status is frozen at %@ and greyed out; sessions are unaffected.", input.lastGitHubOK.map { f.string(from: $0) } ?? "—"), command: nil))
        case nil: break
        }
        if input.formatUnreadable {
            let text = input.cliVersions.last.map { LF("Claude Code %@ may have changed the format of ~/.claude/jobs. Session matching is paused; CI for watched repos is unaffected.", $0) }
                ?? L("The format of ~/.claude/jobs may have changed. Session matching is paused; CI for watched repos is unaffected.")
            out.append(Banner(kind: .sessionFormat, title: L("Can't read session status"), text: text, command: nil))
        }
        return out
    }
}
