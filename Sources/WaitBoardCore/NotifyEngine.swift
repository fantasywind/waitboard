// Notification planning: events from board changes -> merged, de-duplicated notices (see docs/ui-copy.md).
import Foundation

public protocol NotifiedStore: AnyObject {
    func wasNotified(_ key: String) -> Bool
    func markNotified(_ key: String, at: Date)
}

extension History: NotifiedStore {}

public final class MemoryNotifiedStore: NotifiedStore {
    private var keys = Set<String>()
    public init() {}
    public func wasNotified(_ key: String) -> Bool { keys.contains(key) }
    public func markNotified(_ key: String, at: Date) { keys.insert(key) }
}

public struct Notice: Equatable {
    public enum Kind: String { case ciFailed, ciPassed, ciMixed, runnerQueue, trainStalled, summary }
    public let id: String
    public let kind: Kind
    public let title: String
    public let body: String
    public let actionTitle: String?
    public let actionURL: String?
    public let rowKey: String?
    public let passCount: Int
    public let failCount: Int

    var hasFailure: Bool { failCount > 0 }

    public init(id: String, kind: Kind, title: String, body: String, actionTitle: String?, actionURL: String?, rowKey: String?, passCount: Int, failCount: Int) {
        self.id = id; self.kind = kind; self.title = title; self.body = body; self.actionTitle = actionTitle; self.actionURL = actionURL
        self.rowKey = rowKey; self.passCount = passCount; self.failCount = failCount
    }
}

/// One notification candidate, structured and locale independent (relay DESIGN 7.2). The receiving device renders the text in its own language.
public struct NoticeEntry: Codable, Equatable {
    public let key: String
    public let label: String
    public let short: String
    public let failed: Bool
    public let failedNames: [String]
    public let checkCount: Int
    public let duration: TimeInterval?
    public let session: String
    public let prURL: String?
    public let runURL: String?
    /// The key `History.notified` uses for this outcome
    public let dedupeKey: String
}

public struct NoticeEvent: Codable, Equatable {
    public enum Kind: String, Codable { case ciFailed, ciPassed, ciMixed, runnerQueue, trainStalled, summary }
    public let id: String
    public let kind: Kind
    public let rowKey: String?
    public let passCount: Int
    public let failCount: Int
    /// CI kinds: the entries; ciMixed also needs the session key
    public var entries: [NoticeEntry] = []
    public var sessionKey: String = ""
    /// runnerQueue
    public var groupName: String = ""
    public var queued: Int = 0
    public var oldestWait: TimeInterval = 0
    public var thresholdMinutes: Int = 0
    /// trainStalled
    public var trainName: String = ""
    public var stallText: String = ""
    /// The notified keys this event stands for (`"<row>:<sha>:fail"`): two holders reporting the same failure get the same event id (7.3).
    public var dedupeKeys: [String] = []

    public var hasFailure: Bool { failCount > 0 }
}

public enum NoticeRenderer {
    /// The text a device shows for an event, in the device's language.
    public static func render(_ e: NoticeEvent) -> Notice {
        switch e.kind {
        case .ciFailed, .ciPassed, .ciMixed: return renderCI(e)
        case .runnerQueue:
            return Notice(id: e.id, kind: .runnerQueue, title: LF("Runner queue too long · %@", e.groupName),
                          body: LF("%1$d jobs queued, oldest %2$@ (threshold %3$d min).", e.queued, Fmt.duration(e.oldestWait), e.thresholdMinutes),
                          actionTitle: L("View queue"), actionURL: nil, rowKey: e.rowKey, passCount: 0, failCount: 0)
        case .trainStalled:
            return Notice(id: e.id, kind: .trainStalled, title: LF("Merge train stalled · %@", e.trainName), body: e.stallText,
                          actionTitle: L("View train"), actionURL: nil, rowKey: e.rowKey, passCount: 0, failCount: 0)
        case .summary:
            var parts: [String] = []
            if e.passCount > 0 { parts.append(LF("%d passed", e.passCount)) }
            if e.failCount > 0 { parts.append(LF("%d failed", e.failCount)) }
            return Notice(id: e.id, kind: .summary, title: L("While paused"), body: LF("While paused: %@", parts.localizedList()),
                          actionTitle: L("Open panel"), actionURL: nil, rowKey: nil, passCount: 0, failCount: 0)
        }
    }

    private static func renderCI(_ ev: NoticeEvent) -> Notice {
        let entries = ev.entries, id = ev.id, sk = ev.sessionKey
        let fails = entries.filter(\.failed), passes = entries.filter { !$0.failed }
        let dur: (NoticeEntry) -> String = { $0.duration.map { LF("fmt.paren", Fmt.clock($0)) } ?? "" }
        if entries.count == 1, let e = entries.first {
            if e.failed {
                let who = e.session.isEmpty ? "" : LF(" Related session: %@.", e.session)
                return Notice(id: id, kind: .ciFailed, title: LF("CI failed · %@", e.label), body: LF("%1$@ failed%2$@.", e.failedNames.first ?? L("A check"), dur(e)) + who,
                              actionTitle: L("Open run"), actionURL: e.runURL, rowKey: e.key, passCount: 0, failCount: 1)
            }
            return Notice(id: id, kind: .ciPassed, title: LF("CI passed · %@", e.label),
                          body: LF("All %d checks passed.", e.checkCount) + (e.duration.map { LF(" Took %@.", Fmt.duration($0)) } ?? ""),
                          actionTitle: L("Open PR"), actionURL: e.prURL, rowKey: e.key, passCount: 1, failCount: 0)
        }
        var parts: [String] = []
        if !passes.isEmpty { parts.append(LF("%1$d passed (%2$@)", passes.count, passes.map(\.short).joined(separator: " "))) }
        if !fails.isEmpty {
            parts.append(LF("%1$d failed (%2$@)", fails.count, fails.map { "\($0.short)" + ($0.failedNames.first.map { " \($0)" } ?? "") }.localizedList()))
        }
        return Notice(id: id, kind: .ciMixed, title: LF("%1$@: CI finished for %2$d PRs", sk, entries.count), body: LF("%@.", parts.joined(separator: L("fmt.clauseSeparator"))),
                      actionTitle: L("Open panel"), actionURL: nil, rowKey: nil, passCount: passes.count, failCount: fails.count)
    }
}

public final class NotifyEngine {
    public static let mergeWindow: TimeInterval = 120

    private let store: NotifiedStore
    private var lastOutcome: [String: (sha: String, outcome: CIResult.Outcome)] = [:]
    private var recent: [String: (at: Date, entries: [NoticeEntry], id: String)] = [:]
    private var runnerAlerted = Set<String>()
    /// Merge train repos whose current stall was already announced; a repo leaves the set when it moves again, so the next stall is announced anew.
    private var trainAlerted = Set<String>()
    private var wasMuted = false
    private var suppressed = (pass: 0, fail: 0)

    public init(store: NotifiedStore) { self.store = store }

    /// Every candidate the board produced, with the preferences passed in (the holder passes all kinds on, no quiet hours, no mute: relay DESIGN 7.2).
    /// Trackers advance whether or not a kind is switched off.
    public func events(board: BoardState, now: Date, prefs: Prefs, quiet: Bool = false) -> [NoticeEvent] {
        var candidates: [NoticeEvent] = []
        candidates += ciNotices(board, now: now, prefs: prefs, quiet: quiet)
        let runners = runnerNotices(board, prefs: prefs)
        candidates += prefs.notifyRunnerQueue ? runners : []
        let stalls = trainNotices(board)
        candidates += prefs.notifyTrainStall ? stalls : []
        return candidates
    }

    public func evaluate(board: BoardState, now: Date, prefs: Prefs) -> [Notice] {
        let candidates = events(board: board, now: now, prefs: prefs, quiet: prefs.inQuietHours(now))
        let muted = prefs.isMuted(now)
        defer { wasMuted = muted }
        if muted {
            for n in candidates {
                suppressed.pass += n.passCount
                suppressed.fail += n.failCount
            }
            return []
        }
        var out: [NoticeEvent] = []
        if wasMuted, let summary = muteSummary(now: now) { out.append(summary); suppressed = (0, 0) }
        if prefs.inQuietHours(now) { out += candidates.filter { $0.hasFailure } } else { out += candidates }
        return out.map(NoticeRenderer.render)
    }

    /// "While paused: 2 passed, 1 failed" for what was held back, or nil when nothing was.
    public func muteSummary(now: Date) -> NoticeEvent? {
        guard suppressed.pass + suppressed.fail > 0 else { return nil }
        return NoticeEvent(id: "summary-\(Int(now.timeIntervalSince1970))", kind: .summary, rowKey: nil, passCount: suppressed.pass, failCount: suppressed.fail)
    }

    // MARK: CI

    private func ciNotices(_ board: BoardState, now: Date, prefs: Prefs, quiet: Bool) -> [NoticeEvent] {
        var fresh: [String: [NoticeEntry]] = [:]
        for r in board.results {
            let prev = lastOutcome[r.key]
            lastOutcome[r.key] = (r.sha, r.outcome)
            let sameSHA = prev?.sha == r.sha
            let justFinished = r.finishedAt.map { now.timeIntervalSince($0) < Self.mergeWindow } ?? false
            let wasPending = sameSHA && prev?.outcome == .pending
            var duration: TimeInterval?
            if let s = r.startedAt, let f = r.finishedAt { duration = max(0, f.timeIntervalSince(s)) }
            func entry(failed: Bool) -> NoticeEntry {
                NoticeEntry(key: r.key, label: r.label, short: String(r.label.split(separator: " ").last ?? ""), failed: failed, failedNames: r.failedNames,
                      checkCount: r.checkCount, duration: duration, session: r.sessionNames.first ?? "", prURL: r.prURL, runURL: r.runURL,
                            dedupeKey: "\(r.key):\(r.sha):\(failed ? "fail" : "pass")")
            }
            switch r.outcome {
            case .failed:
                let key = "\(r.key):\(r.sha):fail"
                guard !store.wasNotified(key) else { continue }
                store.markNotified(key, at: now)
                if !sameSHA && !justFinished { continue }          // already failed before WaitBoard saw it
                guard prefs.notifyCIFailed else { continue }
                fresh[r.sessionKey, default: []].append(entry(failed: true))
            case .passed:
                let key = "\(r.key):\(r.sha):pass"
                guard !store.wasNotified(key) else { continue }
                guard wasPending || (!sameSHA && justFinished) else { store.markNotified(key, at: now); continue }
                guard prefs.ciScope == .all || prefs.markedTargets.contains(r.key) else { continue }
                store.markNotified(key, at: now)
                if !quiet && prefs.notifyCIDone { fresh[r.sessionKey, default: []].append(entry(failed: false)) }
            default: continue
            }
        }
        recent = recent.filter { now.timeIntervalSince($0.value.at) < 300 }
        var out: [NoticeEvent] = []
        for (sk, entries) in fresh.sorted(by: { $0.key < $1.key }) {
            var all = entries
            var id = "ci-\(sk)-\(Int(now.timeIntervalSince1970))"
            if let r = recent[sk], now.timeIntervalSince(r.at) < Self.mergeWindow { all = r.entries + entries; id = r.id }
            recent[sk] = (now, all, id)
            out.append(compose(sk, all, id: id))
        }
        return out
    }

    private func compose(_ sk: String, _ entries: [NoticeEntry], id: String) -> NoticeEvent {
        let fails = entries.filter(\.failed).count, passes = entries.count - fails
        let kind: NoticeEvent.Kind = entries.count == 1 ? (fails == 1 ? .ciFailed : .ciPassed) : .ciMixed
        var e = NoticeEvent(id: id, kind: kind, rowKey: entries.count == 1 ? entries[0].key : nil, passCount: passes, failCount: fails)
        e.entries = entries; e.sessionKey = sk; e.dedupeKeys = entries.map(\.dedupeKey)
        return e
    }

    // MARK: merge train

    /// One notice per stall. Quiet hours, pausing and the preference are applied by `evaluate`, like for the runner queue.
    private func trainNotices(_ board: BoardState) -> [NoticeEvent] {
        let stalled = board.trainStatus.filter(\.stalled)
        trainAlerted.formIntersection(stalled.map(\.id))
        return stalled.filter { trainAlerted.insert($0.id).inserted }.map { r in
            var e = NoticeEvent(id: "train-stalled-\(r.id)", kind: .trainStalled, rowKey: r.id, passCount: 0, failCount: 0)
            e.trainName = r.name; e.stallText = r.stallText
            return e
        }
    }

    // MARK: runner queue

    private func runnerNotices(_ board: BoardState, prefs: Prefs) -> [NoticeEvent] {
        var out: [NoticeEvent] = []
        let limit = TimeInterval(prefs.runnerQueueMinutes * 60)
        for g in board.runners {
            if g.queued > 0, g.oldestWait >= limit {
                if runnerAlerted.insert(g.id).inserted {
                    var e = NoticeEvent(id: "runner-\(g.id)", kind: .runnerQueue, rowKey: g.id, passCount: 0, failCount: 0)
                    e.groupName = g.name; e.queued = g.queued; e.oldestWait = g.oldestWait; e.thresholdMinutes = prefs.runnerQueueMinutes
                    out.append(e)
                }
            } else if g.queued == 0 {
                runnerAlerted.remove(g.id)
            }
        }
        return out
    }
}
