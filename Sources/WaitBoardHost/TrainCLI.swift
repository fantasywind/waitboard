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

    public static func main(_ args: [String], statePath: String = WaitFiles.statePath, now: Date = Date()) -> Int32 {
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
        if json {
            let e = WaitJSON.encoder
            e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            print(String(decoding: (try? e.encode(trains)) ?? Data("[]".utf8), as: UTF8.self))
            return trains.isEmpty && repo != nil ? 1 : 0
        }
        guard !trains.isEmpty else {
            WaitCLI.stderr(repo.map { "waitboard: no merge train known for \($0)" } ?? "waitboard: no merge train repo is watched")
            return 1
        }
        trains.forEach { print(describe($0, now: now)) }
        return 0
    }

    static func ago(_ d: Date, now: Date) -> String { "\(WaitEvaluator.short(max(0, now.timeIntervalSince(d)))) ago" }

    /// Plain English lines an agent can read at a glance.
    public static func describe(_ t: WaitState.Train, now: Date) -> String {
        guard t.readable else { return "\(t.repo): cannot read the merge train (no access)" }
        var head = "\(t.repo): \(t.phase)"
        if let d = t.ciDone, let n = t.ciTotal, t.phase == "ci" { head += " (CI \(d)/\(n))" }
        if let l = t.membersMerged, let n = t.membersTotal, t.phase == "merging" { head += " (\(l)/\(n) merged)" }
        if t.stalled { head += "  STALLED: the integrator may have stopped" }
        var lines = [head]
        if let n = t.trainPR { lines.append("  train PR: #\(n)" + (t.trainURL.map { " \($0)" } ?? "")) }
        lines.append("  driver: \(t.driver ?? "unknown")")
        lines.append("  waiting: \(t.waiting)   removed: \(t.removed)")
        if let r = t.lastReleaseAt { lines.append("  last \(t.releaseIsDeploy ? "release" : "merge"): \(ago(r, now: now))") }
        if let a = t.lastActivityAt { lines.append("  last activity: \(ago(a, now: now))") }
        return lines.joined(separator: "\n")
    }
}
