// Decides what `waitboard wait` should say and return from a state.json (or an equivalent state built from `gh`). Pure, so it is tested without a network.
import Foundation

public enum WaitExit {
    public static let success: Int32 = 0
    public static let failure: Int32 = 1
    public static let usage: Int32 = 2
    public static let cancelled: Int32 = 3
    public static let timeout: Int32 = 4
}

public enum WaitVerdict: Equatable {
    /// Still going: a one-line progress text, and the PR head being followed (to notice a push).
    case pending(progress: String, head: String?)
    case done(code: Int32, line: String)
}

public enum WaitEvaluator {
    /// How long a PR may show no checks at all before it counts as "has none", and how long a commit may show no run.
    public static let noChecksAfter: TimeInterval = 5 * 60
    public static let noRunAfter: TimeInterval = 10 * 60
    /// A run of a commit is only final once its sibling workflows had time to appear.
    public static let siblingGrace: TimeInterval = 30

    public static func short(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m\(String(format: "%02d", s % 60))s" }
        return "\(s / 3600)h\(String(format: "%02d", s % 3600 / 60))m"
    }

    static func code(for conclusion: String?) -> Int32 {
        switch conclusion ?? "" {
        case "success", "neutral", "skipped": return WaitExit.success
        case "cancelled": return WaitExit.cancelled
        default: return WaitExit.failure
        }
    }

    static func describe(_ r: WaitState.Run) -> String { "\(r.repo) run \(r.id)" + (r.workflow.isEmpty ? "" : " \"\(r.workflow)\"") }

    static func finish(_ r: WaitState.Run) -> WaitVerdict {
        let code = code(for: r.conclusion)
        var line = "waitboard: \(describe(r)): \(r.conclusion ?? "completed")"
        if code == WaitExit.success, let c = r.createdAt { line += " in \(short(r.updatedAt.timeIntervalSince(c)))" }
        if !r.failedJobs.isEmpty { line += "; failed jobs: " + r.failedJobs.joined(separator: ", ") }
        if !r.url.isEmpty { line += "; " + r.url }
        return .done(code: code, line: line)
    }

    public static func evaluate(_ w: WaitRequest, state: WaitState, now: Date = Date()) -> WaitVerdict {
        let waited = now.timeIntervalSince(w.createdAt)
        if state.waits.first(where: { $0.id == w.id })?.status == "notFound" {
            return .done(code: WaitExit.failure, line: "waitboard: \(w.repo) \(w.kind == .pr ? "PR #\(w.pr ?? 0)" : "run \(w.run ?? 0)") was not found")
        }
        switch w.kind {
        case .run:
            guard let id = w.run, let r = state.runs.first(where: { $0.id == id && $0.repo.lowercased() == w.repo.lowercased() }) else {
                return .pending(progress: "waitboard: \(w.repo) run \(w.run ?? 0): waiting for its first status (\(short(waited)))", head: nil)
            }
            if r.isComplete { return finish(r) }
            let since = r.createdAt.map { short(now.timeIntervalSince($0)) } ?? short(waited)
            return .pending(progress: "waitboard: \(describe(r)): \(r.status) for \(since)", head: nil)

        case .sha:
            let sha = (w.sha ?? "").lowercased()
            let mine = state.runs.filter { r in
                r.repo.lowercased() == w.repo.lowercased() && r.headSha.lowercased().hasPrefix(sha) && (w.workflow.map { r.workflow.lowercased() == $0.lowercased() } ?? true)
            }
            if mine.isEmpty {
                if waited >= noRunAfter { return .done(code: WaitExit.timeout, line: "waitboard: no workflow run appeared for \(w.repo)@\(shortSHA(sha))\(w.workflow.map { " (\($0))" } ?? "") after \(short(waited))") }
                return .pending(progress: "waitboard: \(w.repo)@\(shortSHA(sha)): no run yet (\(short(waited)))", head: nil)
            }
            let open = mine.filter { !$0.isComplete }
            let newest = mine.compactMap(\.createdAt).max()
            let settling = w.workflow == nil && (newest.map { now.timeIntervalSince($0) < siblingGrace } ?? false)
            if !open.isEmpty || settling {
                let names = (open.isEmpty ? mine : open).map { $0.workflow.isEmpty ? String($0.id) : $0.workflow }.joined(separator: ", ")
                return .pending(progress: "waitboard: \(w.repo)@\(shortSHA(sha)): \(open.count) of \(mine.count) runs still going (\(names))", head: nil)
            }
            if mine.count == 1 { return finish(mine[0]) }
            let codes = mine.map { code(for: $0.conclusion) }
            let overall = codes.contains(WaitExit.failure) ? WaitExit.failure : (codes.contains(WaitExit.cancelled) ? WaitExit.cancelled : WaitExit.success)
            let bad = mine.filter { code(for: $0.conclusion) != WaitExit.success }
            var line = "waitboard: \(w.repo)@\(shortSHA(sha)): \(mine.count) runs, \(overall == WaitExit.success ? "all succeeded" : "\(bad.count) not successful")"
            for r in bad {
                line += "; \(r.workflow.isEmpty ? String(r.id) : r.workflow) \(r.conclusion ?? "")" + (r.failedJobs.isEmpty ? "" : " (" + r.failedJobs.joined(separator: ", ") + ")")
            }
            if let u = (bad.first ?? mine.first)?.url, !u.isEmpty { line += "; " + u }
            return .done(code: overall, line: line)

        case .pr:
            guard let n = w.pr, let p = state.prs.first(where: { $0.number == n && $0.repo.lowercased() == w.repo.lowercased() }) else {
                return .pending(progress: "waitboard: \(w.repo)#\(w.pr ?? 0): waiting for its first status (\(short(waited)))", head: nil)
            }
            let c = p.checks
            let head = shortSHA(p.headSha)
            if !p.open { return .done(code: WaitExit.cancelled, line: "waitboard: \(w.repo)#\(p.number) is no longer open; \(p.url)") }
            if c.total == 0 {
                if waited >= noChecksAfter { return .done(code: WaitExit.success, line: "waitboard: \(w.repo)#\(p.number) @\(head): no checks reported; \(p.url)") }
                return .pending(progress: "waitboard: \(w.repo)#\(p.number) @\(head): no checks yet (\(short(waited)))", head: p.headSha)
            }
            if c.run + c.queue > 0 {
                return .pending(progress: "waitboard: \(w.repo)#\(p.number) @\(head): \(c.pass + c.fail + c.cancelled)/\(c.total) checks done" + (c.fail > 0 ? ", \(c.fail) failed" : ""), head: p.headSha)
            }
            if c.fail > 0 {
                return .done(code: WaitExit.failure, line: "waitboard: \(w.repo)#\(p.number) @\(head): \(c.fail) of \(c.total) checks failed: \(p.failedChecks.joined(separator: ", ")); \(p.url)")
            }
            if c.cancelled > 0 {
                return .done(code: WaitExit.cancelled, line: "waitboard: \(w.repo)#\(p.number) @\(head): \(c.cancelled) of \(c.total) checks cancelled; \(p.url)")
            }
            return .done(code: WaitExit.success, line: "waitboard: \(w.repo)#\(p.number) @\(head): all \(c.total) checks passed; \(p.url)")
        }
    }
}

// MARK: command line

public struct WaitArgs: Equatable {
    public enum Target: Equatable { case run(Int), pr(Int), sha(String) }
    public var target: Target
    public var repo: String?
    public var workflow: String?
    public var timeout: TimeInterval = 3600
}

public enum WaitArgsError: Error, Equatable { case usage(String) }

public enum WaitArgParser {
    public static let usageText = """
    usage: waitboard wait <run-id | run-url> [--repo owner/name] [--timeout 60m]
           waitboard wait pr <number | url | owner/name#N> [--repo owner/name] [--timeout 60m]
           waitboard wait --sha <sha|HEAD> [--workflow <name>] [--repo owner/name] [--timeout 60m]
    exit: 0 success, 1 failure, 2 usage, 3 cancelled, 4 timeout
    """

    /// "90s", "30m", "2h"; a bare number is minutes.
    public static func duration(_ s: String) -> TimeInterval? {
        guard let last = s.last else { return nil }
        let unit: Double = last == "s" ? 1 : last == "m" ? 60 : last == "h" ? 3600 : 0
        let body = unit == 0 ? s : String(s.dropLast())
        guard let n = Double(body), n > 0 else { return nil }
        return n * (unit == 0 ? 60 : unit)
    }

    static func slug(_ r: RepoRef) -> String { r.slug }

    /// `https://github.com/o/n/actions/runs/123[/job/9]` -> (o/n, 123)
    static func runURL(_ s: String) -> (repo: String, id: Int)? {
        guard let c = URLComponents(string: s), c.host?.lowercased() == "github.com" else { return nil }
        let p = c.path.split(separator: "/").map(String.init)
        guard p.count >= 5, p[2] == "actions", p[3] == "runs", let id = Int(p[4]) else { return nil }
        return ("\(p[0])/\(p[1])", id)
    }

    /// `7`, `https://github.com/o/n/pull/7[/files]`, `o/n#7`
    static func prRef(_ s: String) -> (repo: String?, number: Int)? {
        if let n = Int(s) { return (nil, n) }
        if let c = URLComponents(string: s), c.host?.lowercased() == "github.com" {
            let p = c.path.split(separator: "/").map(String.init)
            if p.count >= 4, p[2] == "pull", let n = Int(p[3]) { return ("\(p[0])/\(p[1])", n) }
            return nil
        }
        let parts = s.split(separator: "#", maxSplits: 1).map(String.init)
        if parts.count == 2, let n = Int(parts[1]), RepoRef(slug: parts[0]) != nil { return (parts[0], n) }
        return nil
    }

    public static func parse(_ args: [String]) -> Result<WaitArgs, WaitArgsError> {
        var positional: [String] = []
        var repo: String?, workflow: String?, sha: String?
        var timeout: TimeInterval = 3600
        var i = 0
        func value(_ flag: String) -> String? { i += 1; return i < args.count ? args[i] : nil }
        while i < args.count {
            let a = args[i]
            switch a {
            case "--repo", "-R":
                guard let v = value(a), RepoRef(slug: v) != nil else { return .failure(.usage("--repo needs owner/name")) }
                repo = v
            case "--workflow":
                guard let v = value(a), !v.isEmpty else { return .failure(.usage("--workflow needs a name")) }
                workflow = v
            case "--sha":
                guard let v = value(a), !v.isEmpty else { return .failure(.usage("--sha needs a commit")) }
                sha = v
            case "--timeout":
                guard let v = value(a), let d = duration(v) else { return .failure(.usage("--timeout needs a duration such as 90s, 30m or 2h")) }
                timeout = d
            default:
                if a.hasPrefix("--repo=") { let v = String(a.dropFirst(7)); guard RepoRef(slug: v) != nil else { return .failure(.usage("--repo needs owner/name")) }; repo = v }
                else if a.hasPrefix("--timeout=") { guard let d = duration(String(a.dropFirst(10))) else { return .failure(.usage("bad --timeout")) }; timeout = d }
                else if a.hasPrefix("--workflow=") { workflow = String(a.dropFirst(11)) }
                else if a.hasPrefix("--sha=") { sha = String(a.dropFirst(6)) }
                else if a.hasPrefix("-") { return .failure(.usage("unknown option \(a)")) }
                else { positional.append(a) }
            }
            i += 1
        }
        if let sha {
            guard positional.isEmpty else { return .failure(.usage("--sha takes no other target")) }
            return .success(WaitArgs(target: .sha(sha), repo: repo, workflow: workflow, timeout: timeout))
        }
        guard workflow == nil else { return .failure(.usage("--workflow only goes with --sha")) }
        if positional.first == "pr" {
            guard positional.count == 2, let ref = prRef(positional[1]) else { return .failure(.usage("wait pr needs a PR number, url or owner/name#N")) }
            if let r = ref.repo, let given = repo, r.lowercased() != given.lowercased() { return .failure(.usage("--repo disagrees with the PR reference")) }
            return .success(WaitArgs(target: .pr(ref.number), repo: ref.repo ?? repo, timeout: timeout))
        }
        guard positional.count == 1 else { return .failure(.usage("expected one run id, run url, `pr <n>` or --sha")) }
        if let id = Int(positional[0]) { return .success(WaitArgs(target: .run(id), repo: repo, timeout: timeout)) }
        if let u = runURL(positional[0]) {
            if let given = repo, u.repo.lowercased() != given.lowercased() { return .failure(.usage("--repo disagrees with the run url")) }
            return .success(WaitArgs(target: .run(u.id), repo: u.repo, timeout: timeout))
        }
        return .failure(.usage("cannot read \"\(positional[0])\" as a run id or run url"))
    }
}
