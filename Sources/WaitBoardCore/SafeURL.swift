// The only gate between a URL that came from GitHub data (or from a relay view) and `NSWorkspace.open`: https, on github.com or one of its subdomains, or on a
// GitHub Enterprise host the user configured. A relay view is untrusted input, so anything else is refused and logged instead of being handed to the system.
import Foundation

public enum SafeURL {
    /// GitHub Enterprise hosts the user set (`UserDefaults` key `gheHosts`, or `WB_GHE_HOSTS` comma separated). Matched exactly, case-insensitively.
    public static func configuredHosts(defaults: UserDefaults = Defaults.store, environment: [String: String] = ProcessInfo.processInfo.environment) -> Set<String> {
        let fromDefaults = defaults.stringArray(forKey: "gheHosts") ?? []
        let fromEnv = (environment["WB_GHE_HOSTS"] ?? "").split(separator: ",").map(String.init)
        return Set((fromDefaults + fromEnv).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    /// The URL to open, or nil. Only `https`, no credentials in the URL, port 443 or none, an ASCII host that is `github.com`, ends in `.github.com`, or is one of
    /// `extraHosts`.
    public static func check(_ text: String?, extraHosts: Set<String> = []) -> URL? {
        guard let text, let c = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), c.scheme?.lowercased() == "https",
              c.user == nil, c.password == nil, c.port == nil || c.port == 443, let host = c.host?.lowercased(),
              host.utf8.allSatisfy({ $0 < 0x80 }), host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty }) else { return nil }
        let allowed = host == "github.com" || host.hasSuffix(".github.com") || extraHosts.contains(host)
        guard allowed else { return nil }
        return c.url
    }

    /// Called with the scheme and host (never the path or query) of every refused URL.
    public static var onRefused: (String) -> Void = { UsageLog.append("\(ISO8601DateFormatter().string(from: Date())) refused-url \($0)", to: Paths.logDir + "/security.log") }

    static func loggable(_ s: String?) -> String { LogSafe.clean(s) }

    /// `check`, and a log line when the answer is nil.
    public static func open(_ text: String?, extraHosts: Set<String> = configuredHosts()) -> URL? {
        guard let text, !text.isEmpty else { return nil }
        if let url = check(text, extraHosts: extraHosts) { return url }
        let c = URLComponents(string: text)
        onRefused("\(loggable(c?.scheme))://\(loggable(c?.host))")
        return nil
    }
}
