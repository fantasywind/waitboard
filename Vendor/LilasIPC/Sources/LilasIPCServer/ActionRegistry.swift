import Foundation
import LilasIPC

public typealias ActionArgs = [String: IPCScalar]

public struct ActionOutcome: Sendable, Equatable {
    public let ok: Bool
    /// Short summary, at most 120 characters, one line.
    public let summary: String?

    public init(ok: Bool, summary: String? = nil) {
        self.ok = ok
        self.summary = summary
    }
}

/// An error a handler throws to answer with a specific JSON-RPC code. Any
/// other thrown error becomes a generic internal error (its text never
/// leaves the process).
public struct IPCServerError: Error, Equatable, Sendable {
    public let code: Int
    public let message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }
}

public typealias ActionHandler = @Sendable (ActionArgs) throws -> ActionOutcome

/// What a tool offers through the fixed methods: metrics, items, event types
/// and actions. New features register here; they never add methods.
public final class ActionRegistry: @unchecked Sendable {
    /// High-risk actions as ruled by the user, mirroring the TS registry
    /// (`high-risk-actions.golden.json`): they run only after a human
    /// confirmation (`ConfirmationStore`). `line.mode.switch`
    /// is split by direction: only `-sync` is high, `-local` is a normal write.
    /// `recording.discard` is a normal write since the 2026-12-16 ruling;
    /// `recording.start` is high-risk (the microphone permission belongs to the
    /// recorder, so no same-account caller may start it on its own).
    public static let highRiskActions: Set<String> = [
        "approval.approve", "assistant.outbound.approve",
        "line.chat.bind", "line.chat.enable", "line.chat.include", "line.mode.switch-sync",
        "line.pairing.approve", "recording.start", "secret.import", "setup.leftovers.purge",
    ]

    public enum RegistrationError: Error, Equatable {
        case duplicate(String)
        /// A high-risk id must be declared `.high`.
        case mustBeHighRisk(String)
    }

    private struct Entry {
        let action: CapabilityAction
        let handler: ActionHandler
    }

    private let lock = NSLock()
    private var metrics: [String] = []
    private var items: [String] = []
    private var eventTypes: [String] = []
    private var actions: [String: Entry] = [:]
    private var actionOrder: [String] = []

    public init() {}

    public func registerMetric(_ name: String) { lock.withLock { if !metrics.contains(name) { metrics.append(name) } } }
    public func registerItem(_ kind: String) { lock.withLock { if !items.contains(kind) { items.append(kind) } } }
    public func registerEventType(_ type: String) { lock.withLock { if !eventTypes.contains(type) { eventTypes.append(type) } } }

    public func registerAction(_ action: CapabilityAction, handler: @escaping ActionHandler) throws {
        try lock.withLock {
            guard actions[action.id] == nil else { throw RegistrationError.duplicate(action.id) }
            if Self.highRiskActions.contains(action.id), action.risk != .high {
                throw RegistrationError.mustBeHighRisk(action.id)
            }
            actions[action.id] = Entry(action: action, handler: handler)
            actionOrder.append(action.id)
        }
    }

    public func risk(of id: String) -> ActionRisk? {
        lock.withLock { actions[id]?.action.risk }
    }

    func action(_ id: String) -> CapabilityAction? {
        lock.withLock { actions[id]?.action }
    }

    func run(_ id: String, args: ActionArgs) throws -> ActionOutcome {
        guard let handler = lock.withLock({ actions[id]?.handler }) else {
            throw IPCServerError(code: IPCErrorCode.invalidParams, message: "Unknown action: \(id)")
        }
        return try handler(args)
    }

    func describe(methods: [String]) -> CapabilitiesResult {
        lock.withLock {
            CapabilitiesResult(
                methods: methods, metrics: metrics, items: items,
                actions: actionOrder.compactMap { actions[$0]?.action }, eventTypes: eventTypes
            )
        }
    }
}
