// The sealed body of a Live Activity event and what a handoff carries about the activity (relay DESIGN 7.5, 6.1). Lives in Core because the handoff
// (`EngineState`) names it; the rules that start, update and end an activity are in WaitBoardActivity.
import Foundation

/// One CI of the summary card. Structured, not prose: the widget words it in the language of the phone (the holder only knows English), and a few numbers
/// stay far below the 4 KB APNs limit. Only what the board knows is carried: an absent field is not shown, nothing is guessed.
public struct LiveRow: Codable, Hashable {
    public enum Phase: String, Codable, Hashable { case queued, running, passed, failed }
    public var rowId: String
    public var repo: String
    public var ref: String
    public var phase: Phase
    public var done: Int
    public var total: Int
    /// When a running CI is expected to be done, whole minutes (so a poll does not make a push).
    public var etaAt: Date?
    /// The first failed job and how many failed.
    public var failedName: String?
    public var failedCount: Int
    /// Architecture of the runner a queued CI waits for, and since when it has waited (to the nearest whole minute, so a poll does not make a push; the widget counts the time on
    /// its own with `Text(date, style: .relative)`, a number of minutes would be a new push every minute).
    public var runner: String?
    public var queuedSince: Date?
    /// Rides the merge train. The board has no position number, so none is carried.
    public var train: Bool
    /// The PR page the row opens.
    public var url: String?
    /// When it was first seen over; the card drops the row `LiveSummary.rowLinger` later.
    public var finishedAt: Date?

    public init(rowId: String, repo: String, ref: String, phase: Phase, done: Int, total: Int, etaAt: Date? = nil, failedName: String? = nil, failedCount: Int = 0,
                runner: String? = nil, queuedSince: Date? = nil, train: Bool = false, url: String? = nil, finishedAt: Date? = nil) {
        self.rowId = rowId; self.repo = repo; self.ref = ref; self.phase = phase; self.done = done; self.total = total; self.etaAt = etaAt
        self.failedName = failedName; self.failedCount = failedCount; self.runner = runner; self.queuedSince = queuedSince; self.train = train; self.url = url; self.finishedAt = finishedAt
    }

    public var isFinal: Bool { phase == .passed || phase == .failed }
}

/// `ActivityAttributes.ContentState` of the activity: one summary card for every CI the user turned "Notify me when done" on for. Small, because every
/// update is pushed through APNs when a relay is used (`LiveSummary.maxRows` rows and short strings keep the sealed event under 4 KB).
/// Version 2. A body of the single-CI version 1 has no `v` and no `rows`: it does not decode, so an old build's push shows the placeholder.
public struct LiveActivityState: Codable, Hashable {
    public static let version = 2
    /// Marks the sealed body as a live state (the relay-visible `live` field of a post is not trusted); other readers of events skip it.
    public var type = "live"
    public var v: Int = LiveActivityState.version
    /// At most `LiveSummary.maxRows`, in display order.
    public var rows: [LiveRow]
    /// How many CIs are still waiting, the hidden ones included.
    public var waiting: Int
    /// The soonest `etaAt` among everything waiting.
    public var fastestEtaAt: Date?
    public var startedAt: Date
    public var updatedAt: Date

    public init(rows: [LiveRow], waiting: Int, fastestEtaAt: Date?, startedAt: Date, updatedAt: Date) {
        self.rows = rows; self.waiting = waiting; self.fastestEtaAt = fastestEtaAt; self.startedAt = startedAt; self.updatedAt = updatedAt
    }

    /// Every row is over (the card is on its way out).
    public var isFinal: Bool { !rows.isEmpty && rows.allSatisfy(\.isFinal) }
    public var key: String { "summary" }

    /// What the widget draws while it cannot open the state (no key, wrong key, expired, malformed, an older build's body): nothing about the CI.
    public static let placeholder = LiveActivityState(rows: [], waiting: 0, fastestEtaAt: nil, startedAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))
    public var isPlaceholder: Bool { rows.isEmpty }
}

/// What the Live Activity planner remembers about the running activity. Travels in the handoff, so the next holder carries on instead of starting again.
public struct LiveTrack: Codable, Equatable {
    /// Opaque, shows nothing about the row: `live-` + the start time (ms) in base 36. The collapse id of every stage of this activity.
    public var liveId: String
    /// The last state that was pushed.
    public var state: LiveActivityState
    /// Every CI the holder follows, the ones that do not fit on the card (`LiveSummary.maxRows`) included. Never sealed or pushed: only the card's rows are.
    public var tracked: [LiveRow]
    public var pushedAt: Date
    /// The phones (device ids, sorted) that were sent this activity's `start`; a phone that joins later is sent one too. nil: not known (a handoff of a build that did
    /// not write it, or an activity found after a handoff with no memory): every phone then counts as started.
    public var started: [String]?
    public init(liveId: String, state: LiveActivityState, tracked: [LiveRow], pushedAt: Date, started: [String]? = nil) {
        self.liveId = liveId; self.state = state; self.tracked = tracked; self.pushedAt = pushedAt; self.started = started
    }
}

/// The `liveSummary` part of a handoff. Present without a `track`: the previous holder knew and had no activity running. Absent (a handoff of an older build): not known.
public struct LiveHandoff: Codable, Equatable {
    public var track: LiveTrack?
    public init(track: LiveTrack? = nil) { self.track = track }
}
