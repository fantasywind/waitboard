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
                  segments: [.pass, .fail, .run], sessionText: sessions(["Docs Sweep"]), sessionIDs: [],
                  checks: checks([("Isolation", .fail, Fmt.clock(700)), ("Quality", .run, LF("%@ so far", Fmt.duration(240))), ("build", .pass, Fmt.clock(372))]),
                  etaText: LF("Estimated from the median of this workflow's last %1$d successful runs (%2$@).", 20, Fmt.approx(540)), prURL: "https://github.com", runURL: "https://github.com",
                  stale: false, notifyOn: false, failureKey: "Acme/widget@main:deaebcc", elapsedSort: -2100),
            CIRow(id: expandedID, sha: "4f1c2e9", title: "widget · #25", subtitle: "refactor(web): tighten the admin console", elapsedText: Fmt.duration(3060),
                  statusText: Copy.status([Copy.queued, passed(1, of: 5), LF("#%d in queue", 5), LF("starts in %@", Fmt.estimate(2400))]),
                  rowStatus: Copy.status([Copy.queued, LF("#%d in queue", 5)]), tone: .queue, segments: [.pass, .queue, .queue, .queue, .queue],
                  sessionText: sessions(["Release Helper", "Docs Sweep", "Report Export", "Import Audit", "Theme Cleanup"]), sessionIDs: [],
                  checks: checks([("gate/build", .pass, Fmt.clock(188)), ("gate/static", .queue, queuedFor(3060)), ("gate/test", .queue, queuedFor(3060)),
                                  ("gate/governance", .queue, queuedFor(3060)), ("gate/e2e", .queue, queuedFor(3060))]),
                  etaText: LF("%1$d jobs ahead ÷ %2$d usable runners × median job %3$@ (last 7 days, same runner labels) ≈ starts in %4$@.", 4, 2, Fmt.approx(540), Fmt.estimate(2400)),
                  prURL: "https://github.com", runURL: "https://github.com", stale: false, notifyOn: true, failureKey: nil, elapsedSort: -3060),
            CIRow(id: "Acme/widget#24", sha: "a1b2c3d", title: "widget · #24", subtitle: "fix(api): retry on 409", elapsedText: Fmt.duration(3900),
                  statusText: Copy.status([Copy.queued, LF("#%d in queue", 4)]), rowStatus: Copy.status([Copy.queued, LF("#%d in queue", 4)]), tone: .queue,
                  segments: [.queue, .queue, .queue], sessionText: sessions(["Release Helper"]), sessionIDs: [],
                  checks: checks([("gate/static", .queue, queuedFor(3900)), ("gate/test", .queue, queuedFor(3900)), ("gate/governance", .queue, queuedFor(3900))]),
                  etaText: nil, prURL: "https://github.com", runURL: nil, stale: false, notifyOn: false, failureKey: nil, elapsedSort: -3900),
            CIRow(id: "Acme/pipeline#18", sha: "9e8d7c6", title: "pipeline · #18", subtitle: "feat: add a retry queue", elapsedText: Fmt.duration(540),
                  statusText: Copy.status([Copy.running, passed(3, of: 5), LF("done in %@", Fmt.estimate(360))]), rowStatus: Copy.status([Copy.running, passed(3, of: 5)]), tone: .run,
                  segments: [.pass, .pass, .pass, .run, .queue], sessionText: sessions(["Pipeline Tuning"]), sessionIDs: [],
                  checks: checks([("lint", .pass, Fmt.clock(80)), ("unit", .pass, Fmt.clock(242)), ("typecheck", .pass, Fmt.clock(131)),
                                  ("integration", .run, LF("%@ so far", Fmt.duration(180))), ("e2e", .queue, "—")]),
                  etaText: LF("Estimated from the median of this workflow's last %1$d successful runs (%2$@).", 10, Fmt.approx(660)), prURL: "https://github.com", runURL: "https://github.com",
                  stale: false, notifyOn: false, failureKey: nil, elapsedSort: -540),
        ]
        b.train = [
            TrainRow(id: "t1", title: "widget · #101", posText: Copy.trainRemoved, text: LF("Train #%1$@: %2$@ failed", "120", "lint"), tone: .warn, url: nil, timeText: Fmt.duration(7200),
                     prTitle: "fix(api): handle empty pages",
                     note: "🚂 Merge train removed this PR: Train #120 CI failed (lint); this was the only member on the train.\n\nFix the failing checks on the PR branch, then re-add the label to board again.",
                     sessionNames: ["Release Helper"], sessionIDs: []),
            TrainRow(id: "t2", title: "widget · #102", posText: Copy.trainBoarded, text: Copy.status([LF("Train #%@", "120"), "CI \(Copy.running) " + passed(3, of: 5)]), tone: .run, url: nil, timeText: Fmt.duration(540),
                     prTitle: "feat(web): add CSV export", note: "🚂 Boarded merge train #120 (https://github.com/acme/widget/pull/120). When CI is green the PRs merge one by one.",
                     sessionNames: ["Report Export"], sessionIDs: []),
        ]
        b.trainRepo = "acme/widget"
        let acmeQueue = RunnerSummary.queueText(count: 7, oldest: 7440)
        b.runners = [
            RunnerGroupRow(id: "r1", name: "Acme · x64", busy: 2, total: 2, queued: 7, oldestWait: 7440, text: Copy.status([RunnerSummary.archText(busy: 2, total: 2, arch: "x64"), acmeQueue]), tone: .warn,
                           running: [RunnerLine(left: "acme-runner-1", right: "widget · Quality · " + LF("%@ so far", Fmt.duration(240))),
                                     RunnerLine(left: "acme-runner-2", right: "widget · gate/e2e · " + LF("%@ so far", Fmt.duration(420)))],
                           queue: [line("1  widget #19 · gate/static", 7200), line("2  widget #21 · gate/static", 3900), line("3  widget #22 · gate/test", 3700),
                                   line("4  widget #24 · gate/test", 3600), line("5  widget #25 · gate/static", 3060)], queueMore: 2,
                           others: [RunnerLine(left: "spare-linux", right: "ARM64 · " + L("Idle")), RunnerLine(left: "spare-macos", right: "macOS ARM64 · " + L("Idle"))], inferred: true, org: "Acme", arch: "x64",
                           members: [RunnerMember(name: "acme-runner-1", arch: "x64", status: L("Busy")), RunnerMember(name: "acme-runner-2", arch: "x64", status: L("Busy")),
                                     RunnerMember(name: "spare-linux", arch: "ARM64", status: L("Idle")), RunnerMember(name: "spare-macos", arch: "ARM64", status: L("Offline"))]),
            RunnerGroupRow(id: "r2", name: "Acme · ARM64", busy: 0, total: 1, queued: 0, oldestWait: 0, text: RunnerSummary.archText(busy: 0, total: 1, arch: "ARM64"), tone: .neutral,
                           running: [], queue: [], queueMore: 0, others: [], inferred: true, org: "Acme", arch: "ARM64"),
            RunnerGroupRow(id: "r3", name: "Globex · x64", busy: 0, total: 5, queued: 0, oldestWait: 0, text: RunnerSummary.archText(busy: 0, total: 5, arch: "x64"), tone: .neutral, running: [], queue: [], queueMore: 0, others: [], inferred: true, org: "Globex", arch: "x64",
                           members: (1...5).map { RunnerMember(name: "globex-\($0)", arch: "x64", status: $0 == 1 ? L("Busy") : L("Idle")) }),
        ]
        b.runnerFull = true
        b.menu = MenuStatus(running: 1, queued: 2, unseenFailure: true, offline: false)
        return b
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
                  segments: r.segments, sessionText: r.sessionText, sessionIDs: r.sessionIDs, checks: r.checks, etaText: r.etaText, prURL: r.prURL,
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
