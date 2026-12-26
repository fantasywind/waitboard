// `waitboard train [--repo owner/name] [--json]`: the merge train summary the app wrote to state.json. Reads a file; no API call.
import Foundation
import WaitBoardCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum TrainCLI {
    public static let usageText = "usage: waitboard train [--repo owner/name] [--json]"

    public static func main(_ args: [String], statePath: String = WaitFiles.statePath, summaryPath: String = BoardSummary.path, now: Date = Date()) -> Int32 {
        var repo: String?
        var json = false
        var rest = args[...]
        while let a = rest.popFirst() {
            switch a {
            case "--repo": guard let v = rest.popFirst() else { WaitCLI.stderr("waitboard: --repo needs owner/name\n" + usageText); return WaitExit.usage }; repo = v
            case "--json": json = true
            case "--help", "-h": print(usageText); return 0
            default: WaitCLI.stderr("waitboard: unknown option \(a)\n" + usageText); return WaitExit.usage
            }
        }
        guard let state = WaitState.read(path: statePath) else {
            WaitCLI.stderr("waitboard: no state file; start the WaitBoard app first")
            return 1
        }
        if let pid = state.pid, kill(pid, 0) != 0, errno == ESRCH { WaitCLI.stderr("waitboard: note: the WaitBoard app is not running; this is its last state") }
        else if !state.isFresh(now: now) { WaitCLI.stderr("waitboard: note: state is \(WaitEvaluator.short(now.timeIntervalSince(state.updatedAt))) old") }
        let trains = state.trains.filter { repo == nil || $0.repo.lowercased() == repo!.lowercased() }
        let summary = BoardSummary.read(path: summaryPath)
        let estimates = Dictionary(summary?.trains.map { ($0.repo.lowercased(), $0) } ?? [], uniquingKeysWith: { a, _ in a })
        let details = Dictionary(summary?.details?.map { ($0.repo.lowercased(), $0) } ?? [], uniquingKeysWith: { a, _ in a })
        if json {
            print(jsonText(trains, estimates: estimates, details: details))
            return trains.isEmpty && repo != nil ? 1 : 0
        }
        guard !trains.isEmpty else {
            WaitCLI.stderr(repo.map { "waitboard: no merge train known for \($0)" } ?? "waitboard: no merge train repo is watched")
            return 1
        }
        trains.forEach { print(describe($0, now: now, estimate: estimates[$0.repo.lowercased()])) }
        return 0
    }

    /// The trains as JSON. Each carries `estimateSeconds` and `estimatedDoneAt` (null when the departure log has nothing to base them on)
    /// and, when the app wrote them, the keys of `TrainDetail` (PR lists, checks, recent trips).
    static func jsonText(_ trains: [WaitState.Train], estimates: [String: BoardSummary.TrainEstimate], details: [String: TrainDetail] = [:]) -> String {
        let e = WaitJSON.encoder
        let iso = ISO8601DateFormatter()
        let rows: [[String: Any]] = trains.map { t in
            var o = ((try? e.encode(t)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
            let est = estimates[t.repo.lowercased()]
            o["estimateSeconds"] = est?.estimateSeconds ?? NSNull()
            o["estimatedDoneAt"] = est?.estimatedDoneAt.map { iso.string(from: $0) } ?? NSNull()
            if let d = details[t.repo.lowercased()], let extra = (try? e.encode(d)).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] {
                o.merge(extra) { own, _ in own }
            }
            return o
        }
        let data = (try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    static func ago(_ d: Date, now: Date) -> String { "\(WaitEvaluator.short(max(0, now.timeIntervalSince(d)))) ago" }

    /// Plain English lines an agent can read at a glance.
    public static func describe(_ t: WaitState.Train, now: Date, estimate: BoardSummary.TrainEstimate? = nil) -> String {
        guard t.readable else { return TerminalText.clean("\(t.repo): cannot read the merge train (no access)") }
        var head = "\(t.repo): \(t.phase)"
        if let d = t.ciDone, let n = t.ciTotal, t.phase == "ci" { head += " (CI \(d)/\(n))" }
        if let l = t.membersMerged, let n = t.membersTotal, t.phase == "merging" { head += " (\(l)/\(n) merged)" }
        if t.stalled { head += "  STALLED: the integrator may have stopped" }
        var lines = [head]
        if let n = t.trainPR { lines.append("  train PR: #\(n)" + (t.trainURL.map { " \($0)" } ?? "")) }
        lines.append("  driver: \(t.driver ?? "unknown")")
        lines.append("  waiting: \(t.waiting)   removed: \(t.removed)")
        if let r = t.lastReleaseAt { lines.append("  last \(t.releaseIsDeploy ? "release" : "merge"): \(ago(r, now: now))") }
        if let est = estimate {
            lines.append("  usual trip: \(WaitEvaluator.short(est.estimateSeconds))" + (est.estimatedDoneAt.map { $0 > now ? ", expected in \(WaitEvaluator.short($0.timeIntervalSince(now)))" : ", past the usual time" } ?? ""))
        }
        if let a = t.lastActivityAt { lines.append("  last activity: \(ago(a, now: now))") }
        return lines.map(TerminalText.clean).joined(separator: "\n")
    }
}
