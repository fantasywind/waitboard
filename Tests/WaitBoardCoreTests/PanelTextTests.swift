import XCTest
@testable import WaitBoardCore

final class PanelTextTests: LocalizedTestCase {
    func testDropReasonConflict() {
        XCTAssertEqual(TrainNote.dropReason("🚂 移出：與 (#130 #131) 衝突：\nsome detail"), "與 #130 #131 衝突")
        XCTAssertEqual(TrainNote.dropReason("🚂 移出：（#130 #132 #133 #134 #135）衝突"),
                       "與 #130 #132 #133 #134 #135 衝突")
    }

    func testDropReasonTrainFailure() {
        XCTAssertEqual(TrainNote.dropReason("🚂 移出：列車 #121 的 test 失敗：details"),
                       "列車 #121 的 test 失敗")
        XCTAssertEqual(TrainNote.dropReason("🚂 列車 #120 的 lint 失敗"), "列車 #120 的 lint 失敗")
    }

    func testDropReasonFallback() {
        XCTAssertEqual(TrainNote.dropReason("🚂 移出：base 不是 main。x"), "base 不是 main")
        XCTAssertEqual(TrainNote.dropReason("🚂 已被移出"), "已被移出")
        XCTAssertEqual(TrainNote.dropReason("🚂 移出：與 main 衝突"), "與 main 衝突")
    }

    func testDropReasonEnglishFormat() {
        XCTAssertEqual(TrainNote.dropReason("🚂 Merge train removed this PR: Conflicts with main or train members (#130 #131):\n\n```\nfile\n```"), "與 #130 #131 衝突")
        XCTAssertEqual(TrainNote.dropReason("🚂 Merge train removed this PR: Conflicts with main or train members (none):"), "與 main 衝突")
        XCTAssertEqual(TrainNote.dropReason("🚂 Merge train removed this PR: Train #121 CI failed (test, lint); this was the only member on the train."),
                       "列車 #121 的 test, lint 失敗")
        XCTAssertEqual(TrainNote.dropReason("🚂 Merge train removed this PR: Base is `develop`, not `main` (for stacked PRs, retarget)"), "base 不是 main")
    }

    func testDropReasonEnglishFallback() {
        XCTAssertEqual(TrainNote.dropReason("🚂 Merge train removed this PR: Something odd happened. More detail"), "Something odd happened")
        XCTAssertEqual(TrainNote.dropReason("🚂 Removed by hand"), "Removed by hand")
    }

    func testRemovalAndBoardedWording() {
        XCTAssertTrue(TrainNote.isRemoval("🚂 移出：x"))
        XCTAssertTrue(TrainNote.isRemoval("🚂 Merge train removed this PR: x"))
        XCTAssertFalse(TrainNote.isRemoval("🚂 Boarded merge train #120 (https://github.com/o/r/pull/120). When CI is green"))
        XCTAssertEqual(TrainNote.boardedText("🚂 Boarded merge train #120 (https://github.com/o/r/pull/120). When CI is green"), "列車 #120")
        XCTAssertEqual(TrainNote.boardedText("🚂 搭上列車 #120"), "列車 #120")
        XCTAssertEqual(TrainNote.boardedText("🚂 已上車。其餘"), "已上車")
    }

    func testWaitingTextOmitsRepoName() {
        let a = makeSession("a", name: "Widget"), b = makeSession("b", name: "Other"), c = makeSession("c", name: "Third"), d = makeSession("d", name: "Fourth")
        XCTAssertEqual(BoardBuilder.waitingText([a], repoName: "Widget", ended: false), "")
        XCTAssertEqual(BoardBuilder.waitingText([a, b], repoName: "widget", ended: false), "相關 session：Other")
        XCTAssertEqual(BoardBuilder.waitingText([a, b, c, d], repoName: "Widget", ended: false), "相關 session：Other、Third、另 1 個")
        XCTAssertEqual(BoardBuilder.waitingText([a], repoName: "Widget", ended: true), "相關 session 已結束")
        XCTAssertEqual(BoardBuilder.waitingText([], repoName: "Widget", ended: false), "沒有對應的 session")
    }

    func testSegmentOrder() {
        XCTAssertEqual([CheckStatus.queue, .run, .fail, .pass, .pass].sorted { BoardBuilder.segmentRank($0) < BoardBuilder.segmentRank($1) },
                       [.pass, .pass, .fail, .run, .queue])
    }

    func testRunnerOrgText() {
        func group(_ arch: String, busy: Int, total: Int, queued: Set<Int>, oldest: TimeInterval) -> RunnerGroupRow {
            RunnerGroupRow(id: arch, name: "O · \(arch)", busy: busy, total: total, queued: queued.count, oldestWait: oldest, text: "", tone: .neutral,
                           running: [], queue: [], queueMore: 0, others: [], inferred: true, org: "O", arch: arch, queuedJobIDs: queued)
        }
        let groups = [group("ARM64", busy: 0, total: 2, queued: [1, 2], oldest: 600), group("x64", busy: 2, total: 2, queued: [1, 2, 3], oldest: 1140)]
        XCTAssertEqual(RunnerSummary.orgText(groups), "x64 2/2 忙碌 · ARM64 0/2 · 排隊 3 個 · 最久 19 分")
        XCTAssertEqual(RunnerSummary.orgText([group("x64", busy: 0, total: 5, queued: [], oldest: 0)]), "x64 0/5")
        XCTAssertEqual(RunnerSummary.orgText(groups + [group("其他", busy: 0, total: 1, queued: [], oldest: 0)]), "x64 2/2 忙碌 · ARM64 0/2 · 其他 0/1 · 排隊 3 個 · 最久 19 分")
    }

    func testStatusAndRelatedFormat() {
        XCTAssertEqual(Copy.status(["執行中", "", "1/4 完成"]), "執行中 · 1/4 完成")
        XCTAssertEqual(Copy.related(["A", "B", "A"]), "相關 session：A、B")
        XCTAssertEqual(Copy.related(["A", "B", "C", "D"]), "相關 session：A、B、另 2 個")
        XCTAssertEqual(Copy.related([]), "")
        XCTAssertEqual(CheckStatus.allLabels, ["通過", "失敗", "執行中", "排隊", "已取消"])
    }

    func testTrainStatus() {
        let out = TrainRow(id: "t", title: "R #1", posText: Copy.trainRemoved, text: "與 #2 #3 衝突", tone: .warn, url: nil)
        XCTAssertEqual(out.statusText, "已移出 · 與 #2 #3 衝突")
        XCTAssertTrue(out.isOut)
        XCTAssertEqual(TrainRow(id: "t", title: "R #1", posText: Copy.trainRemoved, text: "已移出", tone: .warn, url: nil).statusText, "已移出")
    }

    func testQueueBadgeOnlyPastTheThreshold() {
        func group(_ arch: String, queued: Set<Int>, oldest: TimeInterval) -> RunnerGroupRow {
            RunnerGroupRow(id: arch, name: "O · \(arch)", busy: 1, total: 1, queued: queued.count, oldestWait: oldest, text: "", tone: .neutral,
                           running: [], queue: [], queueMore: 0, others: [], inferred: true, org: "O", arch: arch, queuedJobIDs: queued)
        }
        XCTAssertNil(RunnerSummary.queueBadge([group("x64", queued: [], oldest: 0)]))
        XCTAssertNil(RunnerSummary.queueBadge([group("x64", queued: [1, 2], oldest: 9 * 60)]), "a short wait is not worth a mark")
        XCTAssertEqual(RunnerSummary.queueBadge([group("x64", queued: [1, 2, 3], oldest: 11 * 60), group("ARM64", queued: [1, 2], oldest: 11 * 60)]), "排隊 3",
                       "one job that fits two architectures is counted once")
    }

    func testBoardedTextReadsTrainNumberFromOlderCommentURL() {
        XCTAssertEqual(TrainNote.boardedText("🚂 已搭上合併列車 https://github.com/o/r/pull/121"), "列車 #121")
    }
}
