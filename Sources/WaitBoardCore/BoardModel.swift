// What the panel shows: plain value types produced by BoardBuilder.
import Foundation

public enum Tone: String, Equatable { case fail, queue, run, pass, warn, neutral }

public struct CheckRow: Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let status: CheckStatus
    public let timeText: String
    public let url: String?
}

public struct CIRow: Identifiable, Equatable {
    public let id: String
    public let sha: String
    public let title: String
    public let subtitle: String
    public let elapsedText: String
    /// Full status for the pop-up: "Queued · 1/2 passed · #5 in queue · starts in about 40 min"
    public let statusText: String
    /// The one short line on the panel row: "Running · 1/4", "Queued · #3 in queue", "Failed · gate/e2e"
    public let rowStatus: String
    public let tone: Tone
    public let segments: [CheckStatus]
    public let sessionText: String
    public let checks: [CheckRow]
    public let etaText: String?
    public let prURL: String?
    public let runURL: String?
    public let stale: Bool
    public let notifyOn: Bool
    public let failureKey: String?
    public let elapsedSort: Double
    /// Structured hints for the Live Activity summary card; nil when the board has no number to give (nothing is guessed).
    /// Seconds until a running CI is expected to be done (median of the workflow's recent runs).
    public var etaSeconds: TimeInterval? = nil
    /// Architecture of the runner a queued job waits for ("ARM64", "x64"); nil when its labels name none.
    public var runnerLabel: String? = nil
    /// How long the oldest queued job of this CI has waited.
    public var waitedSeconds: TimeInterval? = nil

    /// The PR link only when the run belongs to a PR; a direct push to a branch has none.
    public var prLinkURL: String? { prURL.flatMap { $0.contains("/pull/") ? $0 : nil } }

    /// "repo · branch @ sha" or "repo · #PR @ sha"
    public var detailTitle: String { title.contains("@") ? title : "\(title) @ \(shortSHA(sha))" }
}

public struct TrainRow: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let posText: String
    public let text: String
    public let tone: Tone
    public let url: String?
    /// Time since the latest train comment, shown at the right of the row
    public var timeText: String = ""
    public var repo: String = ""
    public var prTitle: String = ""
    /// The latest train comment, verbatim
    public var note: String = ""
    public var sessionNames: [String] = []
    public var isOut: Bool { posText == Copy.trainRemoved }
    /// "Removed · Conflicts with #130 #131"
    public var statusText: String { Copy.status([posText, text == posText ? "" : text]) }
}

public struct RunnerLine: Equatable, Identifiable {
    public var id: String { left + right }
    public let left: String
    public let right: String
}

/// The job a busy runner is running right now.
public struct RunnerMemberJob: Equatable {
    public let repo: String       // repo name without the owner
    public let name: String
    public let startedAt: Date
    public init(repo: String, name: String, startedAt: Date) { self.repo = repo; self.name = name; self.startedAt = startedAt }
}

/// One runner in the pop-up table; status is Busy / Idle / Offline. `job` is set for a busy runner whose job WaitBoard can see.
public struct RunnerMember: Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let arch: String
    public let status: String
    public let busy: Bool
    public let job: RunnerMemberJob?
    public init(name: String, arch: String, status: String, busy: Bool = false, job: RunnerMemberJob? = nil) {
        self.name = name; self.arch = arch; self.status = status; self.busy = busy; self.job = job
    }
}

public struct RunnerGroupRow: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let busy: Int
    public let total: Int
    public let queued: Int
    public let oldestWait: TimeInterval
    public let text: String
    public let tone: Tone
    public let running: [RunnerLine]
    public let queue: [RunnerLine]
    public let queueMore: Int
    public let others: [RunnerLine]
    public let inferred: Bool   // queue order is a guess from creation times
    public var org: String = ""
    public var arch: String = ""  // empty for a queue-only row (runners not readable)
    public var members: [RunnerMember] = []  // every runner of the organization, for the pop-up table
    public var queuedJobIDs: Set<Int> = []  // so an organization's queue is not counted twice across architectures
    public var accessDenied = false  // GitHub refused the runner list of this organization (needs organization admin access)
    public var asOf: Date? = nil      // set with `problem`: when this organization's runners were last read
    public var problem: String? = nil  // why they could not be read since
}

public struct Banner: Equatable, Identifiable {
    public enum Kind: String { case githubLogin, rateLimited, offline, sessionFormat }
    public var id: String { kind.rawValue }
    public let kind: Kind
    public let title: String
    public let text: String
    public let command: String?
}

/// One of the menu bar item's fixed dot slots: a running CI, a queued CI, an unseen failure, or nothing.
public enum MenuCell: Equatable { case running, queued, failure, empty }

/// What the menu bar item shows, as structured fields (the app draws it; there is no display text).
/// `unseenFailure` is the only reason the item is not monochrome; `offline` marks an unreachable GitHub.
public struct MenuStatus: Equatable {
    public static let columns = 4
    public static let rows = 3
    /// The item always has exactly this many dot slots, so its width never changes.
    public static let slotCount = columns * rows

    public let running: Int
    public let queued: Int
    public let unseenFailure: Bool
    public let offline: Bool

    public init(running: Int = 0, queued: Int = 0, unseenFailure: Bool = false, offline: Bool = false) {
        self.running = max(0, running); self.queued = max(0, queued)
        self.unseenFailure = unseenFailure; self.offline = offline
    }
    public static let idle = MenuStatus()

    /// Nothing running or queued.
    public var isIdle: Bool { running == 0 && queued == 0 }

    /// Always `slotCount` slots, row by row. An unseen failure takes the first slot; running dots follow, then queued, then empty.
    /// When running + queued exceed the free slots they are scaled to fit (running first, each kept at least one while present).
    public var cells: [MenuCell] {
        let free = Self.slotCount - (unseenFailure ? 1 : 0)
        let total = running + queued
        var r = running, q = queued
        if total > free {
            let scaled = (Double(free) * Double(running) / Double(total)).rounded()
            r = running == 0 ? 0 : max(1, Int(scaled))
            if queued > 0 { r = min(r, free - 1) }
            r = min(r, free)
            q = queued == 0 ? 0 : free - r
        }
        let used: [MenuCell] = Array(repeating: .running, count: r) + Array(repeating: .queued, count: q)
        return (unseenFailure ? [.failure] : []) + used + Array(repeating: .empty, count: free - used.count)
    }
}

public struct CIResult: Equatable {
    public enum Outcome: String, Equatable { case failed, passed, pending, other }
    public let key: String
    public let sha: String
    public let outcome: Outcome
    public let failedNames: [String]
    public let checkCount: Int
    public let finishedAt: Date?
    public let startedAt: Date?
    public let sessionKey: String
    public let sessionNames: [String]
    public let label: String       // "widget #25"
    public let prURL: String?
    public let runURL: String?
}

public struct BoardState: Equatable {
    public var updatedAt: Date
    public var ci: [CIRow] = []
    public var train: [TrainRow] = []
    /// One row per merge train repo, whether or not one of your PRs rides it
    public var trainStatus: [TrainStatusRow] = []
    public var trainRepo: String? = nil
    public var runners: [RunnerGroupRow] = []
    public var banners: [Banner] = []
    public var results: [CIResult] = []
    public var runnerFull = false
    /// Per organization: the last day of jobs and runner counts behind the usage line and the Gantt chart
    public var runnerHistory: [String: RunnerHistory] = [:]
    public var menu: MenuStatus = .idle
    public var failureKeys: [String] = []
    /// The account quota behind the "quota left" line; nil until GitHub has answered. A follower shows the holder's.
    public var quota: QuotaInfo? = nil

    /// A train PR is riding; false when every listed PR has been dropped
    public var trainRunning: Bool { train.contains { $0.posText == Copy.trainBoarded } }
    public var failedCount: Int { ci.filter { $0.tone == .fail }.count }
    public var isCalm: Bool { ci.isEmpty && train.isEmpty && runners.allSatisfy { $0.queued == 0 && $0.busy == 0 } }

    public init(updatedAt: Date) { self.updatedAt = updatedAt }
}
