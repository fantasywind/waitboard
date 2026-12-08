// Synthetic board for snapshots and tests of the views (names follow the design boards).
import Foundation

public enum Demo {
    static func checks(_ items: [(String, CheckStatus, String)]) -> [CheckRow] {
        items.map { CheckRow(name: $0.0, status: $0.1, timeText: $0.2, url: nil) }
    }

    public static let expandedID = "Acme/widget#25"

    private static func passed(_ n: Int, of total: Int) -> String { LF("%d/%d passed", n, total) }
    private static func sessions(_ names: [String]) -> String { Copy.related(names) }
    private static func line(_ left: String, _ seconds: TimeInterval) -> RunnerLine { RunnerLine(left: left, right: Fmt.duration(seconds)) }

    public static func board(now: Date = Date()) -> BoardState {
        var b = BoardState(updatedAt: now.addingTimeInterval(-8))
        let queuedFor: (TimeInterval) -> String = { LF("queue.wait", Fmt.duration($0)) }
        b.ci = [
            CIRow(id: "Acme/widget@main", sha: "deaebcc", title: "widget · main", subtitle: "feat: paginate the item list", elapsedText: Fmt.duration(2100),
                  statusText: Copy.status([Copy.failed, "Isolation", LF("%d not finished", 1)]), rowStatus: Copy.status([Copy.failed, "Isolation"]), tone: .fail,
                  segments: [.pass, .fail, .run], sessionText: sessions(["Docs Sweep"]),
                  checks: checks([("Isolation", .fail, Fmt.clock(700)), ("Quality", .run, LF("%@ so far", Fmt.duration(240))), ("build", .pass, Fmt.clock(372))]),
                  etaText: LF("Estimated from the median of this workflow's last %1$d successful runs (%2$@).", 20, Fmt.approx(540)), prURL: "https://github.com", runURL: "https://github.com",
                  stale: false, notifyOn: false, failureKey: "Acme/widget@main:deaebcc", elapsedSort: -2100),
            CIRow(id: expandedID, sha: "4f1c2e9", title: "widget · #25", subtitle: "refactor(web): tighten the admin console", elapsedText: Fmt.duration(3060),
                  statusText: Copy.status([Copy.queued, passed(1, of: 5), LF("#%d in queue", 5), LF("starts in %@", Fmt.estimate(2400))]),
                  rowStatus: Copy.status([Copy.queued, LF("#%d in queue", 5)]), tone: .queue, segments: [.pass, .queue, .queue, .queue, .queue],
                  sessionText: sessions(["Release Helper", "Docs Sweep", "Report Export", "Import Audit", "Theme Cleanup"]),
                  checks: checks([("gate/build", .pass, Fmt.clock(188)), ("gate/static", .queue, queuedFor(3060)), ("gate/test", .queue, queuedFor(3060)),
                                  ("gate/governance", .queue, queuedFor(3060)), ("gate/e2e", .queue, queuedFor(3060))]),
                  etaText: LF("%1$d jobs ahead ÷ %2$d usable runners × median job %3$@ (last 7 days, same runner labels) ≈ starts in %4$@.", 4, 2, Fmt.approx(540), Fmt.estimate(2400)),
                  prURL: "https://github.com", runURL: "https://github.com", stale: false, notifyOn: true, failureKey: nil, elapsedSort: -3060),
            CIRow(id: "Acme/widget#24", sha: "a1b2c3d", title: "widget · #24", subtitle: "fix(api): retry on 409", elapsedText: Fmt.duration(3900),
                  statusText: Copy.status([Copy.queued, LF("#%d in queue", 4)]), rowStatus: Copy.status([Copy.queued, LF("#%d in queue", 4)]), tone: .queue,
                  segments: [.queue, .queue, .queue], sessionText: sessions(["Release Helper"]),
                  checks: checks([("gate/static", .queue, queuedFor(3900)), ("gate/test", .queue, queuedFor(3900)), ("gate/governance", .queue, queuedFor(3900))]),
                  etaText: nil, prURL: "https://github.com", runURL: nil, stale: false, notifyOn: false, failureKey: nil, elapsedSort: -3900),
            CIRow(id: "Acme/pipeline#18", sha: "9e8d7c6", title: "pipeline · #18", subtitle: "feat: add a retry queue", elapsedText: Fmt.duration(540),
                  statusText: Copy.status([Copy.running, passed(3, of: 5), LF("done in %@", Fmt.estimate(360))]), rowStatus: Copy.status([Copy.running, passed(3, of: 5)]), tone: .run,
                  segments: [.pass, .pass, .pass, .run, .queue], sessionText: sessions(["Pipeline Tuning"]),
                  checks: checks([("lint", .pass, Fmt.clock(80)), ("unit", .pass, Fmt.clock(242)), ("typecheck", .pass, Fmt.clock(131)),
                                  ("integration", .run, LF("%@ so far", Fmt.duration(180))), ("e2e", .queue, "—")]),
                  etaText: LF("Estimated from the median of this workflow's last %1$d successful runs (%2$@).", 10, Fmt.approx(660)), prURL: "https://github.com", runURL: "https://github.com",
                  stale: false, notifyOn: false, failureKey: nil, elapsedSort: -540),
        ]
        b.train = [
            TrainRow(id: "t1", title: "widget · #101", posText: Copy.trainRemoved, text: LF("Train #%1$@: %2$@ failed", "120", "lint"), tone: .warn, url: nil, timeText: Fmt.duration(7200),
                     prTitle: "fix(api): handle empty pages",
                     note: "🚂 Merge train removed this PR: Train #120 CI failed (lint); this was the only member on the train.\n\nFix the failing checks on the PR branch, then re-add the label to board again.",
                     sessionNames: ["Release Helper"]),
            TrainRow(id: "t2", title: "widget · #102", posText: Copy.trainBoarded, text: Copy.status([LF("Train #%@", "120"), "CI \(Copy.running) " + passed(3, of: 5)]), tone: .run, url: nil, timeText: Fmt.duration(540),
                     prTitle: "feat(web): add CSV export", note: "🚂 Boarded merge train #120 (https://github.com/acme/widget/pull/120). When CI is green the PRs merge one by one.",
                     sessionNames: ["Report Export"]),
        ]
        b.trainRepo = "acme/widget"
        b.trainStatus = trainStatus(now: now)
        let acmeQueue = RunnerSummary.queueText(count: 7, oldest: 7440)
        b.runners = [
            RunnerGroupRow(id: "r1", name: "Acme · x64", busy: 2, total: 2, queued: 7, oldestWait: 7440, text: Copy.status([RunnerSummary.archText(busy: 2, total: 2, arch: "x64"), acmeQueue]), tone: .warn,
                           running: [RunnerLine(left: "acme-runner-1", right: "web-app · Quality · " + LF("%@ so far", Fmt.duration(240))),
                                     RunnerLine(left: "acme-runner-2", right: "api · gate/e2e · " + LF("%@ so far", Fmt.duration(420)))],
                           queue: [line("1  widget #19 · gate/static", 7200), line("2  widget #21 · gate/static", 3900), line("3  widget #22 · gate/test", 3700),
                                   line("4  widget #24 · gate/test", 3600), line("5  widget #25 · gate/static", 3060)], queueMore: 2,
                           others: [RunnerLine(left: "spare-linux", right: "ARM64 · " + L("Idle")), RunnerLine(left: "spare-macos", right: "macOS ARM64 · " + L("Idle"))], inferred: true, org: "Acme", arch: "x64",
                           members: [RunnerMember(name: "acme-runner-1", arch: "x64", status: L("Busy"), busy: true, job: RunnerMemberJob(repo: "web-app", name: "Quality", startedAt: now.addingTimeInterval(-240))),
                                     RunnerMember(name: "acme-runner-2", arch: "x64", status: L("Busy"), busy: true, job: RunnerMemberJob(repo: "api", name: "gate/e2e", startedAt: now.addingTimeInterval(-420))),
                                     RunnerMember(name: "acme-runner-3", arch: "x64", status: L("Busy"), busy: true),
                                     RunnerMember(name: "spare-linux", arch: "ARM64", status: L("Idle")), RunnerMember(name: "spare-macos", arch: "ARM64", status: L("Offline"))]),
            RunnerGroupRow(id: "r2", name: "Acme · ARM64", busy: 0, total: 1, queued: 0, oldestWait: 0, text: RunnerSummary.archText(busy: 0, total: 1, arch: "ARM64"), tone: .neutral,
                           running: [], queue: [], queueMore: 0, others: [], inferred: true, org: "Acme", arch: "ARM64"),
            RunnerGroupRow(id: "r3", name: "Globex · x64", busy: 0, total: 5, queued: 0, oldestWait: 0, text: RunnerSummary.archText(busy: 0, total: 5, arch: "x64"), tone: .neutral, running: [], queue: [], queueMore: 0, others: [], inferred: true, org: "Globex", arch: "x64",
                           members: (1...5).map { RunnerMember(name: "globex-\($0)", arch: "x64", status: $0 == 1 ? L("Busy") : L("Idle")) }),
        ]
        // an organization whose runner list GitHub refuses: the row says so and the capacity is guessed from the jobs seen
        b.runners.append(RunnerGroupRow(id: "denied|Initech", name: "Initech · \(L("No runner list access"))", busy: 0, total: 0, queued: 0, oldestWait: 0,
                                        text: L("No runner list access"), tone: .neutral, running: [], queue: [], queueMore: 0, others: [], inferred: false,
                                        org: "Initech", accessDenied: true))
        b.runnerFull = true
        b.runnerHistory = ["Acme": runnerHistory(org: "Acme", now: now, seed: 11, archs: [("x64", [(1440, 3), (1100, 4), (700, 3), (400, 4), (200, 2)], 0.13, 12), ("ARM64", [(1440, 1), (800, 2), (300, 1)], 0.05, 0)]),
                           "Globex": runnerHistory(org: "Globex", now: now, seed: 23, archs: [("x64", [(1440, 3), (900, 5)], 0.2, 0)]),
                           "Initech": estimatedHistory(org: "Initech", now: now)]
        b.menu = MenuStatus(running: 1, queued: 2, unseenFailure: true, offline: false)
        return b
    }

    /// The departure log of `acme/widget`: a busy week with every outcome, one train still out.
    public static func trainLog(now: Date) -> [TrainRun] {
        let people = ["alice", "bob", "carol", "dave", "erin"]
        let titles = ["feat(web): add CSV export", "fix(api): retry on 502", "chore: bump deps", "feat(ui): dark mode toggle", "fix(auth): token refresh", "perf(db): index orders",
                      "docs: update runbook", "feat(api): webhook signing", "fix(web): empty state", "refactor: split billing"]
        // (hours ago it left, minutes it ran, outcome, first PR number, riders)
        let plan: [(Double, Double, TrainOutcome, Int, Int)] = [
            (0.6, 0, .onTheRoad, 230, 3), (2.4, 21, .landed, 224, 2), (4.1, 14, .voided, 221, 3), (6.0, 33, .failed, 217, 2), (9.5, 18, .landed, 214, 1), (15, 26, .landed, 210, 3),
            (21, 12, .landed, 206, 2), (27, 40, .failed, 201, 4), (30, 19, .landed, 198, 2), (33, 22, .landed, 195, 1), (52, 17, .landed, 190, 3), (55, 9, .voided, 187, 2),
            (76, 25, .landed, 182, 2), (80, 31, .landed, 178, 3), (101, 16, .landed, 173, 1), (124, 28, .landed, 169, 2), (150, 20, .landed, 164, 3), (203, 24, .landed, 158, 2),
            (271, 18, .landed, 152, 1), (330, 35, .landed, 147, 2),
        ]
        return plan.enumerated().map { i, p in
            let start = now.addingTimeInterval(-p.0 * 3600)
            let numbers = (0..<p.4).map { p.3 + $0 * 2 }
            let removed: [Int] = p.2 == .failed ? [numbers[0]] : []
            let members = numbers.enumerated().map { j, n in
                TrainRunMember(number: n, title: titles[(i + j) % titles.count], author: people[(i * 2 + j) % people.count],
                               url: "https://github.com/acme/widget/pull/\(n)", merged: p.2 == .landed)
            }
            let reason: String? = p.2 == .failed ? "Train #\(i + 1) failed (lint); the next tick reassembles with the remaining members" : p.2 == .voided ? "Members #\(numbers[0]) changed while CI was running; the next tick reassembles." : nil
            return TrainRun(repo: "acme/widget", number: p.3 + 1, title: "train: " + numbers.map { "#\($0)" }.joined(separator: " "), url: "https://github.com/acme/widget/pull/\(p.3 + 1)",
                            startedAt: start, endedAt: p.2 == .onTheRoad ? nil : start.addingTimeInterval(p.1 * 60), outcome: p.2, members: members, removed: removed, reason: reason, resolved: true,
                            author: i % 3 == 2 ? "bob" : "alice")
        }
    }

    /// Three merge train repos: one running normally (CI 6/9, three PRs riding), one whose integrator stalled, one that cannot be read.
    public static func trainStatus(now: Date, prefs: Prefs = Prefs()) -> [TrainStatusRow] {
        func pr(_ n: Int, _ title: String, repo: String, ago: TimeInterval) -> TrainPassenger {
            TrainPassenger(number: n, title: title, url: "https://github.com/\(repo)/pull/\(n)", updatedAt: now.addingTimeInterval(-ago))
        }
        var running = TrainData(repo: "acme/widget", fetchedAt: now)
        running.driver = "train-bot"
        running.train = TrainPRInfo(number: 120, title: "train: #102 #125 #126", url: "https://github.com/acme/widget/pull/120", author: "train-bot", headSha: "9e8d7c6b5a",
                                    updatedAt: now.addingTimeInterval(-90), members: [102, 125, 126])
        running.ci = TrainCI(done: 6, total: 9, failed: 0)
        running.passengers = [pr(102, "feat(web): add CSV export", repo: "acme/widget", ago: 600), pr(125, "fix(api): handle empty pages", repo: "acme/widget", ago: 900),
                              pr(126, "chore: bump dependencies", repo: "acme/widget", ago: 1200)]
        running.removed = [pr(101, "refactor(web): split the table", repo: "acme/widget", ago: 7200)]
        running.lastRelease = now.addingTimeInterval(-3 * 3600); running.releaseIsDeploy = true
        running.lastComment = now.addingTimeInterval(-120)

        var stalled = TrainData(repo: "acme/gadget", fetchedAt: now)
        stalled.driver = "train-bot"
        stalled.passengers = [pr(41, "feat: export reports", repo: "acme/gadget", ago: 3300), pr(43, "fix: retry the upload", repo: "acme/gadget", ago: 3000)]
        stalled.lastRelease = now.addingTimeInterval(-26 * 3600); stalled.releaseIsDeploy = false
        stalled.lastComment = now.addingTimeInterval(-3200)

        var unreadable = TrainData(repo: "initech/portal", fetchedAt: now)
        unreadable.readable = false
        return TrainStatusBuilder.rows([running, stalled, unreadable], now: now, prefs: prefs)
    }

    /// A day of synthetic activity for the usage line and the Gantt chart: `caps` are (minutes ago, runners) steps, `rate` the chance of a new job each minute,
    /// `burst` a pile of jobs arriving 40 minutes ago. Two spans in the past have no runner readings, as if the app had been closed.
    public static func runnerHistory(org: String, now: Date, seed: UInt64, archs: [(arch: String, caps: [(Int, Int)], rate: Double, burst: Int)]) -> RunnerHistory {
        var state = seed &* 6364136223846793005 &+ 1442695040888963407
        func next() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 33) / Double(1 << 31) }
        let repos = ["web-app", "api", "mobile", "docs-site", "shared-ui", "infra", "scripts", "playground"]
        let weights = [28.0, 22, 14, 10, 8, 6, 7, 5]
        let flows = [("CI", "test"), ("CI", "build"), ("Lint", "eslint"), ("E2E", "playwright"), ("Deploy", "deploy"), ("Release", "publish")]
        let branches = ["main", "feat/login", "fix/cache", "dev", "release/1.4", "feat/search"]
        let blind: [ClosedRange<Int>] = [1080...1230, 336...378]
        func isBlind(_ ago: Int) -> Bool { blind.contains { $0.contains(ago) } }
        func at(_ ago: Int) -> Date { now.addingTimeInterval(-Double(ago) * 60) }
        var jobs: [GanttJob] = []
        var counts: [RunnerCountSample] = []
        var nextID = seed > 100 ? 90_000 : 80_000
        for def in archs {
            var running: [(end: Int, job: GanttJob)] = []
            var pending: [(arrived: Int, repo: String, flow: (String, String), branch: String)] = []
            func pick() -> (Int, String, (String, String), String) {
                var p = next() * weights.reduce(0, +), r = repos[0]
                for (i, w) in weights.enumerated() { if p < w { r = repos[i]; break }; p -= w }
                return (0, r, flows[Int(next() * Double(flows.count))], branches[Int(next() * Double(branches.count))])
            }
            let labels = ["self-hosted", "Linux", def.arch]
            for ago in stride(from: 1440, through: 1, by: -1) {
                let cap = def.caps.last { $0.0 >= ago }?.1 ?? def.caps[0].1
                var finished: [(end: Int, job: GanttJob)] = []
                running.removeAll { r in if ago > r.end { return false }; finished.append(r); return true }
                for f in finished where !isBlind(Int(at(0).timeIntervalSince(f.job.startedAt ?? now) / 60)) { jobs.append(f.job) }
                var n = next() < def.rate ? 1 : 0
                if next() < def.rate * 0.06 { n += 3 }
                if def.burst > 0 && ago == 40 { n += def.burst }
                for _ in 0..<n { let p = pick(); pending.append((ago, p.1, p.2, p.3)) }
                while running.count < cap, !pending.isEmpty {
                    let p = pending.removeFirst()
                    let dur = next() < 0.05 ? 40 + next() * 20 : 3 + pow(next(), 1.8) * 28
                    nextID += 1
                    let fail = next() < 0.09
                    let job = GanttJob(id: nextID, repo: "\(org)/\(p.repo)", labels: labels, workflow: p.flow.0, jobName: p.flow.1, branch: p.branch,
                                       runner: "\(org.lowercased())-\(def.arch.lowercased())-\(running.count + 1)", conclusion: fail ? "failure" : "success",
                                       queuedAt: at(p.arrived), startedAt: at(ago), completedAt: at(ago).addingTimeInterval(dur * 60))
                    running.append((ago - Int(dur.rounded(.up)), job))
                }
                if ago % 2 == 0, !isBlind(ago) { counts.append(RunnerCountSample(ts: at(ago), arch: def.arch, online: cap, busy: running.count)) }
            }
            for r in running {
                let j = r.job
                jobs.append(GanttJob(id: j.id, repo: j.repo, labels: j.labels, workflow: j.workflow, jobName: j.jobName, branch: j.branch, runner: j.runner,
                                     conclusion: nil, queuedAt: j.queuedAt, startedAt: j.startedAt, completedAt: nil))
            }
            for p in pending {
                nextID += 1
                jobs.append(GanttJob(id: nextID, repo: "\(org)/\(p.repo)", labels: labels, workflow: p.flow.0, jobName: p.flow.1, branch: p.branch, runner: "",
                                     conclusion: nil, queuedAt: at(p.arrived), startedAt: nil, completedAt: nil))
            }
        }
        counts.append(contentsOf: archs.map { RunnerCountSample(ts: now, arch: $0.arch, online: $0.caps.last?.1 ?? 0, busy: 0) })
        return RunnerHistory(org: org, jobs: jobs, counts: counts.sorted { $0.ts < $1.ts }, now: now)
    }

    /// The history of an organization whose runner list is refused: only jobs, no runner counts, capacity estimated.
    public static func estimatedHistory(org: String, now: Date) -> RunnerHistory {
        let h = runnerHistory(org: org, now: now, seed: 31, archs: [("x64", [(1440, 3), (700, 4)], 0.14, 0)])
        return RunnerHistory(org: org, jobs: h.jobs, counts: [], now: now, capacityEstimated: true)
    }

    public static func calm(now: Date = Date()) -> BoardState {
        var b = BoardState(updatedAt: now.addingTimeInterval(-3))
        return b
    }

    /// State: gh is not logged in, sessions still show.
    public static func loggedOut(now: Date = Date()) -> BoardState {
        var b = calm(now: now)
        b.ci = Array(board(now: now).ci.suffix(2))
        b.banners = [Banner(kind: .githubLogin, title: L("Can't read GitHub: gh is not logged in"),
                            text: L("Run the command below in a terminal to log in. WaitBoard reconnects on its own. Session status is not affected."), command: "gh auth login")]
        return b
    }

    /// State: quota exhausted, CI frozen and grey.
    public static func rateLimited(now: Date = Date()) -> BoardState {
        var b = board(now: now)
        b.train = []; b.runners = []
        b.banners = [Banner(kind: .rateLimited, title: LF("GitHub API quota used up, back at %@", "22:58"), text: LF("CI status is frozen at %@ and greyed out.", "22:31"), command: nil)]
        b.ci = b.ci.prefix(2).map { r in
            CIRow(id: r.id, sha: r.sha, title: r.title, subtitle: r.subtitle, elapsedText: r.elapsedText, statusText: r.statusText + " · " + LF("data as of %@", "22:31"), rowStatus: r.rowStatus + " · " + LF("data as of %@", "22:31"), tone: r.tone,
                  segments: r.segments, sessionText: r.sessionText, checks: r.checks, etaText: r.etaText, prURL: r.prURL,
                  runURL: r.runURL, stale: true, notifyOn: false, failureKey: nil, elapsedSort: r.elapsedSort)
        }
        b.menu = MenuStatus(running: 0, queued: 0, unseenFailure: false, offline: true)
        return b
    }

    /// State: session format unreadable, CI by repo.
    public static func unreadable(now: Date = Date()) -> BoardState {
        var b = board(now: now)
        b.train = []; b.runners = []
        b.banners = [Banner(kind: .sessionFormat, title: L("Can't read session status"),
                            text: LF("Claude Code %@ may have changed the format of ~/.claude/jobs. Session matching is paused; CI for watched repos is unaffected.", "2.2.0"), command: nil)]
        b.ci = Array(b.ci.suffix(2))
        return b
    }
}
