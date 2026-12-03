import XCTest
@testable import WaitBoardCore

final class QueueTests: LocalizedTestCase {
    func testPositionByCreationTimeAndLabels() {
        let jobs = [makeJob(1, created: 0), makeJob(2, created: 60), makeJob(3, created: 30, labels: ["self-hosted", "macOS"]), makeJob(4, created: 120),
                    makeJob(5, created: -60, status: "in_progress", runner: "r1")]
        XCTAssertEqual(QueueEstimator.position(of: jobs[0], in: jobs), 1)
        XCTAssertEqual(QueueEstimator.position(of: jobs[3], in: jobs), 3, "the other label set and the running job do not count")
        XCTAssertEqual(QueueEstimator.position(of: jobs[2], in: jobs), 1)
        XCTAssertNil(QueueEstimator.position(of: jobs[4], in: jobs))
    }

    func testStartEstimateFormula() {
        // ceil(4 ahead / 2 runners) * 9 min = 18 min
        XCTAssertEqual(QueueEstimator.startEstimate(ahead: 4, runners: 2, medianJob: 540, samples: 8), 1080)
        XCTAssertEqual(QueueEstimator.startEstimate(ahead: 5, runners: 2, medianJob: 540, samples: 8), 1620, "ceil(5/2)=3 waves")
        XCTAssertEqual(QueueEstimator.startEstimate(ahead: 0, runners: 2, medianJob: 540, samples: 8), 540, "at least one wave")
    }

    func testNoGuessWithFewSamplesOrNoRunners() {
        XCTAssertNil(QueueEstimator.startEstimate(ahead: 4, runners: 2, medianJob: 540, samples: 4))
        XCTAssertNil(QueueEstimator.startEstimate(ahead: 4, runners: 0, medianJob: 540, samples: 9))
        XCTAssertNil(QueueEstimator.startEstimate(ahead: 4, runners: 2, medianJob: nil, samples: 9))
    }

    func testSmoothingKeepsNumberStable() {
        XCTAssertEqual(QueueEstimator.smoothed(previous: 600, new: 660), 600)
        XCTAssertEqual(QueueEstimator.smoothed(previous: 600, new: 780), 780)
        XCTAssertEqual(QueueEstimator.smoothed(previous: nil, new: 100), 100)
        XCTAssertNil(QueueEstimator.smoothed(previous: 100, new: nil))
    }

    func testFormatting() {
        XCTAssertEqual(Fmt.estimate(40 * 60), "約 40 分")
        XCTAssertEqual(Fmt.estimate(80 * 60), "約 1 小時")
        XCTAssertEqual(Fmt.duration(8), "8 秒")
        XCTAssertEqual(Fmt.duration(59 * 60 + 59), "59 分")
        XCTAssertEqual(Fmt.duration(3600), "1 小時")
        XCTAssertEqual(Fmt.duration(124 * 60), "2 小時")
        XCTAssertEqual(Fmt.duration(47 * 3600 + 59 * 60), "47 小時")
        XCTAssertEqual(Fmt.duration(48 * 3600), "2 天")
        XCTAssertEqual(Fmt.clock(11 * 60 + 35), "11 分 35 秒")
        XCTAssertEqual(Fmt.duration(2080 * 3600 + 33 * 60), "86 天")
        XCTAssertEqual(Fmt.clock(188), "3 分 08 秒")
    }

    func testRunnerAccepts() {
        let r = makeRunner(1, name: "r", busy: false)
        XCTAssertTrue(r.accepts(["self-hosted", "x64"]))
        XCTAssertFalse(r.accepts(["self-hosted", "macOS"]))
        XCTAssertEqual(r.arch, "x64")
    }

    func testRunnerArchNormalization() {
        for name in ["Linux x64", "linux-x64", "X64", "x64", "amd64", "AMD64", "x86_64", "X86_64", "x86-64", "linux_amd64"] {
            XCTAssertEqual(RunnerArch.normalize(name), "x64", name)
        }
        for name in ["ARM64", "arm64", "aarch64", "Linux ARM64", "macos-arm64", "AArch64"] {
            XCTAssertEqual(RunnerArch.normalize(name), "ARM64", name)
        }
        for name in ["", "Linux", "self-hosted", "windows-2022", "armv7", "x86", "i386", "Other"] {
            XCTAssertEqual(RunnerArch.normalize(name), "Other", name)
        }
        XCTAssertEqual(RunnerArch.of(labels: ["self-hosted", "Linux", "X64", "default"]), "x64")
        XCTAssertEqual(RunnerArch.of(labels: ["self-hosted", "ARM64", "macOS"]), "ARM64")
        XCTAssertEqual(RunnerArch.of(labels: ["self-hosted", "Linux x64"]), "x64")
        XCTAssertEqual(RunnerArch.of(labels: ["windows-2022", "globex-windows"]), "Other")
    }

    func testHiddenArchsAcceptStoredRawNames() {
        var p = Prefs(); p.hiddenRunnerArchs = ["Globex|Linux x64", "Globex|x64", "Globex|aarch64"]
        XCTAssertTrue(p.isRunnerArchHidden(org: "Globex", arch: "x64"))
        XCTAssertTrue(p.isRunnerArchHidden(org: "Globex", arch: "ARM64"))
        XCTAssertFalse(p.isRunnerArchHidden(org: "Other", arch: "x64"))
        p.setRunnerArch(org: "Globex", arch: "x64", shown: true)
        XCTAssertEqual(p.hiddenRunnerArchs, ["Globex|ARM64"])
        p.setRunnerArch(org: "Globex", arch: "x64", shown: false)
        XCTAssertEqual(p.hiddenRunnerArchs, ["Globex|ARM64", "Globex|x64"])
        let loaded = Prefs.decodeTolerant(Data(#"{"hiddenRunnerArchs":["Globex|Linux x64","Globex|x64"]}"#.utf8))
        XCTAssertEqual(loaded.hiddenRunnerArchs, ["Globex|x64"])
    }

    func testParsersAndVanished() throws {
        let runJSON = ["id": 9, "name": "Required gates", "run_number": 25, "html_url": "u", "head_sha": "abc", "head_branch": "b"] as [String: Any]
        let jobsJSON = try JSONSerialization.jsonObject(with: Data("""
        {"jobs":[{"id":1,"status":"queued","name":"gate/test","labels":["self-hosted","X64"],"created_at":"2026-12-02T10:00:00Z","runner_name":null},
                 {"id":2,"status":"completed","name":"done","labels":[],"created_at":"2026-12-02T10:00:00Z"}]}
        """.utf8))
        let jobs = ActionsParser.jobs(jobsJSON, repo: repoA, run: runJSON)
        XCTAssertEqual(jobs.count, 1, "completed jobs are dropped")
        XCTAssertEqual(jobs[0].runNumber, 25)
        XCTAssertTrue(jobs[0].isSelfHosted && jobs[0].isQueued)
        let runnersJSON = try JSONSerialization.jsonObject(with: Data(#"{"runners":[{"id":1,"name":"a","status":"online","busy":true,"labels":[{"name":"self-hosted"},{"name":"ARM64"}]}]}"#.utf8))
        let rs = ActionsParser.runners(runnersJSON, org: "Acme")
        XCTAssertEqual(rs.first?.arch, "ARM64")
        XCTAssertEqual(Reconcile.vanished(previous: [1, 2, 3], current: [2]), [1, 3])
    }

    func testHistoryMediansAndDedupe() {
        let h = History(path: ":memory:")
        let labels = ["self-hosted", "X64"]
        for (i, d) in [300.0, 600, 540, 480, 900, 60].enumerated() {
            h.recordJob(id: i, repo: "a/b", labels: labels, workflow: "w", queuedAt: t0, startedAt: t0, completedAt: t0.addingTimeInterval(d))
        }
        let m = h.medianJob(labels: ["X64", "self-hosted"], now: Date())
        XCTAssertEqual(m.samples, 6)
        XCTAssertEqual(m.median, 510, "label order does not matter; median of 60,300,480,540,600,900")
        XCTAssertEqual(h.medianJob(labels: ["macOS"]).samples, 0)
        for i in 0..<3 { h.recordRun(id: i, repo: "a/b", workflow: "w", duration: Double(600 + i * 60), success: true) }
        h.recordRun(id: 9, repo: "a/b", workflow: "w", duration: 9999, success: false)
        XCTAssertEqual(h.medianRun(repo: "a/b", workflow: "w").median, 660, "failed runs are ignored")
        XCTAssertFalse(h.wasNotified("k"))
        h.markNotified("k")
        XCTAssertTrue(h.wasNotified("k"))
        h.purge(olderThanDays: 0, now: Date().addingTimeInterval(10))
        XCTAssertFalse(h.wasNotified("k"))
    }

    func testClearAllDropsDurationsButKeepsDedupeKeys() {
        let h = History(path: ":memory:")
        h.recordJob(id: 1, repo: "a/b", labels: ["X64"], workflow: "w", queuedAt: t0, startedAt: t0, completedAt: t0.addingTimeInterval(60))
        h.recordRun(id: 1, repo: "a/b", workflow: "w", duration: 100, success: true)
        h.markNotified("k")
        h.clearAll()
        XCTAssertEqual(h.medianJob(labels: ["X64"], now: t0.addingTimeInterval(100)).samples, 0)
        XCTAssertEqual(h.medianRun(repo: "a/b", workflow: "w").samples, 0)
        XCTAssertTrue(h.wasNotified("k"), "clearing history must not re-announce old CI results")
    }
}
