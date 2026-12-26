// A command run in the user's login shell, and the `gh` based token source.
import Foundation
import WaitBoardCore

public enum Shell {
    /// Run a command in the user's login shell so PATH matches their terminal (GUI apps get a minimal PATH).
    @discardableResult
    public static func run(_ command: String, timeout: TimeInterval = 8) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
        p.arguments = ["-lc", command]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

public struct GhCLIToken: GitHubTokenProvider {
    public init() {}
    public func token() -> String? { Self.token() }

    /// `GH_TOKEN` when set, otherwise `gh auth token`.
    public static func token() -> String? {
        if let t = ProcessInfo.processInfo.environment["GH_TOKEN"], !t.isEmpty { return t }
        let r = Shell.run("gh auth token")
        return r.status == 0 && !r.output.isEmpty ? r.output : nil
    }
}

extension GitHubClient {
    /// The client the Mac app and the CLI use: a token from `GH_TOKEN` or the `gh` CLI.
    /// `WB_GITHUB_API` points the client somewhere else (tests and the relay end-to-end run); unset, nothing changes.
    public static func gh(usage: UsageMeter = UsageMeter(), transport: HTTPTransport = URLSessionTransport()) -> GitHubClient {
        let env = ProcessInfo.processInfo.environment
        if let api = env["WB_GITHUB_API"], !api.isEmpty { return GitHubClient(transport: transport, tokens: PATTokenProvider(), usage: usage, baseURL: api) }
        return GitHubClient(transport: transport, tokens: GhCLIToken(), usage: usage)
    }
}
