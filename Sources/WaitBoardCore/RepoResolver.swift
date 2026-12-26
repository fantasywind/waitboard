// Map a session's working directory to its GitHub repo and current branch by reading .git files
// (no `git` process). Worktrees point back to the main repository's config.
import Foundation

public struct RepoRef: Hashable, Codable, Comparable {
    public let owner: String
    public let name: String
    public init(owner: String, name: String) { self.owner = owner; self.name = name }
    public var slug: String { "\(owner)/\(name)" }
    public static func < (a: RepoRef, b: RepoRef) -> Bool { a.slug.lowercased() < b.slug.lowercased() }

    public init?(slug: String) {
        let p = slug.split(separator: "/")
        guard p.count == 2 else { return nil }
        self.init(owner: String(p[0]), name: String(p[1]))
    }
}

public struct GitContext: Equatable, Codable {
    public let repo: RepoRef
    public let branch: String?
    public let isWorktree: Bool
}

/// The last answer per key, computed again only when `stamp` (what it was computed from) differs.
final class Memo<Stamp: Equatable, Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (stamp: Stamp, value: Value)] = [:]
    private let limit: Int

    init(limit: Int = 500) { self.limit = limit }

    func value(for key: String, stamp: Stamp, _ compute: () -> Value) -> Value {
        lock.lock(); defer { lock.unlock() }
        if let hit = entries[key], hit.stamp == stamp { return hit.value }
        let value = compute()
        if entries.count >= limit { entries = [:] }
        entries[key] = (stamp, value)
        return value
    }
}

public enum RepoResolver {
    /// A config grows with every branch: parsing it on each board build costs more than reading it.
    private static let remotes = Memo<String, RepoRef?>()

    public static func parseRemote(_ url: String) -> RepoRef? {
        var s = url.trimmingCharacters(in: .whitespaces)
        guard s.contains("github.com") else { return nil }
        if s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix(".git") { s.removeLast(4) }
        // git@github.com:owner/repo, ssh://git@github.com/owner/repo, https://github.com/owner/repo
        guard let r = s.range(of: "github.com") else { return nil }
        var rest = String(s[r.upperBound...])
        if rest.hasPrefix(":") || rest.hasPrefix("/") { rest.removeFirst() }
        let parts = rest.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        return RepoRef(owner: parts[0], name: parts[1])
    }

    public static func resolve(cwd: String) -> GitContext? {
        guard !cwd.isEmpty else { return nil }
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: cwd)
        for _ in 0..<12 {
            let dotGit = dir.appendingPathComponent(".git").path
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit, isDirectory: &isDir) {
                if isDir.boolValue { return context(gitDir: dotGit, commonDir: dotGit, worktree: false) }
                guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
                      let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
                let raw = line.dropFirst(7).trimmingCharacters(in: .whitespaces)
                let gitDir = raw.hasPrefix("/") ? raw : dir.appendingPathComponent(raw).standardized.path
                var common = gitDir
                if let c = try? String(contentsOfFile: gitDir + "/commondir", encoding: .utf8) {
                    let t = c.trimmingCharacters(in: .whitespacesAndNewlines)
                    common = t.hasPrefix("/") ? t : URL(fileURLWithPath: gitDir).appendingPathComponent(t).standardized.path
                }
                return context(gitDir: gitDir, commonDir: common, worktree: true)
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return nil
    }

    private static func context(gitDir: String, commonDir: String, worktree: Bool) -> GitContext? {
        guard let config = try? String(contentsOfFile: commonDir + "/config", encoding: .utf8),
              let repo = remotes.value(for: commonDir, stamp: config, { remoteRepo(config: config) }) else { return nil }
        var branch: String?
        if let head = try? String(contentsOfFile: gitDir + "/HEAD", encoding: .utf8) {
            let t = head.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasPrefix("ref: refs/heads/") { branch = String(t.dropFirst("ref: refs/heads/".count)) }
        }
        return GitContext(repo: repo, branch: branch, isWorktree: worktree)
    }

    /// Prefer `origin`, otherwise the first remote that points at GitHub.
    static func remoteRepo(config: String) -> RepoRef? {
        var section = ""
        var urls: [(remote: String, url: String)] = []
        for raw in config.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                section = line
            } else if section.hasPrefix("[remote"), line.hasPrefix("url"), let eq = line.firstIndex(of: "=") {
                let name = section.split(separator: "\"").dropFirst().first.map(String.init) ?? ""
                urls.append((name, line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)))
            }
        }
        let ordered = urls.filter { $0.remote == "origin" } + urls.filter { $0.remote != "origin" }
        return ordered.lazy.compactMap { parseRemote($0.url) }.first
    }
}
