// Claude Code background session state: ~/.claude/jobs/<id>/state.json.
// Sessions only tell WaitBoard which repos, branches and PRs to watch. The format is Claude Code internal,
// so every field is read leniently; only `state` is required.
import Foundation
#if canImport(Glibc)
import Glibc
#endif

public enum SessionPhase: String, Equatable, Codable {
    case working, blocked, done, other
}

public struct PRRef: Hashable, Codable {
    public let repo: RepoRef
    public let number: Int
    public init(repo: RepoRef, number: Int) { self.repo = repo; self.number = number }

    /// https://github.com/<owner>/<repo>/pull/<n>
    public static func parse(_ href: String) -> PRRef? {
        // asked for on every plan and board build, always with the same few links
        parsed.value(for: href, stamp: true) { read(href) }
    }

    private static let parsed = Memo<Bool, PRRef?>(limit: 2000)

    private static func read(_ href: String) -> PRRef? {
        guard let url = URL(string: href), url.host == "github.com" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 4, parts[2] == "pull", let n = Int(parts[3]) else { return nil }
        return PRRef(repo: RepoRef(owner: parts[0], name: parts[1]), number: n)
    }
}

public struct SessionChild: Equatable, Codable {
    public let id: String
    public let href: String
    public let kind: String
    public let title: String?
}

public struct Session: Equatable, Identifiable, Codable {
    public let id: String
    public var name: String
    public var phase: SessionPhase
    public var cwd: String
    public var children: [SessionChild]
    public var updatedAt: Date?
    public var lastTerminalAt: Date?
    public var cliVersion: String?

    /// PRs this session opened, newest last, de-duplicated.
    public var prRefs: [PRRef] {
        var seen = Set<PRRef>()
        return children.filter { $0.kind == "pr" }.compactMap { PRRef.parse($0.href) }.filter { seen.insert($0).inserted }
    }
}

public enum SessionParser {
    public enum Failure: Error, Equatable { case notJSON, notObject, missingState }

    public static func parse(_ data: Data, id: String) -> Result<Session, Failure> {
        guard let raw = try? JSONSerialization.jsonObject(with: data) else { return .failure(.notJSON) }
        guard let o = raw as? [String: Any] else { return .failure(.notObject) }
        guard let stateText = o["state"] as? String else { return .failure(.missingState) }
        let phase = SessionPhase(rawValue: stateText) ?? .other
        let children: [SessionChild] = (o["children"] as? [[String: Any]] ?? []).compactMap { c in
            guard let href = c["href"] as? String, let kind = c["kind"] as? String else { return nil }
            return SessionChild(id: (c["id"] as? String) ?? href, href: href, kind: kind, title: c["title"] as? String)
        }
        let name = (o["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (o["intent"] as? String).map { String($0.prefix(24)) }
            ?? id
        return .success(Session(
            id: id, name: name, phase: phase, cwd: (o["cwd"] as? String) ?? "", children: children,
            updatedAt: Date.parseISO(o["updatedAt"] as? String), lastTerminalAt: Date.parseISO(o["lastTerminalAt"] as? String),
            cliVersion: o["cliVersion"] as? String
        ))
    }
}

public struct SessionLoadResult: Equatable {
    public var sessions: [Session]
    public var total: Int
    public var failures: Int
    /// Directories exist but none could be understood: the format probably changed.
    public var formatUnreadable: Bool { total > 0 && sessions.isEmpty }
    public var cliVersions: [String] { Array(Set(sessions.compactMap(\.cliVersion))).sorted() }
}

/// What tells that a file was rewritten, read with one `lstat`.
struct FileStamp: Equatable {
    let size: Int64
    let seconds: Int
    let nanoseconds: Int

    init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        size = Int64(info.st_size)
        #if canImport(Darwin)
        (seconds, nanoseconds) = (Int(info.st_mtimespec.tv_sec), info.st_mtimespec.tv_nsec)
        #else
        (seconds, nanoseconds) = (Int(info.st_mtim.tv_sec), Int(info.st_mtim.tv_nsec))
        #endif
    }
}

public final class SessionLoader {
    public let jobsDir: String
    private var cache: [String: (stamp: FileStamp, session: Session)] = [:]

    public init(jobsDir: String = homeDirectory + "/.claude/jobs") { self.jobsDir = jobsDir }

    /// Whether a change of `path` (relative to the jobs directory) can change what `load` returns: a job directory that came or went,
    /// or a job's state.json.
    public static func reads(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.count < 2 || (parts.count == 2 && parts[1] == "state.json")
    }

    public func load() -> SessionLoadResult {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: jobsDir) else {
            return SessionLoadResult(sessions: [], total: 0, failures: 0)
        }
        var sessions: [Session] = []
        var total = 0, failures = 0
        for name in names.sorted() {
            let statePath = jobsDir + "/" + name + "/state.json"
            guard let stamp = FileStamp(statePath) else { continue }
            total += 1
            if let hit = cache[name], hit.stamp == stamp { sessions.append(hit.session); continue }
            guard let data = fm.contents(atPath: statePath), case .success(let s) = SessionParser.parse(data, id: name) else {
                failures += 1
                continue
            }
            cache[name] = (stamp, s)
            sessions.append(s)
        }
        return SessionLoadResult(sessions: sessions, total: total, failures: failures)
    }
}
