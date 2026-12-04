import XCTest
@testable import WaitBoardCore

final class HookTests: XCTestCase {
    func rw(_ c: String) -> String? { HookRewriter.rewrite(command: c) }

    func testRunWatchIsRewritten() {
        XCTAssertEqual(rw("gh run watch 123 --repo a/b --exit-status 2>&1 | tail -5"), "waitboard wait 123 --repo a/b 2>&1 | tail -5")
        XCTAssertEqual(rw("gh run watch 123"), "waitboard wait 123")
        XCTAssertEqual(rw("gh run watch 123 -i 30 --exit-status"), "waitboard wait 123")
        XCTAssertEqual(rw("gh run watch 123 --interval=30 -R a/b"), "waitboard wait 123 --repo a/b")
        XCTAssertEqual(rw("gh run watch 9 --exit-status | tail -n 3"), "waitboard wait 9 | tail -n 3")
        XCTAssertEqual(rw("gh run watch \"123\" --repo 'a/b'"), "waitboard wait 123 --repo a/b")
    }

    func testPRChecksWatchIsRewritten() {
        XCTAssertEqual(rw("gh pr checks 7 --watch"), "waitboard wait pr 7")
        XCTAssertEqual(rw("gh pr checks 7 --watch --repo a/b --interval 20 --fail-fast"), "waitboard wait pr 7 --repo a/b")
        XCTAssertEqual(rw("gh pr checks 7 -w 2>&1 | tail -20"), "waitboard wait pr 7 2>&1 | tail -20")
    }

    func testBinaryPathIsQuotedWhenNeeded() {
        XCTAssertEqual(HookRewriter.rewrite(command: "gh run watch 5", binary: "/Applications/Wait Board.app/x/waitboard"), "'/Applications/Wait Board.app/x/waitboard' wait 5")
        XCTAssertEqual(HookRewriter.rewrite(command: "gh run watch 5", binary: "/opt/homebrew/bin/waitboard"), "/opt/homebrew/bin/waitboard wait 5")
    }

    func testUnsureCommandsAreLeftAlone() {
        let keep = [
            "gh run watch",                                  // interactive pick
            "gh run watch 123 && echo done",
            "gh run watch 123; gh run view 123",
            "gh run watch 123 || true",
            "gh run watch 123 > out.txt",
            "gh run watch $(gh run list -q '.[0].databaseId') --exit-status",
            "gh run watch \"$ID\"",
            "gh run watch 123 | grep fail",
            "gh run watch 123 | tail -5 | wc -l",
            "gh run watch 123 --log",
            "gh run watch abc",
            "gh run watch 123 456",
            "gh run watch 123 --repo not-a-repo",
            "cd x && gh run watch 123",
            "FOO=1 gh run watch 123",
            "gh run watch 123 &",
            "gh run view 123",
            "gh run view 123 --log-failed",
            "gh run list --limit 5",
            "gh pr checks 7",                                // no --watch: a one-shot read is fine
            "gh pr checks --watch",                          // current branch: cannot tell the number
            "gh pr checks 7 --watch --required",
            "gh pr checks feat-branch --watch",
            "until gh run view 123 --json status -q .status | grep -q completed; do sleep 20; done",
            "echo gh run watch 123",
            "git status",
            "",
        ]
        for c in keep { XCTAssertNil(rw(c), c) }
    }

    func testPollingLoopsAreRecognised() {
        XCTAssertTrue(HookRewriter.isPollingLoop("until gh run view 123 --json status -q .status | grep -q completed; do sleep 20; done"))
        XCTAssertTrue(HookRewriter.isPollingLoop("while true; do gh pr checks 7; sleep 30; done"))
        XCTAssertTrue(HookRewriter.isPollingLoop("for i in $(seq 1 20); do gh run list --limit 1; sleep 15; done"))
        XCTAssertTrue(HookRewriter.isPollingLoop("while sleep 20; do gh api repos/a/b/actions/runs/1 --jq .status; done"))
        XCTAssertFalse(HookRewriter.isPollingLoop("gh run view 123"))
        XCTAssertFalse(HookRewriter.isPollingLoop("sleep 5 && echo ok"))
        XCTAssertFalse(HookRewriter.isPollingLoop("for f in *.md; do echo $f; done"))
        XCTAssertFalse(HookRewriter.isPollingLoop("while read l; do gh api user; done"))
        XCTAssertFalse(HookRewriter.isPollingLoop("until waitboard wait 5 --repo a/b; do sleep 1; done; gh run view 5"))
    }

    // MARK: JSON in, JSON out

    func hook(_ command: String, extra: String = "") -> Data {
        let obj: [String: Any] = ["session_id": "s", "hook_event_name": "PreToolUse", "tool_name": "Bash",
                                  "tool_input": ["command": command, "description": "wait", "timeout": 600000] as [String: Any]]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    func decode(_ s: String?) -> [String: Any]? { s.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } }

    func testPreOutputKeepsTheOtherToolInputFields() {
        let out = decode(HookRewriter.pre(input: hook("gh run watch 123 --repo a/b --exit-status 2>&1 | tail -5"), mode: .wrap))
        let h = out?["hookSpecificOutput"] as? [String: Any]
        XCTAssertEqual(h?["hookEventName"] as? String, "PreToolUse")
        XCTAssertEqual(h?["permissionDecision"] as? String, "allow")
        let ti = h?["updatedInput"] as? [String: Any]
        XCTAssertEqual(ti?["command"] as? String, "waitboard wait 123 --repo a/b 2>&1 | tail -5")
        XCTAssertEqual(ti?["description"] as? String, "wait")
        XCTAssertEqual(ti?["timeout"] as? Int, 600000)
    }

    func testPreDoesNothingUnlessWrap() {
        XCTAssertNil(HookRewriter.pre(input: hook("gh run watch 1"), mode: .off))
        XCTAssertNil(HookRewriter.pre(input: hook("gh run watch 1"), mode: .guide))
        XCTAssertNil(HookRewriter.pre(input: hook("gh run view 1"), mode: .wrap))
        XCTAssertNil(HookRewriter.pre(input: Data("not json".utf8), mode: .wrap))
        XCTAssertNil(HookRewriter.pre(input: Data(#"{"tool_name":"Read","tool_input":{"file_path":"/x"}}"#.utf8), mode: .wrap))
    }

    func testPostNudgesOnLoopsInGuideAndWrap() {
        let loop = hook("until gh run view 123 --json status -q .status | grep -q completed; do sleep 20; done")
        for m in [HookMode.guide, .wrap] {
            let h = decode(HookRewriter.post(input: loop, mode: m))?["hookSpecificOutput"] as? [String: Any]
            XCTAssertEqual(h?["hookEventName"] as? String, "PostToolUse")
            XCTAssertTrue((h?["additionalContext"] as? String)?.contains("waitboard wait") ?? false)
        }
        XCTAssertNil(HookRewriter.post(input: loop, mode: .off))
        XCTAssertNil(HookRewriter.post(input: hook("gh run view 123"), mode: .wrap))
    }
}
