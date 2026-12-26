// `waitboard rerun|cancel|failure <run-id>`: the commands that call GitHub themselves. After a rerun or cancel they leave a request file,
// so whatever polls for this Mac looks again soon; nothing else is polled.
import Foundation
import WaitBoardCore

public enum RunCLI {
    public static let schemaVersion = 1
    public static let usageText = """
    usage: waitboard rerun <run-id> [--repo owner/name] [--failed|--all] [--job <job-id>] [--json] [--dry-run]
           waitboard cancel <run-id> [--repo owner/name] [--json] [--dry-run]
           waitboard failure <run-id> [--repo owner/name] [--json] [--dry-run]
    """

    public static var requestDir: String { WaitFiles.supportDir + "/run-requests" }

    public static func pending(directory: String = RunCLI.requestDir, now: Date = Date()) -> [RunChangedRequest] {
        CLIRequestQueue<RunChangedRequest>(directory: directory).drain(now: now).filter { WatchCLI.validRepo($0.repo) != nil }
    }

    struct Options {
        var run = 0
        var repo: String?
        var mode = RerunMode.failed
        var dryRun = false
    }

    static func parse(_ command: String, _ args: [String]) -> Result<Options, RunActionError> {
        func bad(_ m: String) -> Result<Options, RunActionError> { .failure(RunActionError(.usage, m, usageText)) }
        var o = Options()
        var run: Int?, job: Int?, failed = false, all = false
        var rest = args[...]
        while let a = rest.popFirst() {
            switch a {
            case "--json": break
            case "--dry-run": o.dryRun = true
            case "--repo":
                guard let v = rest.popFirst(), let repo = WatchCLI.validRepo(v) else { return bad("--repo needs owner/name") }
                o.repo = repo
            case "--failed" where command == "rerun": failed = true
            case "--all" where command == "rerun": all = true
            case "--job" where command == "rerun":
                guard let v = rest.popFirst().flatMap(Int.init), v > 0 else { return bad("--job needs a job id") }
                job = v
            default:
                guard !a.hasPrefix("-") else { return bad("unknown option \(a)") }
                guard run == nil, let id = Int(a), id > 0 else { return bad("\(a) is not one run id") }
                run = id
            }
        }
        guard let id = run else { return bad("no run id") }
        guard [failed, all, job != nil].filter({ $0 }).count <= 1 else { return bad("--failed, --all and --job exclude each other") }
        o.run = id
        o.mode = job.map(RerunMode.job) ?? (all ? .all : .failed)
        return .success(o)
    }

    /// The board rows this run made fail: any PR or branch of the repo at the run's commit.
    static func failureKeys(_ summary: BoardSummary?, repo: String, sha: String) -> [String] {
        let slug = repo.lowercased(), suffix = ":" + sha.lowercased()
        return (summary?.failures ?? []).map(\.key).filter {
            let k = $0.lowercased()
            return !sha.isEmpty && (k.hasPrefix(slug + "#") || k.hasPrefix(slug + "@")) && k.hasSuffix(suffix)
        }
    }

    private static func json(_ object: [String: Any]) -> String {
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data ?? Data("{}".utf8), as: UTF8.self)
    }

    private static func orNull(_ v: Any?) -> Any { v ?? NSNull() }

    public static func main(_ command: String, _ args: [String],
                            client: () -> GitHubClient = { .gh(transport: URLSessionTransport(followRedirects: false)) },
                            gitRepo: () -> String? = { WaitCLI.repoFromGit() },
                            summaryPath: String = BoardSummary.path, directory: String = RunCLI.requestDir, now: Date = Date(),
                            notify: () -> Void = { AckCLI.postWakeup() },
                            out: (String) -> Void = { WaitCLI.say($0) }, err: (String) -> Void = { WaitCLI.stderr($0) }) -> Int32 {
        if args.contains("--help") || args.contains("-h") { out(usageText); return 0 }
        let asJSON = args.contains("--json")
        func fail(_ e: RunActionError) -> Int32 {
            if asJSON {
                out(json(["schemaVersion": schemaVersion, "ok": false, "action": command,
                          "error": ["code": e.code.rawValue, "message": e.message, "nextStep": e.nextStep]]))
            } else {
                // the usage text is ours and has several lines
                let next = e.code == .usage ? e.nextStep : TerminalText.clean(e.nextStep)
                err("waitboard: \(e.code.rawValue): \(TerminalText.clean(e.message))\n\(next)")
            }
            return e.code == .usage ? WaitExit.usage : WaitExit.failure
        }
        var o: Options
        switch parse(command, args) {
        case .failure(let e): return fail(e)
        case .success(let parsed): o = parsed
        }
        guard let repo = o.repo ?? gitRepo().flatMap(WatchCLI.validRepo) else {
            return fail(RunActionError(.usage, "cannot tell the repo: no --repo, and no GitHub `origin` remote here", usageText))
        }

        if o.dryRun {
            let calls = command == "rerun" ? RunActions.rerunCalls(repo: repo, run: o.run, mode: o.mode)
                : command == "cancel" ? RunActions.cancelCalls(repo: repo, run: o.run) : RunActions.failureCalls(repo: repo, run: o.run)
            if asJSON { out(json(["schemaVersion": schemaVersion, "ok": true, "action": command, "dryRun": true, "calls": calls.map { ["method": $0.method, "path": "/" + $0.path] }])) }
            else { calls.forEach { out("\($0.method) /\($0.path)") } }
            return 0
        }

        let actions = RunActions(client: client(), repo: repo)
        do {
            if command == "failure" {
                let s = try actions.failure(run: o.run)
                if asJSON { out(json(failureJSON(s, repo: repo))) } else { out(describe(s, repo: repo)) }
                return 0
            }
            let run = command == "rerun" ? try actions.rerun(run: o.run, mode: o.mode) : try actions.cancel(run: o.run)
            let keys = command == "rerun" ? failureKeys(BoardSummary.read(path: summaryPath), repo: repo, sha: run.headSha) : []
            do {
                try CLIRequestQueue<RunChangedRequest>(directory: directory).enqueue(RunChangedRequest(repo: repo, runID: run.id, failureKeys: keys), now: now, ttl: 600)
                notify()
            } catch { err("waitboard: done on GitHub, but the app could not be told: \(TerminalText.clean(error.localizedDescription))") }
            var mode: String?, job: Int?
            if command == "rerun" {
                switch o.mode {
                case .failed: mode = "failed"
                case .all: mode = "all"
                case .job(let j): mode = "job"; job = j
                }
            }
            if asJSON {
                out(json(["schemaVersion": schemaVersion, "ok": true, "action": command, "repo": repo, "runId": run.id, "mode": orNull(mode), "jobId": orNull(job),
                          "url": run.url, "acknowledged": keys]))
            } else {
                let what = job.map { "job \($0) of run \(run.id)" } ?? (mode == "failed" ? "the failed jobs of run \(run.id)" : "run \(run.id)")
                out("\(command == "rerun" ? "rerunning" : "cancelling") \(what) in \(repo)  \(TerminalText.clean(run.url))")
            }
            return 0
        } catch let e as RunActionError { return fail(e) }
        catch { return fail(RunActionError(.apiError, error.localizedDescription, "Try again.")) }
    }

    static func failureJSON(_ s: FailureSummary, repo: String) -> [String: Any] {
        ["schemaVersion": schemaVersion, "ok": true, "action": "failure", "repo": repo, "runId": s.run.id, "workflow": s.run.workflow, "branch": s.run.branch,
         "headSha": s.run.headSha, "status": s.run.status, "conclusion": orNull(s.run.conclusion), "attempt": s.attempt, "url": s.run.url, "omittedJobs": s.omittedJobs,
         "jobs": s.jobs.map { j -> [String: Any] in
             ["id": j.id, "name": j.name, "conclusion": j.conclusion, "url": j.url,
              "failedSteps": j.failedSteps.map { ["number": $0.number, "name": $0.name, "conclusion": $0.conclusion] },
              "log": orNull(j.log), "logError": orNull(j.logError)]
         }]
    }

    static func describe(_ s: FailureSummary, repo: String) -> String {
        var lines = ["\(repo) run \(s.run.id) (\(s.run.workflow), \(s.run.branch), attempt \(s.attempt)): \(s.run.conclusion ?? s.run.status)", s.run.url]
        if s.jobs.isEmpty { lines.append("no failed job") }
        for j in s.jobs {
            lines += ["", "== job \(j.name) [\(j.id)] \(j.conclusion)", j.url]
            lines += j.failedSteps.map { "failed step \($0.number): \($0.name)" }
            lines += j.log.map { ["--- last \($0.count) log lines"] + $0 } ?? ["(log not read: \(j.logError ?? "unknown"))"]
        }
        if s.omittedJobs > 0 { lines += ["", "\(s.omittedJobs) more failed job\(s.omittedJobs == 1 ? "" : "s") not shown"] }
        return lines.map(TerminalText.clean).joined(separator: "\n")
    }
}
