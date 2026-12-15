// IPC data -> what the app shows. Pure functions only: no socket, no clock, no AppKit, so a test can feed them any StatusResult.
// The agent says counts and states, never repo or PR names (see AgentIPCSnapshot), so the agent view is a count view.
#if os(macOS)
import Foundation
import LilasIPC
import WaitBoardCore

/// The board as the agent reports it, reduced to the numbers the app draws.
public struct AgentSnapshot: Equatable {
    public var running: Int
    public var failed: Int
    public var prsOpen: Int
    public var unseenFailures: Int
    public var runnersBusy: Int
    public var runnersTotal: Int
    public var runnersQueued: Int
    public var restRemaining: Int?
    public var pollIntervalSeconds: Double?
    /// The agent says the board is stale or GitHub is unreachable for it
    public var degraded: Bool
    public var summary: String
    /// `ack` is offered on the failures item
    public var canAck: Bool
    /// Merge train phase counts ("failed:1"), by phase
    public var trains: [String: Int]
    public init(running: Int = 0, failed: Int = 0, prsOpen: Int = 0, unseenFailures: Int = 0, runnersBusy: Int = 0, runnersTotal: Int = 0, runnersQueued: Int = 0,
                restRemaining: Int? = nil, pollIntervalSeconds: Double? = nil, degraded: Bool = false, summary: String = "", canAck: Bool = false, trains: [String: Int] = [:]) {
        self.running = running; self.failed = failed; self.prsOpen = prsOpen; self.unseenFailures = unseenFailures
        self.runnersBusy = runnersBusy; self.runnersTotal = runnersTotal; self.runnersQueued = runnersQueued
        self.restRemaining = restRemaining; self.pollIntervalSeconds = pollIntervalSeconds
        self.degraded = degraded; self.summary = summary; self.canAck = canAck; self.trains = trains
    }

    /// The menu bar dots: running CI runs, queued runner jobs, the failure dot, and "offline" when the agent is degraded.
    public var menu: MenuStatus {
        MenuStatus(running: running, queued: runnersQueued, unseenFailure: unseenFailures > 0, offline: degraded)
    }
}

/// What a write through the agent came to. `notAuthorized` is the expected answer until a peer gate or pairing exists.
public enum AgentWriteOutcome: Equatable {
    case done(String)
    case notAuthorized
    case rateLimited
    case needsConfirmation
    case agentGone
    case refused(String)

    public var isSuccess: Bool { if case .done = self { return true }; return false }

    /// The two lines the panel shows for a failed write; nil for success.
    public var notice: (title: String, text: String)? {
        switch self {
        case .done: return nil
        case .notAuthorized: return (L("Change not allowed"), L("The background agent only accepts changes from a paired app. Nothing was changed."))
        case .rateLimited: return (L("Too many requests"), L("The background agent asked to slow down. Try again in a moment."))
        case .needsConfirmation: return (L("Needs confirmation"), L("The background agent wants this change confirmed first. Nothing was changed."))
        case .agentGone: return (L("Background agent not reachable"), L("The change was not sent."))
        case .refused(let why): return (L("Change refused"), why)
        }
    }
}

public enum AgentBoardMapping {
    public static let agentTool = "waitboard-agent"

    public static func snapshot(from status: StatusResult) -> AgentSnapshot {
        let metric = { (name: String) -> Double? in status.metrics.first { $0.name == name }?.value }
        let count = { (name: String) -> Int in Int(metric(name) ?? 0) }
        func badge(_ item: String, _ key: String) -> Int? {
            status.items.first { $0.id == item }?.badges.compactMap { b -> Int? in
                let p = b.split(separator: ":", maxSplits: 1).map(String.init)
                return p.count == 2 && p[0] == key ? Int(p[1]) : nil
            }.first
        }
        var trains: [String: Int] = [:]
        for b in status.items.first(where: { $0.id == "trains" })?.badges ?? [] {
            let p = b.split(separator: ":", maxSplits: 1).map(String.init)
            if p.count == 2, let n = Int(p[1]) { trains[p[0]] = n }
        }
        return AgentSnapshot(
            running: count("ci.runs.running"), failed: count("ci.runs.failed"), prsOpen: count("prs.open"), unseenFailures: count("failures.unseen"),
            runnersBusy: count("runners.busy"), runnersTotal: count("runners.total"), runnersQueued: count("runners.queued"),
            restRemaining: metric("github.rest.remaining").map { Int($0) }, pollIntervalSeconds: metric("poll.interval.seconds"),
            degraded: status.health != .ok, summary: status.summary,
            canAck: status.items.first { $0.id == "failures" }?.actions.contains("ack") ?? false, trains: trains)
    }

    /// A board the existing panel chrome can hold: only the menu status and the time are real, the rows stay empty (the agent sends no names).
    public static func board(from s: AgentSnapshot, updatedAt: Date) -> BoardState {
        var b = BoardState(updatedAt: updatedAt)
        b.menu = s.menu
        return b
    }

    /// Only the agent we expect, speaking our protocol major, is trusted with the screen.
    public static func isExpectedServer(_ hello: HelloResult) -> Bool {
        hello.tool == agentTool && hello.parsedProtocol?.major == IPCProtocol.major
    }

    public static func outcome(for error: Error) -> AgentWriteOutcome {
        guard let e = error as? IPCError else { return .refused(String(describing: error)) }
        switch e {
        case .remote(let code, let message):
            switch code {
            case IPCErrorCode.unauthorized: return .notAuthorized
            case IPCErrorCode.rateLimited: return .rateLimited
            case IPCErrorCode.confirmationRequired: return .needsConfirmation
            default: return .refused(message)
            }
        case .unavailable, .connectionLost, .timedOut: return .agentGone
        default: return .refused(String(describing: e))
        }
    }

    public static func outcome(for result: InvokeResult) -> AgentWriteOutcome {
        result.ok ? .done(result.summary ?? "") : .refused(result.summary ?? L("The agent did not do it."))
    }
}

/// Exponential wait between connection attempts: 1 s, 2 s, 4 s ... up to `cap`.
public struct ReconnectBackoff: Equatable {
    public var base: TimeInterval
    public var cap: TimeInterval
    public init(base: TimeInterval = 1, cap: TimeInterval = 15) { self.base = base; self.cap = cap }
    public func delay(afterFailures n: Int) -> TimeInterval { min(cap, base * pow(2, Double(max(0, min(n, 20))))) }
}
#endif
