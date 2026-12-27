// `waitboard wait`: asks the running app (through request files and state.json, no API calls of its own) and falls back to `gh api`
// every 30 s or slower when the app is not there. Reaches the CLI through `WaitBoard --cli ...` (see main.swift).
import Foundation
import WaitBoardCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum CLIProcess {
    /// Run a program found on PATH (plus the usual Homebrew locations, since agents often run with a thin PATH).
    public static func run(_ program: String, _ args: [String], timeout: TimeInterval = 60) -> (status: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = [program] + args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = [env["PATH"] ?? "/usr/bin:/bin", "/opt/homebrew/bin", "/usr/local/bin"].joined(separator: ":")
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (127, "", error.localizedDescription) }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        var errData = Data()
        let g = DispatchGroup()
        g.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        g.wait()
        p.waitUntilExit()
        killer.cancel()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self), String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

public enum WaitCLI {
    // `write(contentsOf:)` throws when the reader is gone (`waitboard ... | head` with SIGPIPE ignored by the parent);
    // `write(_:)` raises an exception nothing can catch. The command goes on to its own exit status.
    public static func stderr(_ s: String) { try? FileHandle.standardError.write(contentsOf: Data((s + "\n").utf8)) }
    public static func say(_ s: String) { try? FileHandle.standardOutput.write(contentsOf: Data((s + "\n").utf8)) }

    /// Repo of `git remote get-url origin` in the working directory; no API call.
    public static func repoFromGit() -> String? {
        let r = CLIProcess.run("git", ["remote", "get-url", "origin"], timeout: 10)
        return r.status == 0 ? RepoResolver.parseRemote(r.out.trimmingCharacters(in: .whitespacesAndNewlines))?.slug : nil
    }

    /// `HEAD`, a branch or a short sha become a full sha when git knows it; otherwise the text is kept for prefix matching.
    static func resolveSHA(_ s: String) -> String {
        let r = CLIProcess.run("git", ["rev-parse", "--verify", "--quiet", s + "^{commit}"], timeout: 10)
        let full = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.status == 0 && full.count == 40 ? full : s
    }

    public static func main(_ args: [String]) -> Int32 {
        switch WaitArgParser.parse(args) {
        case .failure(.usage(let m)):
            stderr("waitboard: \(m)\n" + WaitArgParser.usageText)
            return WaitExit.usage
        case .success(let a):
            guard let repo = a.repo ?? repoFromGit() else {
                stderr("waitboard: cannot tell the repo (no --repo, and `git remote get-url origin` found no GitHub remote here)")
                return WaitExit.usage
            }
            let now = Date()
            var req = WaitRequest(kind: .run, repo: repo, createdAt: now, expiresAt: now.addingTimeInterval(a.timeout + 60))
            switch a.target {
            case .run(let id): req.kind = .run; req.run = id
            case .pr(let n): req.kind = .pr; req.pr = n
            case .sha(let s): req.kind = .sha; req.sha = resolveSHA(s).lowercased(); req.workflow = a.workflow
            }
            return wait(req, timeout: a.timeout)
        }
    }

    // MARK: the loop

    public static func wait(_ req: WaitRequest, timeout: TimeInterval, statePath: String = WaitFiles.statePath, store: WaitRequestStore = WaitRequestStore(),
                            readEvery: TimeInterval = 5, progressEvery: TimeInterval = 120, fallback: GHFallback = GHFallback()) -> Int32 {
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        var usingApp = true
        var requestWritten = false
        defer { if requestWritten { store.remove(id: req.id) } }
        let signals = [SIGINT, SIGTERM].map { sig -> DispatchSourceSignal in
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            s.setEventHandler { store.remove(id: req.id); exit(130) }
            s.resume()
            return s
        }
        _ = signals

        var lastProgress = Date.distantPast
        var lastHead: String?
        var fallbackAt = Date.distantPast
        var fallbackFailures = 0

        func emitProgress(_ text: String, now: Date) {
            guard now.timeIntervalSince(lastProgress) >= progressEvery else { return }
            lastProgress = now
            say(TerminalText.clean(text))
        }
        func degrade(_ reason: String) {
            guard usingApp else { return }
            usingApp = false
            stderr("waitboard: \(TerminalText.clean(reason)); polling GitHub with gh every \(Int(GHFallback.minimumInterval)) s instead")
        }

        // first look: is there an app that can serve this?
        if let st = WaitState.read(path: statePath) {
            if let pid = st.pid, kill(pid, 0) != 0, errno == ESRCH { degrade("the WaitBoard app is not running") }
            else if !st.isFresh() { degrade("WaitBoard state is \(WaitEvaluator.short(Date().timeIntervalSince(st.updatedAt))) old, so the app looks stuck") }
        } else {
            degrade("the WaitBoard app is not running (no state.json)")
        }
        if usingApp {
            do { try store.write(req); requestWritten = true } catch { degrade("could not write the request file (\(error.localizedDescription))") }
            #if os(macOS)
            if usingApp { DistributedNotificationCenter.default().postNotificationName(WaitFiles.notificationName, object: nil, userInfo: nil, deliverImmediately: true) }
            #endif
        }

        if usingApp, let src = WaitState.read(path: statePath)?.source, src.mode == "relay", let holder = src.holder, src.holderKind != "mac" {
            stderr("waitboard: following CI through \(TerminalText.clean(holder)) (relay)")
        }

        while true {
            let now = Date()
            var state: WaitState?
            if usingApp {
                if let st = WaitState.read(path: statePath) {
                    if let pid = st.pid, kill(pid, 0) != 0, errno == ESRCH { degrade("the WaitBoard app quit") }
                    else if !st.isFresh(now: now) { degrade("WaitBoard stopped updating state.json") }
                    else if !st.waits.contains(where: { $0.id == req.id }) && now.timeIntervalSince(start) > 45 { degrade("the WaitBoard app did not pick up the request") }
                    else { state = st }
                } else { degrade("state.json disappeared") }
            }
            if !usingApp, now.timeIntervalSince(fallbackAt) >= GHFallback.minimumInterval {
                fallbackAt = now
                switch fallback.fetch(req) {
                case .success(let st): state = st; fallbackFailures = 0
                case .failure(let e):
                    fallbackFailures += 1
                    stderr("waitboard: gh failed (\(fallbackFailures)/5): \(TerminalText.clean(e.message))")
                    if fallbackFailures >= 5 || e.fatal { say("waitboard: giving up, cannot read GitHub through gh"); return WaitExit.failure }
                }
            }
            if let st = state {
                switch WaitEvaluator.evaluate(req, state: st, now: now) {
                case .done(let code, let line):
                    say(TerminalText.clean(line))
                    return code
                case .pending(let text, let head):
                    if let h = head, let prev = lastHead, h != prev {
                        say(TerminalText.clean("waitboard: \(req.repo)#\(req.pr ?? 0) head changed \(shortSHA(prev)) -> \(shortSHA(h)); following the new head"))
                        lastProgress = .distantPast
                    }
                    if let h = head { lastHead = h }
                    emitProgress(text, now: now)
                }
            } else if lastProgress == .distantPast {
                lastProgress = now
                say(TerminalText.clean("waitboard: waiting for \(req.repo) \(req.kind.rawValue) \(req.run.map(String.init) ?? req.pr.map(String.init) ?? req.sha ?? "")"))
            }
            if Date() >= deadline {
                say(TerminalText.clean("waitboard: timed out after \(WaitEvaluator.short(timeout)) waiting for \(req.repo) \(req.kind.rawValue) \(req.run.map(String.init) ?? req.pr.map(String.init) ?? shortSHA(req.sha ?? ""))"))
                return WaitExit.timeout
            }
            let step = usingApp ? readEvery : min(readEvery, 1)
            Thread.sleep(forTimeInterval: min(step, max(0.1, deadline.timeIntervalSinceNow)))
        }
    }
}

/// The no-app path: one `gh api` request per 30 s at most (`gh run watch --interval 30` makes two per round: the run and its jobs).
public struct GHFallback {
    public static let minimumInterval: TimeInterval = 30
    public struct Failure: Error { public let message: String; public let fatal: Bool }
    var gh: (_ args: [String]) -> (status: Int32, out: String, err: String)

    public init(gh: @escaping ([String]) -> (status: Int32, out: String, err: String) = { CLIProcess.run("gh", $0, timeout: 60) }) { self.gh = gh }

    private func api(_ path: String) -> Result<Any, Failure> {
        let r = gh(["api", path])
        if r.status == 127 { return .failure(Failure(message: "gh is not installed", fatal: true)) }
        guard r.status == 0, let json = try? JSONSerialization.jsonObject(with: Data(r.out.utf8)) else {
            return .failure(Failure(message: r.err.isEmpty ? "exit \(r.status)" : String(r.err.prefix(200)), fatal: r.err.contains("auth login") || r.err.contains("HTTP 404")))
        }
        return .success(json)
    }

    /// The jobs request only happens for a finished, unsuccessful run (to name what failed).
    private func withFailedJobs(_ r: WaitState.Run) -> WaitState.Run {
        guard r.isComplete, RunTracker.isFailure(r.conclusion), case .success(let json) = api("repos/\(r.repo)/actions/runs/\(r.id)/jobs?per_page=100") else { return r }
        var c = r
        c.failedJobs = (((json as? [String: Any])?["jobs"] as? [[String: Any]]) ?? []).filter { RunTracker.isFailure($0["conclusion"] as? String) }.compactMap { $0["name"] as? String }
        return c
    }

    public func fetch(_ req: WaitRequest, now: Date = Date()) -> Result<WaitState, Failure> {
        var state = WaitState(updatedAt: now, pollInterval: GHFallback.minimumInterval)
        switch req.kind {
        case .run:
            guard let id = req.run else { return .failure(Failure(message: "no run id", fatal: true)) }
            switch api("repos/\(req.repo)/actions/runs/\(id)") {
            case .failure(let e): return .failure(e)
            case .success(let json):
                guard let o = json as? [String: Any], let r = RunTracker.parseRun(o, repo: req.repo) else { return .failure(Failure(message: "unexpected reply", fatal: false)) }
                state.runs = [withFailedJobs(r)]
            }
        case .sha:
            let sha = req.sha ?? ""
            let path = "repos/\(req.repo)/actions/runs?per_page=30" + (sha.count == 40 ? "&head_sha=\(sha)" : "")
            switch api(path) {
            case .failure(let e): return .failure(e)
            case .success(let json): state.runs = RunTracker.parseRuns(json, repo: req.repo).map(withFailedJobs)
            }
        case .pr:
            guard let n = req.pr, let repo = req.repoRef else { return .failure(Failure(message: "no PR number", fatal: true)) }
            let query = CheckQuery.build([.pr(repo, n)])
            let r = gh(["api", "graphql", "-f", "query=\(query)"])
            if r.status == 127 { return .failure(Failure(message: "gh is not installed", fatal: true)) }
            guard r.status == 0, let obj = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any], let data = obj["data"] as? [String: Any] else {
                return .failure(Failure(message: r.err.isEmpty ? "exit \(r.status)" : String(r.err.prefix(200)), fatal: r.err.contains("auth login")))
            }
            if let snap = CheckQuery.parse(data, targets: [.pr(repo, n)], now: now)[.pr(repo, n)], let e = RunTracker.prEntry(snap) { state.prs = [e] }
            else { state.waits = [WaitState.Ack(id: req.id, status: "notFound")] }
        }
        return .success(state)
    }
}
