// Where the GitHub token comes from. Engine and GitHubClient depend on this interface only; the token is never shared between devices.
import Foundation

public protocol GitHubTokenProvider {
    /// The current token, or nil when there is none (the client then reports `notLoggedIn`). Called again after a 401.
    func token() -> String?
}

/// A fine-grained personal access token pasted by the user: from `GH_TOKEN`, or a file named by `GH_TOKEN_FILE`, or given directly.
/// This is what the Linux agent uses in phase 1.
public struct PATTokenProvider: GitHubTokenProvider {
    private let literal: String?
    private let environment: [String: String]

    public init(token: String? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        literal = token; self.environment = environment
    }

    public func token() -> String? {
        if let t = literal?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        if let f = environment["GH_TOKEN_FILE"], !f.isEmpty, let s = try? String(contentsOfFile: f, encoding: .utf8) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        if let t = environment["GH_TOKEN"], !t.isEmpty { return t }
        return nil
    }
}

/// A GitHub App user token from the OAuth device flow (read-only, per device, revocable). Phase 2: iPhone and agents.
/// TODO(phase 2): request a device code, show the user code, poll for the token, refresh it, keep it in the Keychain.
public struct GitHubAppDeviceFlow: GitHubTokenProvider {
    public init() {}
    public func token() -> String? { nil }
}

extension GitHubClient {
    public convenience init(transport: HTTPTransport = URLSessionTransport(), tokens: GitHubTokenProvider, usage: UsageMeter = UsageMeter(),
                            baseURL: String = "https://api.github.com") {
        self.init(transport: transport, tokenSource: { tokens.token() }, usage: usage, baseURL: baseURL)
    }
}
