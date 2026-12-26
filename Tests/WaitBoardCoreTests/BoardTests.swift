import XCTest
@testable import WaitBoardCore

final class BoardTests: LocalizedTestCase {
    func build(_ i: BoardInput) -> BoardState { BoardBuilder.build(i) }

    func testPrefsDecodeKeepsOldValuesAndFillsNewKeys() {
        let old = #"{"includeFinishedSessions":true,"staleAskHours":12,"hiddenSessions":["x"],"handledAsks":["k"],"notifyNeedsYou":false,"historyDays":7}"#
        let p = Prefs.decodeTolerant(Data(old.utf8))
        XCTAssertEqual(p.historyDays, 7, "a stored value survives; keys of removed settings are ignored")
        XCTAssertEqual(p.activePollSeconds, 15, "a key missing from the stored prefs gets today's default")
    }

    func testFinishedSessionsLeaveAfterADay() {
        let old = makeSession("a", phase: .done, finished: t0.addingTimeInterval(-25 * 3600))
        let recent = makeSession("b", phase: .done, finished: t0.addingTimeInterval(-23 * 3600))
        let fresh = makeSession("c", phase: .done, finished: t0.addingTimeInterval(-3600))
        XCTAssertEqual(BoardBuilder.trackedSessions([old, recent, fresh], now: t0, prefs: Prefs()).map(\.id), ["b", "c"])
    }

    func testCIRowsOrderedFailQueueRun() {
        let s = makeSession(prs: [1, 2, 3])
        let snaps = [
            snapshot(pr: 1, checks: [check("build", .pass, start: -600, end: -400), check("test", .run, start: -300)]),
            snapshot(pr: 2, checks: [check("a", .fail, start: -900, end: -700), check("b", .run, start: -300)]),
            snapshot(pr: 3, checks: [check("a", .pass, start: -900, end: -700), check("b", .queue)]),
        ]
        let board = build(input(sessions: [s], snaps: snaps))
        XCTAssertEqual(board.ci.map(\.tone), [.fail, .queue, .run])
        XCTAssertEqual(board.ci[0].statusText, "失敗 · a · 另 1 項未完成")
        XCTAssertEqual(board.ci[0].rowStatus, "失敗 · a")
        XCTAssertEqual(board.ci[1].rowStatus, "排隊")
        XCTAssertEqual(board.ci[2].rowStatus, "執行中 · 1/2 通過")
        XCTAssertEqual(board.ci[2].title, "Widget · #1")
        XCTAssertEqual(board.ci[2].statusText.hasPrefix("執行中 · 1/2 通過"), true)
        XCTAssertEqual(board.ci[0].segments, [.fail, .run])
        XCTAssertEqual(board.ci[0].sessionText, "相關 session：Widget work")
    }

    func testPassedRowsAreHiddenButReported() {
        let s = makeSession(prs: [1])
        let board = build(input(sessions: [s], snaps: [snapshot(pr: 1, checks: [check("t", .pass, start: -100, end: -10)])]))
        XCTAssertTrue(board.ci.isEmpty)
        XCTAssertEqual(board.results.first?.outcome, .passed)
        XCTAssertEqual(board.menu, .idle)
    }

    func testOldFailureDisappears() {
        let s = makeSession(prs: [1])
        let snap = snapshot(pr: 1, checks: [check("t", .fail, start: -9 * 3600, end: -8 * 3600)])
        XCTAssertTrue(build(input(sessions: [s], snaps: [snap])).ci.isEmpty)
    }

    func testSnapshotWithoutSessionIsIgnored() {
        let board = build(input(sessions: [makeSession(prs: [])], snaps: [snapshot(pr: 9, checks: [check("t", .run, start: -10)])]))
        XCTAssertTrue(board.ci.isEmpty)
    }

    func testFailureAlertUntilSeen() {
        let s = makeSession(prs: [1])
        let snap = snapshot(pr: 1, checks: [check("t", .fail, start: -100, end: -50)])
        var i = input(sessions: [s], snaps: [snap])
        let b1 = build(i)
        XCTAssertEqual(b1.menu, MenuStatus(unseenFailure: true))
        i.seenFailures = Set(b1.failureKeys)
        XCTAssertFalse(build(i).menu.unseenFailure, "opening the panel clears the red mark")
        XCTAssertEqual(build(i).menu, .idle)
        XCTAssertEqual(build(i).failedCount, 1, "the row itself stays")
    }

    func testMenuStatusCountsRunningAndQueued() {
        let s = makeSession(prs: [1, 2, 3])
        let run = snapshot(pr: 1, checks: [check("t", .run, start: -10)])
        let q1 = snapshot(pr: 2, checks: [check("t", .queue)])
        let q2 = snapshot(pr: 3, checks: [check("t", .queue)])
        XCTAssertEqual(build(input(sessions: [s], snaps: [run])).menu, MenuStatus(running: 1))
        XCTAssertEqual(build(input(sessions: [s], snaps: [run, q1, q2])).menu, MenuStatus(running: 1, queued: 2))
        XCTAssertEqual(build(input(sessions: [s], snaps: [q1])).menu, MenuStatus(queued: 1))
        XCTAssertEqual(build(input(sessions: [s])).menu, .idle)
        var off = input(sessions: [s]); off.githubFailure = .offline
        XCTAssertEqual(build(off).menu, MenuStatus(offline: true))
    }

    private func slots(_ r: Int, _ q: Int, _ e: Int, failure: Bool = false) -> [MenuCell] {
        (failure ? [.failure] : []) + Array(repeating: .running, count: r) + Array(repeating: .queued, count: q) + Array(repeating: .empty, count: e)
    }

    func testMenuStatusKeepsCountsAlongsideAnUnseenFailure() {
        let m = MenuStatus(running: 3, queued: 2, unseenFailure: true)
        XCTAssertEqual(m.cells, slots(3, 2, 6, failure: true))
        XCTAssertTrue(m.unseenFailure)
        XCTAssertTrue(MenuStatus(unseenFailure: true, offline: true).isIdle)
    }

    func testMenuCellsAlwaysFillTwelveSlots() {
        XCTAssertEqual(MenuStatus.slotCount, 12)
        XCTAssertEqual(MenuStatus.idle.cells, slots(0, 0, 12))
        XCTAssertEqual(MenuStatus(running: 3, queued: 2).cells, slots(3, 2, 7))
        XCTAssertEqual(MenuStatus(running: 5, queued: 3).cells, slots(5, 3, 4))
        XCTAssertEqual(MenuStatus(running: 8, queued: 4).cells, slots(8, 4, 0))
        XCTAssertEqual(MenuStatus(offline: true).cells, slots(0, 0, 12), "offline changes opacity, not shape")
    }

    func testMenuCellsScaleProportionallyPastTwelve() {
        XCTAssertEqual(MenuStatus(running: 20, queued: 0).cells, slots(12, 0, 0))
        XCTAssertEqual(MenuStatus(running: 9, queued: 9).cells, slots(6, 6, 0))
        XCTAssertEqual(MenuStatus(running: 15, queued: 3).cells, slots(10, 2, 0))
        XCTAssertEqual(MenuStatus(running: 1, queued: 20).cells, slots(1, 11, 0), "running keeps a slot")
        XCTAssertEqual(MenuStatus(running: 20, queued: 1).cells, slots(11, 1, 0), "queued keeps a slot")
        XCTAssertEqual(MenuStatus(queued: 15).cells, slots(0, 12, 0))
    }

    func testMenuFailureTakesTheFirstSlot() {
        XCTAssertEqual(MenuStatus(unseenFailure: true).cells, slots(0, 0, 11, failure: true))
        XCTAssertEqual(MenuStatus(running: 2, unseenFailure: true).cells, slots(2, 0, 9, failure: true))
        XCTAssertEqual(MenuStatus(running: 12, unseenFailure: true).cells, slots(11, 0, 0, failure: true))
        XCTAssertEqual(MenuStatus(running: 4, queued: 4, unseenFailure: true).cells.count, 12)
    }

    func testQueueRowShowsPositionAndEstimate() {
        let s = makeSession(prs: [25])
        let snap = snapshot(pr: 25, sha: "sha25", checks: [check("gate/build", .pass, start: -3000, end: -2800), check("gate/test", .queue)])
        let jobs = (1...4).map { makeJob($0, created: -3000 + Double($0), sha: "other\($0)") } + [makeJob(25, created: -2900, sha: "sha25")]
        let runners = [makeRunner(1, name: "r1", busy: true), makeRunner(2, name: "r2", busy: true)]
        var i = input(sessions: [s], snaps: [snap], queue: QueueSnapshot(jobs: jobs, runners: runners, runnerOrgsDenied: [], fetchedAt: t0))
        i.medianJob = { _ in (540, 9) }
        let row = build(i).ci[0]
        XCTAssertTrue(row.statusText.contains("第 5 位"), row.statusText)
        XCTAssertTrue(row.statusText.contains("約 18 分後開始"), row.statusText)
        XCTAssertNotNil(row.etaText)
        // with too little history the position is shown but no number is invented
        i.medianJob = { _ in (540, 2) }
        XCTAssertEqual(build(i).ci[0].statusText, "排隊 · 1/2 通過 · 第 5 位")
        XCTAssertEqual(build(i).ci[0].rowStatus, "排隊 · 第 5 位")
    }

    func testRowCarriesTheRunnerWaitAndEtaNumbersForTheLiveCard() {
        // queued: the oldest queued job of the CI names the runner architecture and how long it has waited
        let s = makeSession(prs: [25])
        let queued = snapshot(pr: 25, sha: "sha25", checks: [check("gate/test", .queue)])
        let jobs = [makeJob(25, created: -300, sha: "sha25", labels: ["self-hosted", "ARM64"]), makeJob(26, created: -100, sha: "sha25")]
        let q = build(input(sessions: [s], snaps: [queued], queue: QueueSnapshot(jobs: jobs, runners: [], runnerOrgsDenied: [], fetchedAt: t0))).ci[0]
        XCTAssertEqual(q.runnerLabel, "ARM64"); XCTAssertEqual(q.waitedSeconds, 300)
        XCTAssertNil(q.etaSeconds)
        // running: the seconds left come from the median of the workflow's recent runs, and only with enough samples
        let running = snapshot(pr: 25, sha: "sha25", checks: [check("gate/test", .run, start: -600)])
        var i = input(sessions: [s], snaps: [running])
        i.medianRun = { _, _ in (900, 8) }
        let r = build(i).ci[0]
        XCTAssertEqual(r.etaSeconds, 300); XCTAssertNil(r.runnerLabel); XCTAssertNil(r.waitedSeconds)
        i.medianRun = { _, _ in (900, 2) }
        XCTAssertNil(build(i).ci[0].etaSeconds, "too little history: no number is invented")
    }

    func testTrainClassification() {
        let s = makeSession("a", name: "Release Helper", prs: [101, 102])
        var out = snapshot(pr: 101, checks: [], labels: ["merge-train", "train-failed"])
        out.comments = [TrainComment(body: "🚂 列車 #120 的 lint 失敗", at: t0, author: "train-bot")]
        var on = snapshot(pr: 102, checks: [], labels: ["merge-train"])
        on.comments = [TrainComment(body: "🚂 搭上列車 #120", at: t0, author: "train-bot")]
        let train = snapshot(pr: 120, checks: [check("a", .pass, start: -10, end: -5), check("b", .run, start: -5)])
        var i = input(sessions: [s], snaps: [out, on])
        i.trainSnapshots = [train]
        i.trains = TrainConfig.effective(discovered: [TrainConfig(repo: repoA.slug)], manual: [])
        let board = build(i)
        XCTAssertEqual(board.train.count, 2)
        XCTAssertEqual(board.trainRepo, repoA.slug)
        let failed = board.train.first { $0.title.hasSuffix("101") }
        XCTAssertEqual(failed?.posText, "已移出")
        XCTAssertTrue(failed?.text.contains("lint 失敗") ?? false)
        let ride = board.train.first { $0.title.hasSuffix("102") }
        XCTAssertEqual(ride?.posText, "已上車")
        XCTAssertTrue(ride?.text.contains("CI 執行中 1/2 通過") ?? false, ride?.text ?? "")
        XCTAssertEqual(board.ci.map(\.title), ["Widget · #120"], "members do not run their own CI; the train PR is one CI row")
        XCTAssertEqual(board.menu.running, 1)
    }

    func testTrainClassificationEnglishComments() {
        let s = makeSession("a", name: "Release Helper", prs: [101, 102])
        var out = snapshot(pr: 101, checks: [], labels: ["merge-train"])
        out.comments = [TrainComment(body: "🚂 Merge train removed this PR: Train #120 CI failed (lint); this was the only member on the train.", at: t0, author: "train-bot")]
        var on = snapshot(pr: 102, checks: [], labels: ["merge-train"])
        on.comments = [TrainComment(body: "🚂 Boarded merge train #120 (https://github.com/o/r/pull/120). When CI is green", at: t0, author: "train-bot")]
        let train = snapshot(pr: 120, checks: [check("a", .pass, start: -10, end: -5), check("b", .run, start: -5)])
        var i = input(sessions: [s], snaps: [out, on])
        i.trainSnapshots = [train]
        i.trains = TrainConfig.effective(discovered: [TrainConfig(repo: repoA.slug)], manual: [])
        let board = build(i)
        let failed = board.train.first { $0.title.hasSuffix("101") }
        XCTAssertEqual(failed?.posText, "已移出")
        XCTAssertEqual(failed?.text, "列車 #120 的 lint 失敗")
        let ride = board.train.first { $0.title.hasSuffix("102") }
        XCTAssertEqual(ride?.posText, "已上車")
        XCTAssertEqual(ride?.text, "列車 #120 · CI 執行中 1/2 通過")
    }

    func testMenuCountsOneTrainOnceForAllItsMembers() {
        let s = makeSession("a", name: "Release Helper", prs: [102, 103])
        let members = [102, 103].map { n -> CheckSnapshot in
            var m = snapshot(pr: n, checks: [], labels: ["merge-train"])
            m.comments = [TrainComment(body: "🚂 Boarded merge train #120 (https://github.com/o/r/pull/120).", at: t0, author: "train-bot")]
            return m
        }
        let train = snapshot(pr: 120, checks: [check("a", .run, start: -5)])
        var i = input(sessions: [s], snaps: members)
        i.trainSnapshots = [train]
        i.trains = TrainConfig.effective(discovered: [TrainConfig(repo: repoA.slug)], manual: [])
        XCTAssertEqual(build(i).menu.running, 1, "two members on train #120 share one CI run")
    }

    func testTrainLabelsOnlyCountInTrainRepos() {
        let repoB = RepoRef(owner: "Acme", name: "Gadget")
        let s = makeSession("a", prs: [1])
        var s2 = makeSession("b", prs: [2], repo: repoB); s2.name = "Gadget work"
        let a = snapshot(pr: 1, checks: [check("x", .run, start: -5)], labels: ["merge-train"])
        let b = snapshot(pr: 2, checks: [check("x", .run, start: -5)], labels: ["queue-me"], repo: repoB)
        var i = input(sessions: [s, s2], snaps: [a, b])
        i.trains = [:]
        var board = build(i)
        XCTAssertTrue(board.train.isEmpty, "a label alone does not make a train outside a train repo")
        XCTAssertEqual(board.ci.count, 2)
        i.trains = TrainConfig.effective(discovered: [TrainConfig(repo: repoA.slug)], manual: [TrainConfig(repo: repoB.slug, memberLabel: "queue-me")])
        board = build(i)
        XCTAssertEqual(Set(board.train.map(\.repo)), [repoA.slug, repoB.slug])
        XCTAssertTrue(board.ci.isEmpty)
        XCTAssertEqual(board.trainRepo, "Acme/Gadget、Acme/Widget")
    }

    func testBusyRunnerShowsItsJob() {
        let repoB = RepoRef(owner: "Acme", name: "Gadget")
        let runners = [makeRunner(1, name: "r1", busy: true), makeRunner(2, name: "r2", busy: true), makeRunner(3, name: "r3", busy: false), makeRunner(4, name: "r4", busy: true)]
        let jobs = [makeJob(1, created: 0, status: "in_progress", runner: "r1"),
                    makeJob(2, created: 10, status: "in_progress", runner: "r1", repo: repoB),   // newer job on the same runner wins
                    makeJob(3, created: 0, status: "in_progress", runner: "r4", repo: RepoRef(owner: "Other", name: "Elsewhere")),  // another organization's runner of the same name
                    makeJob(4, created: 0)]
        let members = build(input(sessions: [], queue: QueueSnapshot(jobs: jobs, runners: runners, runnerOrgsDenied: [], fetchedAt: t0))).runners[0].members
        let byName = Dictionary(uniqueKeysWithValues: members.map { ($0.name, $0) })
        XCTAssertEqual(byName["r1"]?.job, RunnerMemberJob(repo: repoB.name, name: "gate/test", startedAt: t0.addingTimeInterval(70)))
        XCTAssertTrue(byName["r2"]?.busy == true && byName["r2"]?.job == nil, "busy but its job is not watched")
        XCTAssertTrue(byName["r4"]?.busy == true && byName["r4"]?.job == nil)
        XCTAssertTrue(byName["r3"]?.busy == false && byName["r3"]?.job == nil)
    }

    func testHiddenRunnerOrgsAndArchs() {
        let runners = [makeRunner(1, name: "r1", busy: true), makeRunner(3, name: "arm", busy: false, labels: ["self-hosted", "ARM64"])]
        let q = QueueSnapshot(jobs: [], runners: runners, runnerOrgsDenied: [], fetchedAt: t0)
        let all = build(input(sessions: [], queue: q)).runners
        XCTAssertEqual(all.count, 2)
        let arm = all.first { $0.arch == "ARM64" }!
        var p = Prefs(); p.hiddenRunnerArchs = ["\(arm.org)|ARM64"]
        XCTAssertEqual(build(input(sessions: [], queue: q, prefs: p)).runners.map(\.arch), all.map(\.arch).filter { $0 != "ARM64" })
        p.hiddenRunnerArchs = ["\(arm.org)|aarch64"]
        XCTAssertEqual(build(input(sessions: [], queue: q, prefs: p)).runners.map(\.arch), all.map(\.arch).filter { $0 != "ARM64" }, "stored raw names still match")
        p.hiddenRunnerOrgs = [arm.org]
        XCTAssertTrue(build(input(sessions: [], queue: q, prefs: p)).runners.isEmpty)
    }

    func testRunnerGroupsAndFull() {
        let runners = [makeRunner(1, name: "r1", busy: true), makeRunner(2, name: "r2", busy: true),
                       makeRunner(3, name: "arm", busy: false, labels: ["self-hosted", "ARM64"])]
        let jobs = [makeJob(1, created: -7440, status: "in_progress", runner: "r1"), makeJob(2, created: -7440 + 1, status: "in_progress", runner: "r2"),
                    makeJob(3, created: -7440), makeJob(4, created: -3000)]
        let board = build(input(sessions: [], queue: QueueSnapshot(jobs: jobs, runners: runners, runnerOrgsDenied: [], fetchedAt: t0)))
        let x64 = board.runners.first { $0.name == "Acme · x64" }
        XCTAssertEqual(x64?.busy, 2)
        XCTAssertEqual(x64?.queued, 2)
        XCTAssertEqual(x64?.text, "x64 2/2 忙碌 · 排隊 2 個 · 最久 2 小時")
        XCTAssertEqual(x64?.running.count, 2)
        XCTAssertEqual(x64?.others.first?.left, "arm")
        XCTAssertEqual(board.runners.first { $0.name == "Acme · ARM64" }?.text, "ARM64 0/1")
        XCTAssertTrue(board.runnerFull)
    }

    func testQueueLineWhenRunnersUnreadable() {
        let jobs = [makeJob(3, created: -600)]
        let board = build(input(sessions: [], queue: QueueSnapshot(jobs: jobs, runners: [], runnerOrgsDenied: ["Acme"], fetchedAt: t0)))
        XCTAssertEqual(board.runners.first?.name, "Acme · 排隊")
        XCTAssertTrue(board.banners.isEmpty, "a refused runner list is not a banner")
        XCTAssertEqual(board.runners.first?.accessDenied, true)
        XCTAssertFalse(board.runners.first?.text.contains(L("runners unreadable")) ?? true)
        XCTAssertEqual(board.runners.first?.tone, .neutral)
    }

    func testRefusedOrgWithNothingQueuedStillGetsAMarkedRow() {
        let board = build(input(sessions: [], queue: QueueSnapshot(jobs: [], runners: [], runnerOrgsDenied: ["Acme"], fetchedAt: t0)))
        XCTAssertTrue(board.banners.isEmpty)
        XCTAssertEqual(board.runners.map(\.org), ["Acme"])
        XCTAssertEqual(board.runners.first?.accessDenied, true)
        XCTAssertEqual(board.runners.first?.text, L("No runner list access"))
        XCTAssertTrue(board.isCalm)
    }

    func testReadableOrgIsNotMarked() {
        let q = QueueSnapshot(jobs: [], runners: [makeRunner(1, name: "a", busy: false)], runnerOrgsDenied: ["Globex"], fetchedAt: t0)
        let board = build(input(sessions: [], queue: q))
        XCTAssertEqual(board.runners.first { $0.org == "Acme" }?.accessDenied, false)
        XCTAssertEqual(board.runners.first { $0.org == "Globex" }?.accessDenied, true)
    }

    func testDegradedStates() {
        var i = input(sessions: [makeSession("a", prs: [1])])
        i.githubFailure = .notLoggedIn
        let b = build(i)
        XCTAssertEqual(b.banners.first?.command, "gh auth login")

        i.githubFailure = .rateLimited(resetAt: t0.addingTimeInterval(600))
        XCTAssertEqual(build(i).banners.first?.kind, .rateLimited)

        var u = input(sessions: [makeSession("a")], snaps: [snapshot(pr: 7, checks: [check("t", .queue)])])
        u.formatUnreadable = true
        let ub = build(u)
        XCTAssertEqual(ub.ci.count, 1, "CI shows by repo without a session")
        XCTAssertEqual(ub.ci[0].sessionText, "沒有對應的 session")
        XCTAssertEqual(ub.banners.first?.kind, .sessionFormat)
    }

    func testStaleCIIsMarked() {
        var i = input(sessions: [makeSession(prs: [1])], snaps: [snapshot(pr: 1, checks: [check("t", .run, start: -10)])])
        i.githubFailure = .offline
        let row = build(i).ci[0]
        XCTAssertTrue(row.stale)
        XCTAssertTrue(row.statusText.hasSuffix(" 的資料"))
    }

    func testMarkedTargetsReflectedInRows() {
        var p = Prefs(); p.markedTargets = ["Acme/Widget#1"]
        let i = input(sessions: [makeSession(prs: [1])], snaps: [snapshot(pr: 1, checks: [check("t", .run, start: -10)])], prefs: p)
        XCTAssertTrue(build(i).ci[0].notifyOn)
    }

    func testBranchSnapshotDedupedAgainstPR() {
        let s = makeSession(prs: [1])
        let branch = CheckSnapshot(target: .branch(repoA, "feat-1"), prTitle: nil, prURL: nil, prOpen: true, isDraft: false, headRef: nil, labels: [],
                                   comments: [], sha: "abc1234def", headline: "", committedAt: t0, checks: [check("t", .run, start: -10)], fetchedAt: t0)
        let pr = snapshot(pr: 1, checks: [check("t", .run, start: -10)])
        XCTAssertEqual(build(input(sessions: [s], snaps: [pr, branch])).ci.count, 1)
    }

    func testPrefsQuietHours() {
        var p = Prefs(); p.quietStartMinute = 22 * 60; p.quietEndMinute = 7 * 60
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        func at(_ h: Int) -> Date { cal.date(from: DateComponents(timeZone: cal.timeZone, year: 2026, month: 1, day: 1, hour: h))! }
        XCTAssertTrue(p.inQuietHours(at(23), calendar: cal))
        XCTAssertTrue(p.inQuietHours(at(3), calendar: cal))
        XCTAssertFalse(p.inQuietHours(at(12), calendar: cal))
    }

    func testPrefsFromBeforeNotifySwitchesDefaultToOn() {
        let p = Prefs.decodeTolerant(Data(#"{"ciScope":"marked","hiddenSessions":["x"]}"#.utf8))
        XCTAssertEqual(p.ciScope, .marked)
        XCTAssertTrue(p.notifyCIFailed && p.notifyCIDone && p.notifyRunnerQueue)
    }
}
