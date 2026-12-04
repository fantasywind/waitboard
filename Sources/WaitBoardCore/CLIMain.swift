// Subcommands of the `waitboard` command line tool (main.swift hands over everything after --cli).
import Foundation

public enum CLIMain {
    public static let usage = """
    waitboard wait ...        wait for CI without polling the GitHub API (see `waitboard wait --help`)
    """

    public static func main(_ args: [String]) -> Int32 {
        guard let cmd = args.first else { FileHandle.standardError.write(Data((usage + "\n").utf8)); return WaitExit.usage }
        switch cmd {
        case "wait":
            if args.contains("--help") || args.contains("-h") { print(WaitArgParser.usageText); return 0 }
            return WaitCLI.main(Array(args.dropFirst()))
        case "--version", "version":
            print(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"); return 0
        case "--help", "-h", "help":
            print(usage); return 0
        default:
            FileHandle.standardError.write(Data(("waitboard: unknown command \(cmd)\n" + usage + "\n").utf8)); return WaitExit.usage
        }
    }
}
