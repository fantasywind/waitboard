// `waitboard daemon install|uninstall|status [--json]`: the LaunchAgent that runs `waitboard-agent run --mac-host`.
// Every launchctl call goes through the program named by WB_LAUNCHCTL. Under test an unset WB_LAUNCHCTL is refused, so a test can never reach the real one.
import Foundation
import WaitBoardCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum DaemonCLI {
    public static let label = "com.waitboard.agent"
    public static let usageText = "usage: waitboard daemon install [--agent <path>] | uninstall | restart | status [--json]"

    public struct Environment {
        public var launchctlOverride: String?
        public var launchAgentsDir: String
        public var uid: UInt32
        public var underTest: Bool
        public var agentBinary: String?
        public var logDir: String
        public var presencePath: String
        public var lockPath: String
        /// WB_LAUNCH_AGENTS_DIR was set (a test must never fall back to the real directory).
        public var launchAgentsDirExplicit: Bool
        /// The data directory (`relay-identity.json.in-keychain` and `.pending-destroy` live in it): how `uninstall` learns that the agent holds this Mac's relay identity,
        /// without asking the Keychain.
        public var supportDir: String
        /// Where `uninstall` says what it leaves behind.
        public var warn: (String) -> Void = { WaitCLI.stderr($0 + "\n") }
        public init(launchctlOverride: String?, launchAgentsDir: String, uid: UInt32, underTest: Bool, agentBinary: String?, logDir: String,
                    presencePath: String = MacHost.presencePath, lockPath: String = MacHost.lockPath, launchAgentsDirExplicit: Bool = true, supportDir: String = MacHost.supportDir) {
            self.lockPath = lockPath; self.launchAgentsDirExplicit = launchAgentsDirExplicit; self.supportDir = supportDir
            self.launchctlOverride = launchctlOverride; self.launchAgentsDir = launchAgentsDir; self.uid = uid; self.underTest = underTest
            self.agentBinary = agentBinary; self.logDir = logDir; self.presencePath = presencePath
        }

        public static func current(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Environment {
            let nonEmpty: (String?) -> String? = { $0.flatMap { $0.isEmpty ? nil : $0 } }
            return Environment(
                launchctlOverride: nonEmpty(env["WB_LAUNCHCTL"]),
                launchAgentsDir: nonEmpty(env["WB_LAUNCH_AGENTS_DIR"]) ?? realLaunchAgentsDir,
                uid: getuid(),
                underTest: isUnderTest(env),
                agentBinary: nonEmpty(env["WB_AGENT_BIN"]),
                logDir: Paths.logDir,
                launchAgentsDirExplicit: nonEmpty(env["WB_LAUNCH_AGENTS_DIR"]) != nil)
        }

        /// The explicit flag `WB_TEST=1` (set by every test target and helper); an XCTest process counts as well.
        public static func isUnderTest(_ env: [String: String]) -> Bool {
            env["WB_TEST"] == "1" || env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil || NSClassFromString("XCTestCase") != nil
        }

        public var plistPath: String { launchAgentsDir + "/" + DaemonCLI.label + ".plist" }
        public var domain: String { "gui/\(uid)" }
    }

    public static var realLaunchAgentsDir: String { homeDirectory + "/Library/LaunchAgents" }

    public enum Failure: Error, Equatable { case launchctlRefused, agentNotFound(String), launchctlFailed(String) }

    /// The launchctl to run: the override, or /bin/launchctl outside tests. Under test with no override: refused.
    public static func launchctlPath(_ e: Environment) throws -> String {
        if e.underTest {
            // under test everything must be a stand-in: the launchctl, and a LaunchAgents directory that is not the real one
            guard let o = e.launchctlOverride, e.launchAgentsDirExplicit,
                  URL(fileURLWithPath: o).resolvingSymlinksInPath().path != "/bin/launchctl",
                  URL(fileURLWithPath: e.launchAgentsDir).resolvingSymlinksInPath().path != URL(fileURLWithPath: realLaunchAgentsDir).resolvingSymlinksInPath().path
            else { throw Failure.launchctlRefused }
            return o
        }
        return e.launchctlOverride ?? "/bin/launchctl"
    }

    @discardableResult
    static func runLaunchctl(_ e: Environment, _ args: [String]) throws -> (status: Int32, output: String) {
        let path = try launchctlPath(e)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out; p.standardError = out; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { throw Failure.launchctlFailed(error.localizedDescription) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func plist(agent: String, logDir: String) -> String {
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;") }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key>
            <array><string>\(esc(agent))</string><string>run</string><string>--mac-host</string></array>
            <key>RunAtLoad</key><true/>
            <key>KeepAlive</key><true/>
            <key>ProcessType</key><string>Background</string>
            <key>StandardOutPath</key><string>\(esc(logDir))/agent.log</string>
            <key>StandardErrorPath</key><string>\(esc(logDir))/agent.log</string>
        </dict>
        </plist>

        """
    }

    static func resolveAgent(_ e: Environment, explicit: String?) -> String? {
        // an explicit path is taken as given: a typo must not fall back to another binary
        if let x = explicit { return FileManager.default.isExecutableFile(atPath: x) ? x : nil }
        var candidates: [String] = []
        if let b = e.agentBinary { candidates.append(b) }
        let exe = URL(fileURLWithPath: CommandLine.arguments.first ?? "").resolvingSymlinksInPath().deletingLastPathComponent().path
        candidates.append(exe + "/waitboard-agent")
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func install(_ e: Environment, agent explicit: String?) throws {
        _ = try launchctlPath(e)   // refuse before touching anything
        guard let agent = resolveAgent(e, explicit: explicit) else { throw Failure.agentNotFound(explicit ?? "waitboard-agent") }
        try FileManager.default.createDirectory(atPath: e.launchAgentsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: e.logDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data(plist(agent: agent, logDir: e.logDir).utf8).write(to: URL(fileURLWithPath: e.plistPath), options: .atomic)
        // an older copy is replaced: bootout first (it fails when nothing is loaded, which is fine)
        _ = try runLaunchctl(e, ["bootout", "\(e.domain)/\(label)"])
        let r = try runLaunchctl(e, ["bootstrap", e.domain, e.plistPath])
        guard r.status == 0 else { throw Failure.launchctlFailed(r.output) }
    }

    /// Starts the agent again: `kickstart -k` when launchd has it loaded (the running process is replaced), `bootstrap` when only the plist is there.
    public static func restart(_ e: Environment) throws {
        _ = try launchctlPath(e)
        guard FileManager.default.fileExists(atPath: e.plistPath) else { throw Failure.agentNotFound(label) }
        let loaded = try runLaunchctl(e, ["print", "\(e.domain)/\(label)"]).status == 0
        let r = try runLaunchctl(e, loaded ? ["kickstart", "-k", "\(e.domain)/\(label)"] : ["bootstrap", e.domain, e.plistPath])
        guard r.status == 0 else { throw Failure.launchctlFailed(r.output) }
    }

    /// The identity file's marker and the pending-removal state: the files `AgentIdentityStore` writes (no secret in them) to say the identity of this Mac lives in the agent's Keychain items.
    static func agentHoldsIdentity(_ e: Environment) -> Bool {
        ["relay-identity.json.in-keychain", "relay-identity.json.pending-destroy"].contains { FileManager.default.fileExists(atPath: e.supportDir + "/" + $0) }
    }

    /// What `uninstall` tells a user whose relay identity is in the agent's Keychain item, or nil when it is not.
    public static func identityWarning(_ e: Environment) -> String? {
        guard agentHoldsIdentity(e) else { return nil }
        return """
        waitboard: this Mac's relay identity is kept in the Keychain item com.waitboard.relay.identity, which belongs to the background service. Uninstalling the service does not remove it, \
        and nothing will run this Mac's part of the relay any more.
        To leave the relay properly, do it before uninstalling: Settings > Devices > Leave in WaitBoard while the service runs. Afterwards (the service is gone) \
        `/Applications/WaitBoard.app/Contents/Resources/bin/waitboard-agent relay reset` removes the keys, and an owner device should revoke this Mac.
        Removing the cask with `brew uninstall --zap --cask waitboard` deletes the Keychain items as well.
        """
    }

    public static func uninstall(_ e: Environment) throws {
        if let w = identityWarning(e) { e.warn(w) }
        _ = try launchctlPath(e)
        _ = try runLaunchctl(e, ["bootout", "\(e.domain)/\(label)"])
        try? FileManager.default.removeItem(atPath: e.plistPath)
    }

    public struct Status: Codable, Equatable {
        public var installed: Bool
        public var loaded: Bool
        public var agentAlive: Bool
        public var agentPid: Int32?
        public var plistPath: String
    }

    public static func status(_ e: Environment, now: Date = Date()) throws -> Status {
        let installed = FileManager.default.fileExists(atPath: e.plistPath)
        let loaded = try runLaunchctl(e, ["print", "\(e.domain)/\(label)"]).status == 0
        let presence = AgentPresence.read(path: e.presencePath)
        let polling = AgentLock.isHeld(path: e.lockPath)
        // in relay mode an agent that follows another device holds no poller lock, only the relay's: it is running all the same
        let relayPid = polling ? nil : relayAgentPid(supportDir: (e.lockPath as NSString).deletingLastPathComponent)
        return Status(installed: installed, loaded: loaded, agentAlive: polling || relayPid != nil, agentPid: polling ? presence?.pid : relayPid, plistPath: e.plistPath)
    }

    private struct RelayOwnerFile: Decodable { let owner: String; let pid: Int32 }

    static func relayAgentPid(supportDir: String) -> Int32? {
        guard AgentLock.isHeld(path: supportDir + "/relay-owner.lock"), let data = FileManager.default.contents(atPath: supportDir + "/relay-owner.json"),
              let owner = try? JSONDecoder().decode(RelayOwnerFile.self, from: data), owner.owner == "agent" else { return nil }
        return owner.pid
    }

    public static func main(_ args: [String], environment: Environment = .current(), now: Date = Date()) -> Int32 {
        guard let sub = args.first else { WaitCLI.stderr(usageText); return WaitExit.usage }
        let rest = Array(args.dropFirst())
        do {
            switch sub {
            case "install":
                var agent: String?
                var it = rest.makeIterator()
                while let a = it.next() {
                    if a == "--agent" { agent = it.next() } else { WaitCLI.stderr("waitboard: unknown option \(a)\n" + usageText); return WaitExit.usage }
                }
                try install(environment, agent: agent)
                print("installed \(label)"); return 0
            case "restart":
                try restart(environment)
                print("restarted \(label)"); return 0
            case "uninstall":
                try uninstall(environment)
                print("uninstalled \(label)"); return 0
            case "status":
                let s = try status(environment, now: now)
                if rest.contains("--json") {
                    print(String(decoding: try WaitJSON.encoder.encode(s), as: UTF8.self))
                } else {
                    print("installed \(s.installed ? "yes" : "no"), loaded \(s.loaded ? "yes" : "no"), agent \(s.agentAlive ? "running (pid \(s.agentPid ?? 0))" : "not running")")
                }
                return 0
            case "--help", "-h": print(usageText); return 0
            default: WaitCLI.stderr("waitboard: unknown daemon command \(sub)\n" + usageText); return WaitExit.usage
            }
        } catch Failure.launchctlRefused {
            WaitCLI.stderr("waitboard: under test WB_LAUNCHCTL and WB_LAUNCH_AGENTS_DIR must both be set to stand-ins; refusing"); return 1
        } catch Failure.agentNotFound(let p) {
            WaitCLI.stderr("waitboard: cannot find the agent executable (\(p)); pass --agent <path> or set WB_AGENT_BIN"); return 1
        } catch Failure.launchctlFailed(let m) {
            WaitCLI.stderr("waitboard: launchctl failed: \(m)"); return 1
        } catch {
            WaitCLI.stderr("waitboard: \(error.localizedDescription)"); return 1
        }
    }
}
