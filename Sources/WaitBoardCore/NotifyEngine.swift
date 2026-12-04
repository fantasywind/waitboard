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
}

public final class NotifyEngine {
    struct Entry: Equatable {
        let key: String
        let label: String
        let short: String
        let failed: Bool
        let failedNames: [String]
        let checkCount: Int
        let duration: TimeInterval?
        let session: String
        let prURL: String?
        let runURL: String?
    }

    public static let mergeWindow: TimeInterval = 120

    private let store: NotifiedStore
    private var lastOutcome: [String: (sha: String, outcome: CIResult.Outcome)] = [:]
    private var recent: [String: (at: Date, entries: [Entry], id: String)] = [:]
    private var runnerAlerted = Set<String>()
    /// Merge train repos whose current stall was already announced; a repo leaves the set when it moves again, so the next stall is announced anew.
    private var trainAlerted = Set<String>()
    private var wasMuted = false
    private var suppressed = (pass: 0, fail: 0)

    public init(store: NotifiedStore) { self.store = store }

    public func evaluate(board: BoardState, now: Date, prefs: Prefs) -> [Notice] {
        var candidates: [Notice] = []
        candidates += ciNotices(board, now: now, prefs: prefs, quiet: prefs.inQuietHours(now))
        // the trackers always run so their state stays current; a switched-off type is dropped afterwards
        let runners = runnerNotices(board, prefs: prefs)
        candidates += prefs.notifyRunnerQueue ? runners : []
        let stalls = trainNotices(board)
        candidates += prefs.notifyTrainStall ? stalls : []

        let muted = prefs.isMuted(now)
        defer { wasMuted = muted }
        if muted {
            for n in candidates {
                suppressed.pass += n.passCount
                suppressed.fail += n.failCount
            }
            return []
        }
        var out: [Notice] = []
        if wasMuted, suppressed.pass + suppressed.fail > 0 {
            var parts: [String] = []
            if suppressed.pass > 0 { parts.append(LF("%d passed", suppressed.pass)) }
            if suppressed.fail > 0 { parts.append(LF("%d failed", suppressed.fail)) }
            out.append(Notice(id: "summary-\(Int(now.timeIntervalSince1970))", kind: .summary, title: L("While paused"), body: LF("While paused: %@", parts.localizedList()),
                              actionTitle: L("Open panel"), actionURL: nil, rowKey: nil, passCount: 0, failCount: 0))
            suppressed = (0, 0)
        }
        if prefs.inQuietHours(now) { out += candidates.filter { $0.hasFailure } } else { out += candidates }
        return out
    }

    // MARK: CI

    private func ciNotices(_ board: BoardState, now: Date, prefs: Prefs, quiet: Bool) -> [Notice] {
        var fresh: [String: [Entry]] = [:]
        for r in board.results {
            let prev = lastOutcome[r.key]
            lastOutcome[r.key] = (r.sha, r.outcome)
            let sameSHA = prev?.sha == r.sha
            let justFinished = r.finishedAt.map { now.timeIntervalSince($0) < Self.mergeWindow } ?? false
            let wasPending = sameSHA && prev?.outcome == .pending
            var duration: TimeInterval?
            if let s = r.startedAt, let f = r.finishedAt { duration = max(0, f.timeIntervalSince(s)) }
            func entry(failed: Bool) -> Entry {
                Entry(key: r.key, label: r.label, short: String(r.label.split(separator: " ").last ?? ""), failed: failed, failedNames: r.failedNames,
                      checkCount: r.checkCount, duration: duration, session: r.sessionNames.first ?? "", prURL: r.prURL, runURL: r.runURL)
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
        var out: [Notice] = []
        for (sk, entries) in fresh.sorted(by: { $0.key < $1.key }) {
            var all = entries
            var id = "ci-\(sk)-\(Int(now.timeIntervalSince1970))"
            if let r = recent[sk], now.timeIntervalSince(r.at) < Self.mergeWindow { all = r.entries + entries; id = r.id }
            recent[sk] = (now, all, id)
            out.append(compose(sk, all, id: id))
        }
        return out
    }

    private func compose(_ sk: String, _ entries: [Entry], id: String) -> Notice {
        let fails = entries.filter(\.failed), passes = entries.filter { !$0.failed }
        let dur: (Entry) -> String = { $0.duration.map { LF("fmt.paren", Fmt.clock($0)) } ?? "" }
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

    // MARK: merge train

    /// One notice per stall. Quiet hours, pausing and the preference are applied by `evaluate`, like for the runner queue.
    private func trainNotices(_ board: BoardState) -> [Notice] {
        let stalled = board.trainStatus.filter(\.stalled)
        trainAlerted.formIntersection(stalled.map(\.id))
        return stalled.filter { trainAlerted.insert($0.id).inserted }.map { r in
            Notice(id: "train-stalled-\(r.id)", kind: .trainStalled, title: LF("Merge train stalled · %@", r.name), body: r.stallText,
                   actionTitle: L("View train"), actionURL: nil, rowKey: r.id, passCount: 0, failCount: 0)
        }
    }

    // MARK: runner queue

    private func runnerNotices(_ board: BoardState, prefs: Prefs) -> [Notice] {
        var out: [Notice] = []
        let limit = TimeInterval(prefs.runnerQueueMinutes * 60)
        for g in board.runners {
            if g.queued > 0, g.oldestWait >= limit {
                if runnerAlerted.insert(g.id).inserted {
                    out.append(Notice(id: "runner-\(g.id)", kind: .runnerQueue, title: LF("Runner queue too long · %@", g.name),
                                      body: LF("%1$d jobs queued, oldest %2$@ (threshold %3$d min).", g.queued, Fmt.duration(g.oldestWait), prefs.runnerQueueMinutes),
                                      actionTitle: L("View queue"), actionURL: nil, rowKey: g.id, passCount: 0, failCount: 0))
                }
            } else if g.queued == 0 {
                runnerAlerted.remove(g.id)
            }
        }
        return out
    }
}
