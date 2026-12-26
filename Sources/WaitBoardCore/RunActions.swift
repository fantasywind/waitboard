// Acting on a workflow run from the command line: rerun, cancel, and a summary of what failed. These are the only requests that change
// anything on GitHub, and each one is made because a person (or their session) asked for it.
import Foundation

/// What the command line tells the poller after it changed a run.
public struct RunChangedRequest: Codable, Equatable {
    public var repo: String
    public var runID: Int
    /// Board failure rows this change answers: they are marked seen.
    public var failureKeys: [String]
    public init(repo: String, runID: Int, failureKeys: [String]) { self.repo = repo; self.runID = runID; self.failureKeys = failureKeys }
}

/// The error codes are part of the command line's interface (README): do not rename them.
public struct RunActionError: Error, Equatable {
    public enum Code: String {
        case usage
        case notLoggedIn = "not_logged_in"
        case permissionDenied = "permission_denied"
        case notFound = "not_found"
        case alreadyRunning = "already_running"
        case notRunning = "not_running"
        case noFailedJobs = "no_failed_jobs"
        case runExpired = "run_expired"
        case notRerunnable = "not_rerunnable"
        case logUnavailable = "log_unavailable"
        case rateLimited = "rate_limited"
        case offline
        case apiError = "api_error"
    }
    public var code: Code
    public var message: String
    public var nextStep: String
    public init(_ code: Code, _ message: String, _ nextStep: String) { self.code = code; self.message = message; self.nextStep = nextStep }
}

public enum RerunMode: Equatable {
    case failed, all
    case job(Int)
}

/// One request the tool makes, for `--dry-run`.
public struct APICall: Equatable {
    public var method: String
    public var path: String
}

public struct FailureSummary: Equatable {
    public struct Step: Equatable {
        public var number: Int
        public var name: String
        public var conclusion: String
    }
    public struct Job: Equatable {
        public var id: Int
        public var name: String
        public var conclusion: String
        public var url: String
        public var failedSteps: [Step]
        /// Nil when the log could not be read; `logError` says why.
        public var log: [String]?
        public var logError: String?
    }
    public var run: WaitState.Run
    public var attempt: Int
    public var jobs: [Job]
    /// Failed jobs beyond the ones listed.
    public var omittedJobs: Int
}

public struct RunActions {
    public static let logLines = 60
    public static let jobLimit = 3
    static let jobPages = 3

    public let client: GitHubClient
    /// `owner/name`, already checked by the caller.
    public let repo: String

    public init(client: GitHubClient, repo: String) { self.client = client; self.repo = repo }

    // MARK: what will be asked

    private static func runPath(_ repo: String, _ id: Int) -> String { "repos/\(repo)/actions/runs/\(id)" }
    private static func jobPath(_ repo: String, _ id: Int) -> String { "repos/\(repo)/actions/jobs/\(id)" }
    private static func jobsPath(_ repo: String, _ id: Int, page: Int) -> String { runPath(repo, id) + "/jobs?filter=latest&per_page=100&page=\(page)" }

    private static func rerunPath(_ repo: String, _ run: Int, _ mode: RerunMode) -> String {
        switch mode {
        case .failed: return runPath(repo, run) + "/rerun-failed-jobs"
        case .all: return runPath(repo, run) + "/rerun"
        case .job(let j): return jobPath(repo, j) + "/rerun"
        }
    }

    public static func rerunCalls(repo: String, run: Int, mode: RerunMode) -> [APICall] {
        var calls = [APICall(method: "GET", path: runPath(repo, run))]
        if case .job(let j) = mode { calls.append(APICall(method: "GET", path: jobPath(repo, j))) }
        return calls + [APICall(method: "POST", path: rerunPath(repo, run, mode))]
    }

    public static func cancelCalls(repo: String, run: Int) -> [APICall] {
        [APICall(method: "GET", path: runPath(repo, run)), APICall(method: "POST", path: runPath(repo, run) + "/cancel")]
    }

    public static func failureCalls(repo: String, run: Int) -> [APICall] {
        [APICall(method: "GET", path: runPath(repo, run)), APICall(method: "GET", path: jobsPath(repo, run, page: 1)),
         APICall(method: "GET", path: "repos/\(repo)/actions/jobs/{job_id}/logs")]
    }

    // MARK: actions

    /// Returns the run as it was before the rerun.
    public func rerun(run id: Int, mode: RerunMode) throws -> WaitState.Run {
        let run = try self.run(id).run
        guard run.isComplete else {
            throw RunActionError(.alreadyRunning, "run \(id) is \(run.status)", "Wait for it (`waitboard wait \(id) --repo \(repo)`) or stop it (`waitboard cancel \(id) --repo \(repo)`).")
        }
        if mode == .failed, run.conclusion == "success" {
            throw RunActionError(.noFailedJobs, "run \(id) succeeded, so it has no failed job", "Use --all to run every job again.")
        }
        if case .job(let job) = mode {
            let json = try object(Self.jobPath(repo, job))
            guard json["run_id"] as? Int == id else {
                throw RunActionError(.notFound, "job \(job) does not belong to run \(id)", "List the jobs with `waitboard failure \(id) --repo \(repo)`.")
            }
        }
        try post(Self.rerunPath(repo, id, mode), run: run, cancelling: false)
        return run
    }

    /// Returns the run as it was before the cancel.
    public func cancel(run id: Int) throws -> WaitState.Run {
        let run = try self.run(id).run
        guard !run.isComplete else {
            throw RunActionError(.notRunning, "run \(id) already finished (\(run.conclusion ?? "completed"))", "There is nothing to cancel.")
        }
        try post(Self.runPath(repo, id) + "/cancel", run: run, cancelling: true)
        return run
    }

    public func failure(run id: Int) throws -> FailureSummary {
        let (run, attempt) = try self.run(id)
        var failed: [[String: Any]] = []
        for page in 1...Self.jobPages {
            let json = try object(Self.jobsPath(repo, id, page: page))
            let jobs = (json["jobs"] as? [[String: Any]]) ?? []
            failed += jobs.filter { RunTracker.isFailure($0["conclusion"] as? String) }
            if jobs.count < 100 || page * 100 >= (json["total_count"] as? Int ?? 0) { break }
        }
        let listed = failed.prefix(Self.jobLimit).compactMap { j -> FailureSummary.Job? in
            guard let jobID = j["id"] as? Int else { return nil }
            let steps = ((j["steps"] as? [[String: Any]]) ?? []).filter { RunTracker.isFailure($0["conclusion"] as? String) }.map {
                FailureSummary.Step(number: $0["number"] as? Int ?? 0, name: LogExcerpt.line($0["name"] as? String ?? ""), conclusion: $0["conclusion"] as? String ?? "")
            }
            var job = FailureSummary.Job(id: jobID, name: LogExcerpt.line(j["name"] as? String ?? ""), conclusion: j["conclusion"] as? String ?? "",
                                         url: j["html_url"] as? String ?? "", failedSteps: steps)
            do { job.log = LogExcerpt.tail(try log(job: jobID), limit: Self.logLines) }
            catch let e as RunActionError { job.logError = e.code.rawValue }
            catch { job.logError = RunActionError.Code.apiError.rawValue }
            return job
        }
        return FailureSummary(run: run, attempt: attempt, jobs: listed, omittedJobs: max(0, failed.count - Self.jobLimit))
    }

    /// GitHub answers with a redirect to a short-lived download link.
    private func log(job: Int) throws -> String {
        var reply = try send("GET", Self.jobPath(repo, job) + "/logs")
        if (300..<400).contains(reply.status), let location = reply.headers["location"] {
            do { reply = try client.download(location) } catch let f as GitHubFailure { throw explain(f) }
        } else if reply.status == 403 || reply.status == 429 {
            throw classify(reply, run: nil, cancelling: false)
        }
        guard (200..<300).contains(reply.status) else {
            throw RunActionError(.logUnavailable, "the log of job \(job) cannot be read (HTTP \(reply.status))", "Logs expire; open the job on GitHub.")
        }
        return String(decoding: reply.body, as: UTF8.self)
    }

    // MARK: requests

    private func send(_ method: String, _ path: String) throws -> HTTPReply {
        do { return try client.call(method, path) } catch let f as GitHubFailure { throw explain(f) }
    }

    private func object(_ path: String) throws -> [String: Any] {
        let reply = try send("GET", path)
        guard (200..<300).contains(reply.status) else { throw classify(reply, run: nil, cancelling: false) }
        guard let json = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any] else {
            throw RunActionError(.apiError, "GitHub sent an answer that is not JSON", "Try again.")
        }
        return json
    }

    private func run(_ id: Int) throws -> (run: WaitState.Run, attempt: Int) {
        let json = try object(Self.runPath(repo, id))
        guard let run = RunTracker.parseRun(json, repo: repo) else { throw RunActionError(.apiError, "GitHub sent no run", "Try again.") }
        return (run, json["run_attempt"] as? Int ?? 1)
    }

    private func post(_ path: String, run: WaitState.Run, cancelling: Bool) throws {
        let reply = try send("POST", path)
        guard (200..<300).contains(reply.status) else { throw classify(reply, run: run, cancelling: cancelling) }
    }

    private func explain(_ f: GitHubFailure) -> RunActionError {
        switch f {
        case .notLoggedIn: return RunActionError(.notLoggedIn, "there is no usable GitHub token", "Run `gh auth login`, or set GH_TOKEN.")
        case .offline: return RunActionError(.offline, "GitHub cannot be reached", "Check the network and try again.")
        default: return RunActionError(.apiError, "the request could not be made", "Check the repo name.")
        }
    }

    private func classify(_ reply: HTTPReply, run: WaitState.Run?, cancelling: Bool) -> RunActionError {
        let said = ((try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any])?["message"] as? String ?? ""
        let text = LogExcerpt.line(said.isEmpty ? "HTTP \(reply.status)" : "HTTP \(reply.status): \(said)")
        let lower = said.lowercased()
        let page = run.map { " \($0.url)" } ?? " https://github.com/\(repo)/actions"
        if reply.status == 429 || (reply.status == 403 && (reply.headers["x-ratelimit-remaining"] == "0" || lower.contains("rate limit"))) {
            return RunActionError(.rateLimited, text, "Wait for the quota to reset, then try again.")
        }
        if lower.contains("already running") { return RunActionError(.alreadyRunning, text, "Wait for the run to finish.") }
        if lower.contains("over a month ago") { return RunActionError(.runExpired, text, "Push a new commit to start a new run.") }
        if lower.contains("cannot be retried") || lower.contains("can not be retried") || lower.contains("cannot be rerun") {
            return RunActionError(.notRerunnable, text, "Push a new commit, or check the workflow file on GitHub.")
        }
        switch reply.status {
        case 403 where lower.contains("saml"):
            return RunActionError(.permissionDenied, text, "Authorize the token for the organization's single sign-on (GitHub settings, Tokens, Configure SSO).")
        case 403:
            return RunActionError(.permissionDenied, text, "You need write access to \(repo) and a token that may write Actions (fine-grained: Actions read and write; classic: repo). Check `gh auth status`, run `gh auth refresh -s repo`, unset a read-only GH_TOKEN, or ask a maintainer:\(page)")
        case 404:
            return RunActionError(.notFound, text, "Check the id and --repo. A private repo the token cannot see also answers 404.")
        case 409:
            return cancelling ? RunActionError(.notRunning, text, "The run finished before it could be cancelled.") : RunActionError(.alreadyRunning, text, "Wait for the run to finish.")
        case 422:
            return RunActionError(.notRerunnable, text, "Check the run on GitHub:\(page)")
        default:
            return RunActionError(.apiError, text, "Try again, or open:\(page)")
        }
    }
}
