// `waitboard status [--json]` and `waitboard runners [--json]`: what the app wrote to state.json. Reads a file; no API call, no network.
import Foundation
import WaitBoardCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum StatusCLI {
    public static let usageText = "usage: waitboard status [--json]\n       waitboard runners [--json]"
    public static let schemaVersion = 1

    /// A run of state.json plus what board-summary.json knows about it.
    @dynamicMemberLookup
    public struct Run: Codable, Equatable {
        public var run: WaitState.Run
        public var facts: BoardSummary.RunFacts
        public subscript<T>(dynamicMember path: KeyPath<WaitState.Run, T>) -> T { run[keyPath: path] }
        private enum CodingKeys: String, CodingKey { case queuePosition, estimatedStartAt, estimatedDoneAt, sessions }
        public init(run: WaitState.Run, facts: BoardSummary.RunFacts?) { self.run = run; self.facts = facts ?? BoardSummary.RunFacts(id: run.id) }
        public init(from decoder: Decoder) throws {
            run = try WaitState.Run(from: decoder)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            facts = BoardSummary.RunFacts(id: run.id, queuePosition: try c.decodeIfPresent(Int.self, forKey: .queuePosition),
                                          estimatedStartAt: try c.decodeIfPresent(Date.self, forKey: .estimatedStartAt),
                                          estimatedDoneAt: try c.decodeIfPresent(Date.self, forKey: .estimatedDoneAt),
                                          sessions: try c.decodeIfPresent([BoardSummary.SessionRef].self, forKey: .sessions) ?? [])
        }
        public func encode(to encoder: Encoder) throws {
            try run.encode(to: encoder)
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(facts.queuePosition, forKey: .queuePosition)
            try c.encode(facts.estimatedStartAt, forKey: .estimatedStartAt)
            try c.encode(facts.estimatedDoneAt, forKey: .estimatedDoneAt)
            try c.encode(facts.sessions, forKey: .sessions)
        }
    }

    public struct PR: Codable, Equatable {
        public var pr: WaitState.PR
        public var title: String?
        private enum CodingKeys: String, CodingKey { case title }
        public init(pr: WaitState.PR, title: String?) { self.pr = pr; self.title = title }
        public init(from decoder: Decoder) throws {
            pr = try WaitState.PR(from: decoder)
            title = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .title)
        }
        public func encode(to encoder: Encoder) throws {
            try pr.encode(to: encoder)
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(title, forKey: .title)
        }
    }

    /// The JSON `status --json` prints. Every key is always present (empty arrays, null) so a script can rely on the shape.
    public struct Report: Codable, Equatable {
        public struct Counts: Codable, Equatable {
            public var runsRunning: Int, runsFailed: Int, prsOpen: Int, failuresUnseen: Int, runnersBusy: Int, runnersTotal: Int, runnersQueued: Int
        }
        public var schemaVersion: Int
        public var updatedAt: Date
        public var appRunning: Bool
        public var fresh: Bool
        public var pollIntervalSeconds: Double
        public var mode: String
        public var holder: String?
        public var degraded: Bool
        public var counts: Counts
        public var rate: WaitState.Rate
        public var runs: [Run]
        public var prs: [PR]
        public var failures: [BoardSummary.Failure]
        public var trains: [WaitState.Train]
        public var runners: [BoardSummary.Runner]
    }

    public struct RunnersReport: Codable, Equatable {
        public var schemaVersion: Int
        public var updatedAt: Date
        public var appRunning: Bool
        public var fresh: Bool
        public var runners: [BoardSummary.Runner]
    }

    static func appRunning(_ s: WaitState) -> Bool {
        guard let pid = s.pid else { return false }
        return !(kill(pid, 0) != 0 && errno == ESRCH)
    }

    public static func report(_ s: WaitState, summary: BoardSummary?, now: Date) -> Report {
        let runners = summary?.runners ?? [], failures = summary?.failures ?? []
        let running = s.runs.filter { !$0.isComplete }.count
        let failed = s.runs.filter { $0.isComplete && RunTracker.isFailure($0.conclusion) }.count
        let facts = Dictionary((summary?.runs ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let titles = Dictionary((summary?.prs ?? []).map { ("\($0.repo)#\($0.number)".lowercased(), $0.title) }, uniquingKeysWith: { a, _ in a })
        return Report(
            schemaVersion: schemaVersion, updatedAt: s.updatedAt, appRunning: appRunning(s), fresh: s.isFresh(now: now), pollIntervalSeconds: s.pollInterval,
            mode: s.source?.mode ?? "standalone", holder: s.source?.holder, degraded: s.source?.degraded ?? false,
            counts: Report.Counts(runsRunning: running, runsFailed: failed, prsOpen: s.prs.filter(\.open).count, failuresUnseen: failures.filter { !$0.seen }.count,
                                  runnersBusy: runners.reduce(0) { $0 + $1.busy }, runnersTotal: runners.reduce(0) { $0 + $1.total }, runnersQueued: runners.reduce(0) { $0 + $1.queued }),
            rate: s.rate, runs: s.runs.map { Run(run: $0, facts: facts[$0.id]) }, prs: s.prs.map { PR(pr: $0, title: titles["\($0.repo)#\($0.number)".lowercased()]) },
            failures: failures, trains: s.trains, runners: runners)
    }

    static func encode<T: Encodable>(_ v: T) -> String {
        let e = WaitJSON.encoder
        e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return String(decoding: (try? e.encode(v)) ?? Data("{}".utf8), as: UTF8.self)
    }

    public static func main(_ args: [String], runners: Bool = false, statePath: String = WaitFiles.statePath, summaryPath: String = BoardSummary.path, now: Date = Date()) -> Int32 {
        var json = false
        for a in args {
            switch a {
            case "--json": json = true
            case "--help", "-h": print(usageText); return 0
            default: WaitCLI.stderr("waitboard: unknown option \(a)\n" + usageText); return WaitExit.usage
            }
        }
        guard let state = WaitState.read(path: statePath) else {
            WaitCLI.stderr("waitboard: no state file; start the WaitBoard app first")
            return 1
        }
        let summary = BoardSummary.read(path: summaryPath)
        if runners {
            if json { print(encode(RunnersReport(schemaVersion: schemaVersion, updatedAt: state.updatedAt, appRunning: appRunning(state), fresh: state.isFresh(now: now), runners: summary?.runners ?? []))); return 0 }
            guard let list = summary?.runners, !list.isEmpty else { print("no runner data received yet"); return 0 }
            list.forEach { print(describe($0)) }
            return 0
        }
        let r = report(state, summary: summary, now: now)
        if json { print(encode(r)); return 0 }
        print(TerminalText.clean("mode: \(r.mode)\(r.holder.map { " (holder \($0))" } ?? "")\(r.degraded ? ", degraded" : "")"))
        print("app: \(r.appRunning ? "running" : "not running"), state \(WaitEvaluator.short(max(0, now.timeIntervalSince(r.updatedAt)))) old\(r.fresh ? "" : " (stale)")")
        print("runs: \(r.counts.runsRunning) running, \(r.counts.runsFailed) failed   PRs open: \(r.counts.prsOpen)")
        print("unseen failures: \(r.counts.failuresUnseen)")
        r.failures.filter { !$0.seen }.forEach { print("  " + TerminalText.clean("\($0.key)  \($0.title): \($0.detail)")) }
        print(TerminalText.clean(runnersLine(r)))
        return 0
    }

    /// Never "0/0": without data the line says so, and old data says since when and why.
    static func runnersLine(_ r: Report) -> String {
        let note = r.runners.first { $0.problem != nil }.map { staleNote($0) } ?? ""
        if r.counts.runnersTotal == 0 {
            let queued = r.counts.runnersQueued > 0 ? ", \(r.counts.runnersQueued) queued" : ""
            if !note.isEmpty { return "runners: unknown\(queued)\(note)" }
            return r.runners.contains { $0.accessDenied } ? "runners: no access to the runner list\(queued)" : "runners: unknown (no runner data received yet)\(queued)"
        }
        return "runners: \(r.counts.runnersBusy)/\(r.counts.runnersTotal) busy, \(r.counts.runnersQueued) queued\(note)"
    }

    static func staleNote(_ r: BoardSummary.Runner) -> String {
        guard let problem = r.problem else { return "" }
        guard let at = r.asOf else { return " (\(r.org): \(problem))" }
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return " (\(r.org) as of \(f.string(from: at)): \(problem))"
    }

    static func describe(_ r: BoardSummary.Runner) -> String {
        if r.problem != nil, r.total == 0 { return TerminalText.clean("\(r.org): runner list unavailable\(staleNote(r))") }
        if r.accessDenied { return TerminalText.clean("\(r.org): no access to the runner list" + (r.queued > 0 ? ", \(r.queued) queued" : "")) }
        var line = "\(r.org) \(r.arch): \(r.busy)/\(r.total) busy"
        if r.queued > 0 { line += ", \(r.queued) queued (oldest \(WaitEvaluator.short(r.oldestWaitSeconds)))" }
        return TerminalText.clean(line + staleNote(r))
    }
}
