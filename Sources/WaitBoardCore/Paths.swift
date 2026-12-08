// Where WaitBoard keeps its files. macOS is exactly where 0.5.0 put them; iOS sets `dataDirOverride` to its app group container;
// Linux (the agent) uses WB_DATA_DIR, default /data.
import Foundation

public enum Paths {
    /// Set once at start-up by hosts that have no fixed location (iOS app group container, tests).
    public static var dataDirOverride: String?

    public static var dataDir: String {
        if let o = dataDirOverride { return o }
        // opt-in on every platform: tests and the relay end-to-end run use a data directory of their own
        if let e = ProcessInfo.processInfo.environment["WB_DATA_DIR"], !e.isEmpty { return e }
        #if os(macOS)
        return homeDirectory + "/Library/Application Support/WaitBoard"
        #else
        if let e = ProcessInfo.processInfo.environment["WB_DATA_DIR"], !e.isEmpty { return e }
        return "/data"
        #endif
    }

    public static var logDir: String {
        #if os(macOS)
        if dataDirOverride == nil, ProcessInfo.processInfo.environment["WB_DATA_DIR"]?.isEmpty ?? true { return homeDirectory + "/Library/Logs/WaitBoard" }
        #endif
        return dataDir + "/logs"
    }
}
