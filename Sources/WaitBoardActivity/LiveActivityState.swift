// What the Live Activity shows and when it starts, updates and ends. One summary card for every CI the user turned "Notify me when done" on for
// (user decision, plan A): at most `LiveSummary.maxRows` rows, failed first, then the soonest to finish, then queued, a passed one last.
// The card starts with the first such CI and takes later ones in; a CI that is over shows its result for `rowLinger`, and the card ends when every row has
// had that time. The TypeScript twin is packages/engine/src/live.ts (`advanceLive`); packages/engine/test/live/scenarios.json drives both.
import Foundation
import WaitBoardCore

public enum LiveActivityAction: Equatable {
    case none
    case start(LiveActivityState)
    case update(LiveActivityState)
    /// Ends the activity with this last state; the system keeps it on the lock screen for `LiveActivityPlanner.lingerAfterEnd`.
    case end(LiveActivityState)
}

public enum LiveSummary {
    public static let maxRows = 4
    /// How many CIs the holder follows at most (the card shows `maxRows` of them).
    public static let maxTracked = 32
    /// How long a finished CI stays on the card.
    public static let rowLinger: TimeInterval = 300
    /// Limits in UTF-8 bytes, so four rows of any text seal below the 4 KB APNs limit even uncompressed (LiveStateOpenerTests measures it).
    static let maxRepo = 32, maxRef = 24, maxName = 24, maxRunner = 16, maxURL = 100, maxKey = 64

    /// The card after this board. `prev` is what the card showed (nil: none); `tracked` is every CI the holder follows, the ones that do not fit on the card included
    /// (nil: the rows of `prev`, which is all an activity that is not the holder's knows). A CI beyond the fourth is followed all the same: when it fails it takes a
    /// place at the top, and a result that was pushed off the card is still there once there is room. nil result: nothing to show (no card, and none to start).
    /// `ended` is true when every row has had its time: the card closes with `state`, which still lists the results.
    public static func advance(prev: LiveActivityState?, tracked: [LiveRow]? = nil, board: BoardState, now: Date, hosts: Set<String> = []) -> (state: LiveActivityState, tracked: [LiveRow], ended: Bool)? {
        let known = tracked ?? prev?.rows ?? []
        let knownIds = Set(known.map(\.rowId))
        let key = rowKey
        var rows: [LiveRow] = []
        for t in known {
            if t.isFinal { rows.append(t); continue }
            if let r = board.ci.first(where: { rowKey($0.id) == t.rowId }) { rows.append(row(r, board: board, now: now, hosts: hosts)); continue }
            // gone from the board: the result list tells how it ended; without one it just closes as passed
            let res = board.results.first { rowKey($0.key) == t.rowId }
            var done = t
            done.phase = res?.outcome == .failed ? .failed : .passed
            done.failedName = res?.failedNames.first.map { cut($0, maxName) }; done.failedCount = res?.failedNames.count ?? 0
            done.done = done.phase == .passed ? t.total : t.done
            done.etaAt = nil; done.runner = nil; done.queuedSince = nil; done.finishedAt = now
            rows.append(done)
        }
        var kept = rows.filter { !($0.isFinal && now.timeIntervalSince($0.finishedAt ?? now) >= rowLinger) }
        for r in board.ci where r.notifyOn && (r.tone == .run || r.tone == .queue) && !knownIds.contains(key(r.id)) {
            guard kept.count < maxTracked else { break }
            let x = row(r, board: board, now: now, hosts: hosts)
            if !x.isFinal { kept.append(x) }
        }
        if kept.isEmpty {
            guard let prev, !prev.rows.isEmpty else { return nil }
            // everything is over and has had its time: the card closes listing the results (the newest knowledge of them, not what was last pushed)
            let results = Array(rows.sorted(by: order).prefix(maxRows))
            return (LiveActivityState(rows: results.isEmpty ? prev.rows : results, waiting: 0, fastestEtaAt: nil, startedAt: prev.startedAt, updatedAt: now), [], true)
        }
        let active = kept.filter { !$0.isFinal }
        let shown = Array(kept.sorted(by: order).prefix(maxRows))
        let state = LiveActivityState(rows: shown, waiting: active.count, fastestEtaAt: active.compactMap(\.etaAt).min(), startedAt: prev?.startedAt ?? now, updatedAt: now)
        return (state, kept, false)
    }

    /// Failed first, then the running (the soonest first, one with no estimate after those that have one), then the queued; a passed one comes last and has a place
    /// only when the others leave one, so four results that linger for five minutes never hide a CI that is still running.
    static func order(_ a: LiveRow, _ b: LiveRow) -> Bool {
        func rank(_ r: LiveRow) -> Int { switch r.phase { case .failed: return 0; case .running: return r.etaAt == nil ? 2 : 1; case .queued: return 3; case .passed: return 4 } }
        if rank(a) != rank(b) { return rank(a) < rank(b) }
        if let x = a.etaAt, let y = b.etaAt, x != y { return x < y }
        let ra = a.total - a.done, rb = b.total - b.done
        if ra != rb { return ra < rb }
        // by UTF-8 bytes, which is what the TypeScript twin compares (a string `<` there is by UTF-16 units, which puts a character above U+FFFF before U+E000...U+FFFF)
        return a.rowId.utf8.lexicographicallyPrecedes(b.rowId.utf8)
    }

    static func row(_ r: CIRow, board: BoardState, now: Date, hosts: Set<String> = []) -> LiveRow {
        let failed = r.checks.filter { $0.status == .fail }.map(\.name)
        let active = r.checks.contains { !$0.status.isComplete }
        let phase: LiveRow.Phase = r.tone == .fail || (!active && !failed.isEmpty) ? .failed : (!active && !r.checks.isEmpty) || r.tone == .pass ? .passed : (r.tone == .queue ? .queued : .running)
        // `CIRow.title` is "repo · #PR" (or "repo · branch")
        let parts = r.title.components(separatedBy: " · ")
        let minute = 60_000.0
        let etaAt: Date? = phase == .running ? r.etaSeconds.map { Date(timeIntervalSince1970: ((now.timeIntervalSince1970 * 1000 + $0 * 1000 + minute / 2) / minute).rounded(.down) * minute / 1000) } : nil
        return LiveRow(rowId: rowKey(r.id), repo: cut(parts.first ?? r.title, maxRepo), ref: cut(parts.dropFirst().first ?? "", maxRef), phase: phase,
                       done: r.checks.filter { $0.status == .pass }.count, total: r.checks.count, etaAt: etaAt,
                       failedName: phase == .failed ? failed.first.map { cut($0, maxName) } : nil, failedCount: phase == .failed ? failed.count : 0,
                       runner: phase == .queued ? r.runnerLabel.map { cut($0, maxRunner) } : nil, queuedSince: phase == .queued ? r.waitedSeconds.map { queuedSince(now: now, waited: $0) } : nil,
                       train: board.train.contains { $0.id == r.id && $0.posText == Copy.trainBoarded }, url: prURL(r.prURL, hosts: hosts),
                       finishedAt: phase == .passed || phase == .failed ? now : nil)
    }

    /// When a CI began to wait, to the nearest whole minute: the same for every poll while it waits (the TypeScript twin is `liveQueuedSince`).
    static func queuedSince(now: Date, waited: TimeInterval) -> Date {
        let ms = (now.timeIntervalSince1970 * 1000).rounded() - (waited * 1000).rounded()
        return Date(timeIntervalSince1970: ((ms + 30_000) / 60_000).rounded(.down) * 60)
    }

    /// The PR page a row opens, or nil: `https` (any case), a host that is `github.com` or one of `hosts` (the GitHub Enterprise hosts, lower case), port 443 or none,
    /// no credentials, a `/pull/` path, no whitespace or control character, at most `maxURL` UTF-8 bytes. The holder drops anything else and the widget checks again,
    /// so a state that comes through the relay can not make the lock screen open `waitboard://`, `javascript:`, plain http or another site. The TypeScript twin is `livePRURL`.
    public static func prURL(_ text: String?, hosts: Set<String> = []) -> String? {
        guard let text, text.utf8.count <= maxURL, !text.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7f }) else { return nil }
        let u = Array(text.utf8)
        guard u.count > 8, String(decoding: u[0..<8], as: UTF8.self).lowercased() == "https://" else { return nil }
        let rest = u[8...]
        guard let slash = rest.firstIndex(where: { $0 == 0x2f || $0 == 0x3f || $0 == 0x23 }), rest[slash] == 0x2f else { return nil }
        var host = Array(rest[rest.startIndex..<slash])
        if host.suffix(4).elementsEqual(":443".utf8) { host.removeLast(4) }
        guard !host.isEmpty, host.allSatisfy({ $0 < 0x80 && $0 != 0x40 && $0 != 0x3a }) else { return nil }
        let name = String(decoding: host, as: UTF8.self).lowercased()
        guard name == "github.com" || hosts.contains(name) else { return nil }
        let path = rest[slash...].prefix { $0 != 0x3f && $0 != 0x23 }
        return String(decoding: path, as: UTF8.self).contains("/pull/") ? text : nil
    }

    /// At most `n` UTF-8 bytes, cut between grapheme clusters (an emoji with its modifiers, a letter with its accents stay whole), the last character "…" when it was cut.
    /// The TypeScript twin is `cutText`; it breaks clusters by a simpler rule, so on rare scripts the two can cut at another place (both results are valid and within `n`).
    static func cut(_ s: String, _ n: Int) -> String {
        guard s.utf8.count > n else { return s }
        var out = "", bytes = 0
        for ch in s {
            let w = String(ch).utf8.count
            if bytes + w > n - 3 { break }
            out.append(ch); bytes += w
        }
        return out + "…"
    }

    /// The id a row has on the card: itself, or for a long one (a branch name) its start and the FNV-1a hash of all of it, so two long ids stay apart.
    static func rowKey(_ id: String) -> String {
        guard id.utf8.count > maxKey else { return id }
        var h: UInt32 = 0x811c9dc5
        for b in id.utf8 { h = (h ^ UInt32(b)) &* 0x01000193 }
        var head = String.UnicodeScalarView(), bytes = 0
        for u in id.unicodeScalars { let w = String(u).utf8.count; if bytes + w > maxKey - 12 { break }; head.append(u); bytes += w }
        return String(head) + "~" + String(format: "%08x", h)
    }

    /// What changed enough to be worth a push: everything but the clock.
    public static func sameContent(_ a: LiveActivityState, _ b: LiveActivityState) -> Bool {
        a.rows == b.rows && a.waiting == b.waiting && a.fastestEtaAt == b.fastestEtaAt
    }
}

public enum LiveActivityPlanner {
    public static let lingerAfterEnd: TimeInterval = 300

    /// `current` is the card the running activity shows (nil: none). Pure, so the decision is testable without ActivityKit.
    public static func plan(board: BoardState, current: LiveActivityState?, now: Date, hosts: Set<String> = SafeURL.configuredHosts()) -> LiveActivityAction {
        plan(board: board, current: current, tracked: nil, now: now, hosts: hosts).action
    }

    /// The same, and the CIs followed after this board (`tracked` of the last call, nil before the first): the ones beyond the card's rows are not lost between calls.
    public static func plan(board: BoardState, current: LiveActivityState?, tracked: [LiveRow]?, now: Date, hosts: Set<String> = SafeURL.configuredHosts()) -> (action: LiveActivityAction, tracked: [LiveRow]) {
        guard let next = LiveSummary.advance(prev: current, tracked: tracked, board: board, now: now, hosts: hosts) else { return (.none, []) }
        if next.ended { return (.end(next.state), []) }
        guard let cur = current else { return (.start(next.state), next.tracked) }
        return (LiveSummary.sameContent(next.state, cur) ? .none : .update(next.state), next.tracked)
    }
}
