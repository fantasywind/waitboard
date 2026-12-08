// Device conditions, eligibility gates and the score a device reports for the election (DESIGN 4.5).
// One implementation for every platform: the relay only compares the numbers.
import Foundation

public enum Availability: String, Codable, Equatable { case available, asleep, background }
public enum PowerSource: Equatable, Codable {
    case ac
    case battery(percent: Int)
}
public enum NetworkInterface: String, Codable, Equatable { case wifi, ethernet, cellular, other }

public struct NetworkCondition: Codable, Equatable {
    public var satisfied: Bool
    public var interface: NetworkInterface
    public var isExpensive: Bool
    public var isConstrained: Bool
    public init(satisfied: Bool = true, interface: NetworkInterface = .wifi, isExpensive: Bool = false, isConstrained: Bool = false) {
        self.satisfied = satisfied; self.interface = interface; self.isExpensive = isExpensive; self.isConstrained = isConstrained
    }
}

public enum GitHubState: String, Codable, Equatable { case ok, authFailed, accountMismatch }

public struct DeviceConditions: Codable, Equatable {
    public var availability: Availability
    public var power: PowerSource
    public var lowPower: Bool
    public var thermalCritical: Bool
    public var network: NetworkCondition
    public var userActive: Bool
    public var viewing: Bool
    public var canRunInBackground: Bool
    public var github: GitHubState
    public var userAllowsPolling: Bool
    /// iOS Low Data Mode blocks polling unless the user allows it.
    public var allowLowData: Bool

    public init(availability: Availability = .available, power: PowerSource = .ac, lowPower: Bool = false, thermalCritical: Bool = false,
                network: NetworkCondition = NetworkCondition(), userActive: Bool = false, viewing: Bool = false, canRunInBackground: Bool = true,
                github: GitHubState = .ok, userAllowsPolling: Bool = true, allowLowData: Bool = false) {
        self.availability = availability; self.power = power; self.lowPower = lowPower; self.thermalCritical = thermalCritical; self.network = network
        self.userActive = userActive; self.viewing = viewing; self.canRunInBackground = canRunInBackground; self.github = github
        self.userAllowsPolling = userAllowsPolling; self.allowLowData = allowLowData
    }

    /// An agent: always there, plugged in, nobody looking.
    public static let agent = DeviceConditions(userActive: false, viewing: false, canRunInBackground: true)
}

public enum IneligibleReason: String, Codable, Equatable {
    case asleep, background, githubAuth = "github_auth", accountMismatch = "account_mismatch", offline, thermal, battery, lowData = "low_data", disabled
}

public struct ElectionStatus: Equatable {
    public var eligible: Bool
    public var score: Int
    public var tier: DeviceTier
    public var viewing: Bool
    public var reason: IneligibleReason?
    /// Changes of this value are reported immediately; other drift waits for the next heartbeat.
    public var signature: String { "\(eligible)|\(score / 10)|\(viewing)" }
}

public enum LeaseScore {
    public static let vmAgentScore = 20
    public static let cloudAgentScore = 10

    public static func compute(_ c: DeviceConditions, kind: DeviceKind) -> ElectionStatus {
        let reason = firstFailingGate(c, kind: kind)
        return ElectionStatus(eligible: reason == nil, score: score(c, kind: kind), tier: kind.tier, viewing: c.viewing && kind.tier == .human, reason: reason)
    }

    static func firstFailingGate(_ c: DeviceConditions, kind: DeviceKind) -> IneligibleReason? {
        if c.availability == .asleep { return .asleep }
        if c.availability == .background { return .background }
        if c.github == .authFailed { return .githubAuth }
        if c.github == .accountMismatch { return .accountMismatch }
        if !c.network.satisfied { return .offline }
        if c.thermalCritical { return .thermal }
        if case .battery(let p) = c.power, p < 10 { return .battery }
        if kind == .ios, c.network.isConstrained, !c.allowLowData { return .lowData }
        if !c.userAllowsPolling { return .disabled }
        return nil
    }

    static func score(_ c: DeviceConditions, kind: DeviceKind) -> Int {
        switch kind {
        case .agentVM: return vmAgentScore
        case .agentCF: return cloudAgentScore
        case .mac, .ios:
            var s = kind == .mac ? 60 : 35
            switch c.power {
            case .ac: s += 40
            case .battery(let p): s += p >= 50 ? 15 : (p >= 20 ? 5 : -30)
            }
            if c.lowPower { s -= 30 }
            if c.network.interface == .wifi || c.network.interface == .ethernet { s += 20 }
            if c.network.isExpensive { s -= 10 }
            if c.userActive { s += 15 }
            if c.canRunInBackground { s += 20 }
            return s
        }
    }
}
