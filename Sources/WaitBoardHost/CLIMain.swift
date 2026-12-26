// Subcommands of the `waitboard` command line tool (main.swift hands over everything after --cli).
import Foundation
import WaitBoardCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum CLIMain {
    public static let usage = """
    waitboard wait ...        wait for CI without polling the GitHub API (see `waitboard wait --help`)
    waitboard train [--repo owner/name]   merge train status per repo: driver, stage, who waits, stalled (reads the app's state file, no API call)
    waitboard status [--json]   board summary: runs, PRs, unseen failures, trains, runners (reads the app's state file, no API call)
    waitboard runners [--json]   runner groups: busy, total, queued, oldest wait (reads the app's state file, no API call)
    waitboard history --json [--range 1h|24h|7d|30d]   time series of runs, waits, runners and trains (reads local history, no API call)
    waitboard ack --all | <failure-key>...   mark failed CI rows as seen (the app applies it within seconds)
    waitboard rerun <run-id> [--repo owner/name] [--failed|--all] [--job <job-id>] [--json] [--dry-run]   rerun CI (failed jobs by default)
    waitboard cancel <run-id> [--repo owner/name] [--json] [--dry-run]   cancel a run that is going
    waitboard failure <run-id> [--repo owner/name] [--json] [--dry-run]   failed jobs, steps and the end of their logs
    waitboard watch add|remove owner/name   start or stop watching a repo (the app applies it within seconds)
    waitboard notify-session <session-id> <message> [--title text]   ask the app to show a notification about a Claude Code session
    waitboard relay status [--json]   relay mode: this device, who polls, last view age (reads the app's files, no network)
    waitboard shadow [--json] [--diffs N]   shadow mode: how the TypeScript engine compares with this one (reads the app's files, no network)
    waitboard daemon install|uninstall|status [--json]   the LaunchAgent that polls GitHub for this Mac (waitboard-agent run --mac-host)
    waitboard hook pre|post   Claude Code hook entry (reads the hook JSON on stdin)
    waitboard hook-mode [off|guide|wrap]   show or set what the hooks do (default wrap)
    """

    public static func main(_ args: [String]) -> Int32 {
        guard let cmd = args.first else { FileHandle.standardError.write(Data((usage + "\n").utf8)); return WaitExit.usage }
        switch cmd {
        case "wait":
            if args.contains("--help") || args.contains("-h") { print(WaitArgParser.usageText); return 0 }
            return WaitCLI.main(Array(args.dropFirst()))
        case "train":
            return TrainCLI.main(Array(args.dropFirst()))
        case "status":
            return StatusCLI.main(Array(args.dropFirst()))
        case "runners":
            return StatusCLI.main(Array(args.dropFirst()), runners: true)
        case "history":
            return HistoryCLI.main(Array(args.dropFirst()))
        case "ack":
            return AckCLI.main(Array(args.dropFirst()))
        case "rerun", "cancel", "failure":
            return RunCLI.main(cmd, Array(args.dropFirst()))
        case "watch":
            return WatchCLI.main(Array(args.dropFirst()))
        case "notify-session":
            return NotifySessionCLI.main(Array(args.dropFirst()))
        case "shadow":
            return ShadowCLI.main(Array(args.dropFirst()))
        case "daemon":
            return DaemonCLI.main(Array(args.dropFirst()))
        case "relay":
            return RelayStatusCLI.main(Array(args.dropFirst()))
        case "hook":
            let phase = args.dropFirst().first ?? "pre"
            let input = FileHandle.standardInput.readDataToEndOfFile()
            let mode = HookMode.current
            let bin = ProcessInfo.processInfo.environment["WAITBOARD_BIN"] ?? "waitboard"
            if let out = phase == "post" ? HookRewriter.post(input: input, mode: mode) : HookRewriter.pre(input: input, mode: mode, binary: bin) { print(out) }
            return 0
        case "hook-mode":
            guard let v = args.dropFirst().first else { print(HookMode.current.rawValue); return 0 }
            guard let m = HookMode(rawValue: v) else { FileHandle.standardError.write(Data("waitboard: hook-mode is off, guide or wrap\n".utf8)); return WaitExit.usage }
            do { try HookMode.save(m); print(m.rawValue); return 0 } catch { FileHandle.standardError.write(Data("waitboard: cannot save: \(error.localizedDescription)\n".utf8)); return 1 }
        case "usage":   // not in the help text: a measuring aid
            return UsageReport.main(Array(args.dropFirst()))
        case "--version", "version":
            print(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? waitBoardVersion); return 0
        case "--help", "-h", "help":
            print(usage); return 0
        default:
            FileHandle.standardError.write(Data(("waitboard: unknown command \(cmd)\n" + usage + "\n").utf8)); return WaitExit.usage
        }
    }
}
