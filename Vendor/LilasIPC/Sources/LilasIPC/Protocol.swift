import Foundation

/// Local IPC protocol 1.0, mirrored from the Lilas CLI's local IPC schema.
/// JSON-RPC 2.0 over a Unix socket, one JSON message per line. Readers ignore
/// unknown fields (Codable's default); unknown methods are rejected by servers.
public enum IPCProtocol {
    public static let version = "1.0"
    public static let major = 1
    public static let eventBodyMaxLength = 120
    /// Server-to-client push method carrying an `Event`.
    public static let eventNotificationMethod = "event"

    public enum Method {
        public static let hello = "hello"
        public static let capabilities = "capabilities"
        public static let status = "status"
        public static let subscribe = "subscribe"
        public static let invoke = "invoke"
        public static let configGet = "config.get"
        public static let configSet = "config.set"
        public static let all: [String] = [hello, capabilities, status, subscribe, invoke, configGet, configSet]
    }
}

public enum IPCErrorCode {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603
    public static let unauthorized = -32001
    public static let rateLimited = -32002
    public static let confirmationRequired = -32003
    public static let unsupportedProtocol = -32004
}

/// `major.minor`. A different major is incompatible; minor differences are tolerated.
public struct ProtocolVersion: Equatable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int

    public init(major: Int, minor: Int) {
        self.major = major
        self.minor = minor
    }

    public init?(_ string: String) {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let major = Int(parts[0]), let minor = Int(parts[1]),
              major >= 0, minor >= 0,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) })
        else { return nil }
        self.init(major: major, minor: minor)
    }

    public var description: String { "\(major).\(minor)" }
}

public enum Severity: String, Codable, Sendable, CaseIterable, Comparable {
    case info, notice, warning, critical

    private var rank: Int {
        switch self {
        case .info: return 0
        case .notice: return 1
        case .warning: return 2
        case .critical: return 3
        }
    }

    public static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rank < rhs.rank }

    /// Only critical may break through Do Not Disturb.
    public var breaksThroughDoNotDisturb: Bool { self == .critical }
}

public enum Health: String, Codable, Sendable {
    case ok, degraded, down
}

/// A string, number, boolean or null: the value type of `args` and config.
public enum IPCScalar: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Expected a string, number, boolean or null"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

extension IPCScalar: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(nilLiteral: ()) { self = .null }
}

// MARK: - Shared types

public struct MetricPoint: Codable, Equatable, Sendable {
    public let ts: Double
    public let value: Double

    public init(ts: Double, value: Double) {
        self.ts = ts
        self.value = value
    }
}

public struct Metric: Codable, Equatable, Sendable {
    public let name: String
    public let value: Double
    public let unit: String?
    public let series: [MetricPoint]?

    public init(name: String, value: Double, unit: String? = nil, series: [MetricPoint]? = nil) {
        self.name = name
        self.value = value
        self.unit = unit
        self.series = series
    }
}

public struct Item: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let state: String
    public let badges: [String]
    /// Action ids declared in `capabilities`, run through `invoke`.
    public let actions: [String]

    public init(id: String, title: String, state: String, badges: [String] = [], actions: [String] = []) {
        self.id = id
        self.title = title
        self.state = state
        self.badges = badges
        self.actions = actions
    }

    private enum CodingKeys: String, CodingKey { case id, title, state, badges, actions }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        state = try c.decode(String.self, forKey: .state)
        badges = try c.decodeIfPresent([String].self, forKey: .badges) ?? []
        actions = try c.decodeIfPresent([String].self, forKey: .actions) ?? []
    }
}

/// Event envelope pushed by `subscribe`. `body` is a one-line summary (at most
/// 120 characters), never message content or a token.
public struct Event: Codable, Equatable, Sendable {
    public let id: String
    public let source: String
    public let type: String
    public let severity: Severity
    public let title: String
    public let body: String
    public let actions: [String]
    public let ts: Double

    public init(
        id: String, source: String, type: String, severity: Severity,
        title: String, body: String, actions: [String] = [], ts: Double
    ) {
        self.id = id
        self.source = source
        self.type = type
        self.severity = severity
        self.title = title
        self.body = body
        self.actions = actions
        self.ts = ts
    }

    private enum CodingKeys: String, CodingKey { case id, source, type, severity, title, body, actions, ts }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        source = try c.decode(String.self, forKey: .source)
        type = try c.decode(String.self, forKey: .type)
        severity = try c.decode(Severity.self, forKey: .severity)
        title = try c.decode(String.self, forKey: .title)
        body = try c.decode(String.self, forKey: .body)
        actions = try c.decodeIfPresent([String].self, forKey: .actions) ?? []
        ts = try c.decode(Double.self, forKey: .ts)
    }

    /// True when `body` meets the envelope rule: one line, at most 120 characters.
    public var hasValidBody: Bool {
        body.count <= IPCProtocol.eventBodyMaxLength && !body.contains(where: \.isNewline)
    }
}

public enum ActionRisk: String, Codable, Sendable {
    case normal, high
}

public struct CapabilityAction: Codable, Equatable, Sendable {
    public let id: String
    public let title: String?
    /// `high` needs daemon-side reconfirmation (`invoke` with `confirm: true`).
    public let risk: ActionRisk

    public init(id: String, title: String? = nil, risk: ActionRisk = .normal) {
        self.id = id
        self.title = title
        self.risk = risk
    }

    private enum CodingKeys: String, CodingKey { case id, title, risk }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        risk = try c.decodeIfPresent(ActionRisk.self, forKey: .risk) ?? .normal
    }
}

// MARK: - Method params and results

public struct EmptyParams: Codable, Equatable, Sendable {
    public init() {}
}

public struct HelloParams: Codable, Equatable, Sendable {
    public struct Client: Codable, Equatable, Sendable {
        public let name: String
        public let version: String?

        public init(name: String, version: String? = nil) {
            self.name = name
            self.version = version
        }
    }

    public let client: Client?
    public let protocolVersion: String?

    public init(client: Client? = nil, protocolVersion: String? = IPCProtocol.version) {
        self.client = client
        self.protocolVersion = protocolVersion
    }

    private enum CodingKeys: String, CodingKey {
        case client
        case protocolVersion = "protocol"
    }
}

public struct HelloResult: Codable, Equatable, Sendable {
    public let tool: String
    public let version: String
    public let protocolVersion: String

    public init(tool: String, version: String, protocolVersion: String) {
        self.tool = tool
        self.version = version
        self.protocolVersion = protocolVersion
    }

    private enum CodingKeys: String, CodingKey {
        case tool, version
        case protocolVersion = "protocol"
    }

    public var parsedProtocol: ProtocolVersion? { ProtocolVersion(protocolVersion) }
}

public struct CapabilitiesResult: Codable, Equatable, Sendable {
    public let methods: [String]
    public let metrics: [String]
    public let items: [String]
    public let actions: [CapabilityAction]
    public let eventTypes: [String]

    public init(
        methods: [String], metrics: [String] = [], items: [String] = [],
        actions: [CapabilityAction] = [], eventTypes: [String] = []
    ) {
        self.methods = methods
        self.metrics = metrics
        self.items = items
        self.actions = actions
        self.eventTypes = eventTypes
    }

    private enum CodingKeys: String, CodingKey { case methods, metrics, items, actions, eventTypes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        methods = try c.decode([String].self, forKey: .methods)
        metrics = try c.decodeIfPresent([String].self, forKey: .metrics) ?? []
        items = try c.decodeIfPresent([String].self, forKey: .items) ?? []
        actions = try c.decodeIfPresent([CapabilityAction].self, forKey: .actions) ?? []
        eventTypes = try c.decodeIfPresent([String].self, forKey: .eventTypes) ?? []
    }
}

/// Summaries and counts only.
public struct StatusResult: Codable, Equatable, Sendable {
    public let health: Health
    public let summary: String
    public let metrics: [Metric]
    public let items: [Item]

    public init(health: Health, summary: String, metrics: [Metric] = [], items: [Item] = []) {
        self.health = health
        self.summary = summary
        self.metrics = metrics
        self.items = items
    }

    private enum CodingKeys: String, CodingKey { case health, summary, metrics, items }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        health = try c.decode(Health.self, forKey: .health)
        summary = try c.decode(String.self, forKey: .summary)
        metrics = try c.decodeIfPresent([Metric].self, forKey: .metrics) ?? []
        items = try c.decodeIfPresent([Item].self, forKey: .items) ?? []
    }
}

public struct SubscribeParams: Codable, Equatable, Sendable {
    public let types: [String]?
    public let minSeverity: Severity?

    public init(types: [String]? = nil, minSeverity: Severity? = nil) {
        self.types = types
        self.minSeverity = minSeverity
    }
}

public struct SubscribeResult: Codable, Equatable, Sendable {
    public let subscription: String

    public init(subscription: String) { self.subscription = subscription }
}

public struct InvokeParams: Codable, Equatable, Sendable {
    public let action: String
    public let args: [String: IPCScalar]?
    public let confirm: Bool?

    public init(action: String, args: [String: IPCScalar]? = nil, confirm: Bool? = nil) {
        self.action = action
        self.args = args
        self.confirm = confirm
    }
}

public struct InvokeResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let summary: String?

    public init(ok: Bool, summary: String? = nil) {
        self.ok = ok
        self.summary = summary
    }
}

public struct ConfigGetParams: Codable, Equatable, Sendable {
    public let keys: [String]?

    public init(keys: [String]? = nil) { self.keys = keys }
}

public struct ConfigGetResult: Codable, Equatable, Sendable {
    public let values: [String: IPCScalar]

    public init(values: [String: IPCScalar]) { self.values = values }
}

public struct ConfigSetParams: Codable, Equatable, Sendable {
    public let values: [String: IPCScalar]

    public init(values: [String: IPCScalar]) { self.values = values }
}

public struct ConfigSetResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let values: [String: IPCScalar]

    public init(ok: Bool, values: [String: IPCScalar]) {
        self.ok = ok
        self.values = values
    }
}

// MARK: - JSON-RPC envelopes

public enum RequestID: Codable, Hashable, Sendable {
    case string(String)
    case int(Int)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected a string or integer id")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .int(value): try container.encode(value)
        }
    }
}

public struct RpcErrorBody: Codable, Equatable, Sendable {
    public let code: Int
    public let message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }
}

public struct IPCRequest<Params: Codable & Sendable>: Codable, Sendable {
    public let jsonrpc: String
    public let id: RequestID
    public let method: String
    public let params: Params?

    public init(id: RequestID, method: String, params: Params? = nil) {
        jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct IPCResponse<Result: Codable & Sendable>: Codable, Sendable {
    public let jsonrpc: String
    public let id: RequestID?
    public let result: Result?
    public let error: RpcErrorBody?

    public init(id: RequestID?, result: Result? = nil, error: RpcErrorBody? = nil) {
        jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = error
    }
}

public struct EventNotification: Codable, Equatable, Sendable {
    public struct Params: Codable, Equatable, Sendable {
        public let subscription: String
        public let event: Event

        public init(subscription: String, event: Event) {
            self.subscription = subscription
            self.event = event
        }
    }

    public let jsonrpc: String
    public let method: String
    public let params: Params

    public init(params: Params) {
        jsonrpc = "2.0"
        method = IPCProtocol.eventNotificationMethod
        self.params = params
    }
}
