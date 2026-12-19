// The one place that decides which UserDefaults and which Keychain service the app uses. A run with its own data directory (`WB_DATA_DIR`:
// measuring instances, tests, the relay end-to-end run) gets a defaults suite and a Keychain service of its own, so it can neither read nor
// change the settings and relay identity of the installed app.
import Foundation

public enum Defaults {
    /// Empty for a normal run, otherwise a short name that is stable for one data directory.
    public static func isolation(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        guard let dir = environment["WB_DATA_DIR"], !dir.isEmpty else { return "" }
        // FNV-1a: stable across launches (Hasher is seeded per process)
        var h: UInt64 = 0xcbf29ce484222325
        for b in dir.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return "iso-" + String(h, radix: 16)
    }

    /// The preferences domain of WaitBoard.app. `waitboard-agent --mac-host` reads and writes it too (`useAppDomain`), so the app's settings are the agent's settings.
    public static let appDomain = "io.github.fantasywind.waitboard"

    /// Set once by the agent at start-up: outside an isolated run `.standard` of a command line tool is a domain of its own, not the app's.
    public static var useAppDomain = false

    /// `.standard` for a normal run (the app's domain for the agent), a suite named after the isolation otherwise.
    public static func suite(environment: [String: String] = ProcessInfo.processInfo.environment) -> UserDefaults {
        let iso = isolation(environment: environment)
        if iso.isEmpty { return useAppDomain ? (UserDefaults(suiteName: appDomain) ?? .standard) : .standard }
        return UserDefaults(suiteName: appDomain + "." + iso) ?? .standard
    }

    public static var store: UserDefaults { suite() }

    /// Prefix for Keychain service names ("" for a normal run).
    public static func keychainPrefix(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let iso = isolation(environment: environment)
        return iso.isEmpty ? "" : "wb-" + iso + " "
    }
}
