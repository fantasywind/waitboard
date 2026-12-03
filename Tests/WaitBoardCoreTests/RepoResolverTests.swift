import XCTest
@testable import WaitBoardCore

final class RepoResolverTests: LocalizedTestCase {
    func testParseRemoteForms() {
        let want = RepoRef(owner: "Acme", name: "Widget")
        for u in ["https://github.com/Acme/Widget.git", "https://github.com/Acme/Widget", "git@github.com:Acme/Widget.git",
                  "ssh://git@github.com/Acme/Widget.git", "https://x:token@github.com/Acme/Widget.git/"] {
            XCTAssertEqual(RepoResolver.parseRemote(u), want, u)
        }
        XCTAssertNil(RepoResolver.parseRemote("https://gitlab.com/a/b.git"))
    }

    private func tmp() -> String {
        let p = NSTemporaryDirectory() + "wb-git-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        return p
    }
    private func write(_ s: String, _ path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try s.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func testPlainRepoFromSubdirectory() throws {
        let root = tmp(); defer { try? FileManager.default.removeItem(atPath: root) }
        try write("[core]\n\tbare = false\n[remote \"origin\"]\n\turl = git@github.com:Acme/Widget.git\n", root + "/.git/config")
        try write("ref: refs/heads/feat/x\n", root + "/.git/HEAD")
        try FileManager.default.createDirectory(atPath: root + "/pkg/deep", withIntermediateDirectories: true)
        let ctx = RepoResolver.resolve(cwd: root + "/pkg/deep")
        XCTAssertEqual(ctx?.repo, repoA)
        XCTAssertEqual(ctx?.branch, "feat/x")
        XCTAssertEqual(ctx?.isWorktree, false)
    }

    func testWorktreeUsesMainRepoConfig() throws {
        let main = tmp(), wt = tmp()
        defer { try? FileManager.default.removeItem(atPath: main); try? FileManager.default.removeItem(atPath: wt) }
        try write("[remote \"origin\"]\n\turl = https://github.com/Acme/Widget.git\n", main + "/.git/config")
        try write("ref: refs/heads/main\n", main + "/.git/HEAD")
        try write("ref: refs/heads/wt-branch\n", main + "/.git/worktrees/wt/HEAD")
        try write("../..\n", main + "/.git/worktrees/wt/commondir")
        try write("gitdir: \(main)/.git/worktrees/wt\n", wt + "/.git")
        let ctx = RepoResolver.resolve(cwd: wt)
        XCTAssertEqual(ctx?.repo, repoA)
        XCTAssertEqual(ctx?.branch, "wt-branch")
        XCTAssertEqual(ctx?.isWorktree, true)
    }

    func testDetachedHeadAndMissingRemote() throws {
        let root = tmp(); defer { try? FileManager.default.removeItem(atPath: root) }
        try write("[remote \"upstream\"]\n\turl = https://github.com/Other/Fork.git\n", root + "/.git/config")
        try write("0123456789abcdef\n", root + "/.git/HEAD")
        let ctx = RepoResolver.resolve(cwd: root)
        XCTAssertEqual(ctx?.repo, RepoRef(owner: "Other", name: "Fork"), "falls back to the first GitHub remote")
        XCTAssertNil(ctx?.branch)
        XCTAssertNil(RepoResolver.resolve(cwd: tmp()))
        XCTAssertNil(RepoResolver.resolve(cwd: ""))
    }
}
