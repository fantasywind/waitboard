// Wiring for messages to Claude sessions: the real process runner, the claude lookup, the log file and the settings text.
import Foundation
import WaitBoardCore

enum SessionNotify {
    static let workDir = homeDirectory + "/Library/Caches/WaitBoard/notify"
    static let logPath = homeDirectory + "/Library/Logs/WaitBoard/notify.log"

    static func claudePath() -> String? {
        ClaudeLocator.find(pathEnv: ProcessInfo.processInfo.environment["PATH"])
    }

    static func dispatcher(store: SessionNoticeStore) -> SessionDispatcher {
        SessionDispatcher(runner: SystemProcessRunner(), store: store, locate: claudePath, workDir: workDir,
                          environment: environment(), log: appendLog)
    }

    /// PATH keeps the folders claude may need even when the app was started from the Dock with a short PATH.
    static func environment() -> [String: String] {
        var env = SessionDispatcher.childEnvironment(from: ProcessInfo.processInfo.environment)
        let extra = [homeDirectory + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        env["PATH"] = ((env["PATH"] ?? "").split(separator: ":").map(String.init) + extra).joined(separator: ":")
        return env
    }

    static func appendLog(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (logPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let text = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        if let h = FileHandle(forWritingAtPath: logPath) {
            h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close()
        } else {
            try? text.write(toFile: logPath, atomically: true, encoding: .utf8)
        }
    }

    static func info(_ d: SessionDispatcher?) -> (path: String?, last: String) {
        let path = claudePath()
        guard let last = d?.status.last else { return (path, L("Nothing sent yet")) }
        let ago = Fmt.ago(Date().timeIntervalSince(last.at))
        switch last.result {
        case .sent(let name): return (path, LF("Sent to %@", name) + " · " + ago)
        case .skipped(let why): return (path, LF("Skipped: %@", why) + " · " + ago)
        case .failed(let why): return (path, LF("Failed: %@", why) + " · " + ago)
        }
    }

    /// `WaitBoard --notify-test <session name>`: sends one made-up event through the real path and exits with 0 when it was sent.
    static func runTest(name: String) -> Never {
        let runner = SystemProcessRunner()
        guard let claude = claudePath() else { print("claude not found"); exit(2) }
        let listed = runner.run(claude, ["agents", "--json", "--all"], cwd: workDir, env: environment(), timeout: 30)
        guard let agent = AgentInfo.parse(listed.output)?.first(where: { $0.name == name }) else { print("no session named \(name)"); exit(3) }
        let event = SessionEvent(kind: .ciFailed, prKey: "example/notify-test#1", sha: "0000000", url: "https://github.com/example/notify-test/pull/1",
                                 sessionIDs: [agent.id], failedNames: ["lint", "unit tests"], runURL: "https://github.com/example/notify-test/actions/runs/1")
        let store = MemoryNoticeStore()
        let d = SessionDispatcher(runner: runner, store: store, locate: { claude }, workDir: workDir, environment: environment(), log: { print($0) })
        let started = Date()
        let result = d.perform(SessionBatch(prKey: event.prKey, events: [event]))
        print("result:", result, String(format: "%.1f s", Date().timeIntervalSince(started)))
        if case .sent = result { exit(0) } else { exit(1) }
    }
}
