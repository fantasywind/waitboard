// Subcommands of the `waitboard` command line tool (main.swift hands over everything after --cli).
import Foundation

public enum CLIMain {
    public static let usage = """
    waitboard wait ...        wait for CI without polling the GitHub API (see `waitboard wait --help`)
    waitboard train [--repo owner/name]   merge train status per repo: driver, stage, who waits, stalled (reads the app's state file, no API call)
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
            print(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"); return 0
        case "--help", "-h", "help":
            print(usage); return 0
        default:
            FileHandle.standardError.write(Data(("waitboard: unknown command \(cmd)\n" + usage + "\n").utf8)); return WaitExit.usage
        }
    }
}
