// `WaitBoard --probe`: read-only. Prints, as JSON, what the app would draw right now and from where, then exits.
// `counts` uses the key names of `waitboard status --json`, so the two can be compared directly.
#if os(macOS)
import Foundation
import WaitBoardAgentIPC

public enum AgentProbe {
    public struct Report: Codable, Equatable {
        public struct Counts: Codable, Equatable {
            public var runsRunning: Int, runsFailed: Int, prsOpen: Int, failuresUnseen: Int, runnersBusy: Int, runnersTotal: Int, runnersQueued: Int
        }
        public struct Menu: Codable, Equatable { public var running: Int, queued: Int, unseenFailure: Bool, offline: Bool }
        public var mode: String
        public var socket: String
        public var degraded: Bool?
        public var counts: Counts?
        public var menu: Menu?
        /// Why there is no agent (standalone only)
        public var reason: String?
    }

    public static func report(_ s: AgentSnapshot?, socket: String, reason: String? = nil) -> Report {
        guard let s else { return Report(mode: "standalone", socket: socket, degraded: nil, counts: nil, menu: nil, reason: reason) }
        return Report(
            mode: "agent", socket: socket, degraded: s.degraded,
            counts: .init(runsRunning: s.running, runsFailed: s.failed, prsOpen: s.prsOpen, failuresUnseen: s.unseenFailures,
                          runnersBusy: s.runnersBusy, runnersTotal: s.runnersTotal, runnersQueued: s.runnersQueued),
            menu: .init(running: s.menu.running, queued: s.menu.queued, unseenFailure: s.menu.unseenFailure, offline: s.menu.offline), reason: nil)
    }

    public static func run(socket: String = AgentIPCPaths.socketPath()) -> Int32 {
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        Task {
            do { box.value = try await AgentLink.fetchOnce(socketPath: socket) } catch { box.reason = "\(error)" }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 8)
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        if let data = try? e.encode(report(box.value, socket: socket, reason: box.reason)) { print(String(decoding: data, as: UTF8.self)) }
        return 0
    }
}

private final class ResultBox: @unchecked Sendable { var value: AgentSnapshot?; var reason: String? }
#endif
