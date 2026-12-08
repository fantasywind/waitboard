// The cloud agent from the owner device's side (relay DESIGN 8.3): the trust statement, enrolling the agent (keys made here, a vault wrap, an owner signed
// approval and the bundle the relay seals), its status, and disabling it with a vault rotation. The agent itself is the relay's CloudAgent Durable Object.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
import WaitBoardCore

public enum CloudAgentError: Error, Equatable {
    /// Only an owner device may enable or disable the cloud agent.
    case notOwner
    /// The trust statement was not accepted: nothing is generated or sent.
    case notAcknowledged
    case emptyToken, tokenTooLong
    /// The relay address is not https (or a machine's own loopback): the bundle is never sent there.
    case insecureRelayURL
    /// The relay says it does not run a cloud agent (`features.cloudAgent`): the token is not sent.
    case notOffered
    /// No single active cloud agent device to disable.
    case agentNotFound
}

public enum CloudAgentTrust {
    /// DESIGN 8.3, verbatim. Shown in full before the agent is enabled; the English text is also the localization key of the Mac app.
    public static let statement = "The cloud agent runs inside your Cloudflare account, as part of your relay Worker. To poll GitHub and publish your board, it holds your WaitBoard vault key, its own device keys and a GitHub token. Cloudflare, and anyone with access to your Cloudflare account, can technically read them, and through them your board contents and the GitHub data the token can read. End-to-end encryption does not apply to a relay that runs the cloud agent. Use a VM agent instead if that matters to you. Use a read-only fine-grained token."
    /// The relay accepts a token of 1 to 512 characters.
    public static let maxTokenLength = 512
}

/// What `GET /v1/agent/cloud` reports. `unknown` keeps a state this build does not know (a newer relay) from failing the whole status.
public enum CloudAgentState: Equatable {
    case off, starting, running, linger, stopping, failed
    case unknown(String)

    public init(code: String) {
        switch code {
        case "off": self = .off
        case "starting": self = .starting
        case "running": self = .running
        case "linger": self = .linger
        case "stopping": self = .stopping
        case "failed": self = .failed
        default: self = .unknown(code)
        }
    }
}

public struct CloudAgentStatus: Decodable, Equatable {
    public var enabled: Bool
    public var state: CloudAgentState
    public var lastStartMs: Int64?
    /// The relay's own words: never shown, only a reason to look (the app says "failed to start" from `state`).
    public var lastError: String?

    enum CodingKeys: String, CodingKey { case enabled, state, lastStartMs, lastError }
    public init(enabled: Bool, state: CloudAgentState, lastStartMs: Int64? = nil, lastError: String? = nil) {
        self.enabled = enabled; self.state = state; self.lastStartMs = lastStartMs; self.lastError = lastError
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        state = CloudAgentState(code: try c.decodeIfPresent(String.self, forKey: .state) ?? "off")
        lastStartMs = try c.decodeIfPresent(Int64.self, forKey: .lastStartMs)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
    }
}

/// `{deviceId, signPriv, kxPriv, githubToken}`: what the relay seals for the agent. It prints as a placeholder, so no log line or error text carries it.
public struct CloudAgentBundle: Encodable, CustomStringConvertible, CustomDebugStringConvertible {
    let deviceId: String
    let signPriv: String
    let kxPriv: String
    let githubToken: String
    public var description: String { "CloudAgentBundle(deviceId: \(deviceId), secrets: <redacted>)" }
    public var debugDescription: String { description }
}

/// The body of `POST /v1/agent/cloud`.
public struct CloudAgentEnableRequest: Encodable, CustomStringConvertible, CustomDebugStringConvertible {
    struct Device: Encodable {
        let deviceId: String
        let signPub: String
        let kxPub: String
        let approval: Approval
        let approvalSig: String
    }
    let device: Device
    let vaultWrap: String
    let bundle: CloudAgentBundle
    public var description: String { "CloudAgentEnableRequest(device: \(device.deviceId), bundle: <redacted>)" }
    public var debugDescription: String { description }
}

/// A transport that never follows a redirect: a 3xx reply is an error, so a body that carries secrets cannot be re-sent to another address.
public final class NoRedirectTransport: NSObject, HTTPTransport, URLSessionTaskDelegate {
    private var session: URLSession!
    public override init() {
        super.init()
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    public func send(_ request: URLRequest) throws -> HTTPReply {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<HTTPReply, Error> = .failure(RelayAPIError.unreachable("no reply"))
        var req = request
        req.timeoutInterval = 15
        session.dataTask(with: req) { data, resp, err in
            if let http = resp as? HTTPURLResponse {
                var h: [String: String] = [:]
                for (k, v) in http.allHeaderFields { h[String(describing: k).lowercased()] = String(describing: v) }
                result = .success(HTTPReply(status: http.statusCode, headers: h, body: data ?? Data()))
            } else if let err { result = .failure(err) }
            sem.signal()
        }.resume()
        sem.wait()
        return try result.get()
    }
}

public extension RelaySession {
    /// Enable the cloud agent: make its keys here (memory only, never stored), wrap the vault key for it, sign its approval as this owner, and send the bundle
    /// with the user's read-only GitHub token to the paired relay. `acceptedTrustStatement` is the user's explicit confirmation of `CloudAgentTrust.statement`.
    /// Returns the agent's device id. The token and the private keys are in memory for this call only.
    @discardableResult
    func enableCloudAgent(githubToken: String, acceptedTrustStatement: Bool, client: RelayHTTPClient) throws -> String {
        guard config.role == .owner else { throw CloudAgentError.notOwner }
        guard acceptedTrustStatement else { throw CloudAgentError.notAcknowledged }
        let token = githubToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw CloudAgentError.emptyToken }
        guard token.count <= CloudAgentTrust.maxTokenLength else { throw CloudAgentError.tokenTooLong }
        // the bundle only ever goes to the relay this device is paired with, over https (or this machine's own loopback)
        let base = client.baseURL, paired = config.relayURL.hasSuffix("/") ? String(config.relayURL.dropLast()) : config.relayURL
        guard RelayURL.isAllowed(paired), base == paired else { throw CloudAgentError.insecureRelayURL }
        guard try client.info().features?.cloudAgent == true else { throw CloudAgentError.notOffered }
        // the agent gets the key and the trust this device holds, so they must be current (the same rule as approving a pairing)
        try prepareToApprove()
        guard let vaultKey = keyring.currentKey else { throw VaultError.noKey }
        let agent = DeviceIdentity()
        let wrap = Base64URL.encode(try VaultWrap.wrap(vaultKey: vaultKey, recipientKx: agent.kxPub, recipientId: agent.deviceIdBytes, epoch: keyring.epoch, relayId: relayId.bytes))
        let seeds = trustSeedTable
        let approval = Approval(pairingId: "cloud", relayId: relayId.text, approverDeviceId: identity.deviceId,
                                device: .init(deviceId: agent.deviceId, signPub: Base64URL.encode(agent.signPub), kxPub: Base64URL.encode(agent.kxPub), kind: .agentCF),
                                role: .agent, vaultEpoch: keyring.epoch, wraps: [WrapEntry(deviceId: agent.deviceId, wrap: wrap)],
                                trustedDeviceIds: seeds.keys.sorted(), trustedOwnerIds: seeds.filter { $0.value == .owner }.keys.sorted(), revokedDeviceIds: chainRevoked.sorted(),
                                vaultDigest: Base64URL.encode(vaultDigest ?? VaultChain.genesis(relayId: relayId.bytes)), vaultIssuer: keyring.issuer)
        let request = CloudAgentEnableRequest(
            device: .init(deviceId: agent.deviceId, signPub: approval.device.signPub, kxPub: approval.device.kxPub, approval: approval, approvalSig: try approval.sign(with: identity)),
            vaultWrap: wrap,
            bundle: CloudAgentBundle(deviceId: agent.deviceId, signPriv: Base64URL.encode(agent.signKey.rawRepresentation), kxPriv: Base64URL.encode(agent.kxKey.rawRepresentation), githubToken: token))
        try client.enableCloudAgent(request)
        return agent.deviceId
    }

    /// Disable the cloud agent: the relay deletes the bundle, revokes the agent and stops it, and this owner makes the new vault key without it (the same
    /// rotation as revoking a device).
    func disableCloudAgent(client: RelayHTTPClient) throws {
        guard config.role == .owner else { throw CloudAgentError.notOwner }
        try refreshVaultKey()
        let list = try client.devices()
        try updateTrust(list.devices)
        let trusted = trustedDevices
        let agents = list.devices.filter { $0.kind == .agentCF && $0.revoked != true && trusted.contains($0.deviceId) }
        guard agents.count == 1, let agent = agents.first else { throw CloudAgentError.agentNotFound }
        try revokeOther(agent.deviceId, client: client) { try client.disableCloudAgent(rotation: $0) }
    }
}
