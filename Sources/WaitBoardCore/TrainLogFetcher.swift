// Keeps the departure log of one merge train repo up to date from GitHub, asking for as little as possible. All requests are plain REST GETs
// through the shared client (ETag, category `train`):
//  - a repo with no history at all, or one backfilled by a build allowed fewer pages: its closed PRs of the base branch once (newest created
//    first, up to `backfillPages` pages, back to `backfillDays` days)
//  - afterwards: closed PRs newest updated first, stopping at the first one that is already known (`TrainLog.incrementalPage`); only when the open train
//    disappeared or the log window is open and the last update is `refreshEvery` old. Nothing runs on a timer.
//  - per train that ended: one read of its comments (the integrator's last 🚂 comment says how it ended); per member: its title and author
//    from the same closed list, else the permanent cache, else one `pulls/{n}` request. A finished train is never fetched again.
import Foundation

public enum TrainLogFetcher {
    public static let backfillDays = 30
    public static let backfillPages = 30
    public static let refreshEvery: TimeInterval = 15 * 60
    /// Per refresh, so a first backfill spreads over a few rounds instead of one burst
    static let maxComments = 8
    static let maxLookups = 20
    static let maxStale = 6
    static let perPage = 100
    static let incrementalPages = 3
    static let commentPages = 5

    struct Budget { var comments = maxComments; var lookups = maxLookups; var stale = maxStale }

    /// One GET, only while the device may still ask (it lost the lease, or went degraded: nothing more leaves).
    static func ask(_ client: GitHubClient, _ mayAsk: () -> Bool, _ path: String) -> Result<GitHubClient.RESTResult, GitHubFailure> {
        guard mayAsk() else { return .failure(.offline) }
        return attempt { try client.rest(path, category: .train) }
    }

    private static func encode(_ s: String) -> String { URLSafety.component(s) }

    // MARK: the train on the road

    /// The open train PR as a run that is still out. No request: the details already fetched for the board are enough.
    /// What an earlier round learned about its members is kept.
    public static func recordOpen(_ t: TrainPRInfo, repo: String, titles: [Int: String] = [:], history: History, now: Date) {
        let existing = history.trainRun(repo: repo, number: t.number)
        guard existing == nil || existing?.outcome == .onTheRoad else { return }
        let members = t.members.map { n -> TrainRunMember in
            if let e = existing?.members.first(where: { $0.number == n }), !e.title.isEmpty { return e }
            return TrainRunMember(number: n, title: titles[n] ?? "", author: nil, url: "https://github.com/\(repo)/pull/\(n)", merged: false)
        }
        // written only while the row is still open: a refresh may have closed it since it was read above
        history.saveOpenTrainRun(TrainRun(repo: repo, number: t.number, title: t.title, url: t.url, startedAt: t.createdAt ?? existing?.startedAt ?? now,
                                      endedAt: nil, outcome: .onTheRoad, members: members, author: t.author))
    }

    // MARK: refresh

    /// One round for one repo. A failure that says the whole account is out of quota comes back as a failure; a missing or forbidden piece is skipped.
    public static func refresh(client: GitHubClient, config: TrainConfig, history: History, now: Date, openTrain: TrainPRInfo?, mayAsk: () -> Bool = { true }) -> Result<Void, GitHubFailure> {
        guard config.isValid else { return .success(()) }
        let slug = config.repo
        history.reopenUnknownTrainRuns(repo: slug, classifier: TrainLog.classifierVersion)
        let known = history.trainRuns(repo: slug, since: .distantPast)
        // a train on the road recorded by the poll is not history: the first look still backfills
        let backfill = (!known.contains { $0.outcome.isFinished } && history.trainLogBackfilledAt(repo: slug) == nil)
            // an earlier backfill that was allowed fewer pages may have stopped short of `backfillDays`: read back once more
            || (history.trainLogBackfilledAt(repo: slug) != nil && history.trainLogBackfillPages(repo: slug) < backfillPages)
        let cutoff = now.addingTimeInterval(-Double(backfillDays) * 86400)
        let settled = Set(known.filter { $0.resolved && $0.outcome.isFinished }.map(\.number))
        // the newest close this device itself has read (never one from another device's snapshot, never in the future)
        let latestClosed = history.trainLogLatestClosedAt(repo: slug).map { min($0, now) }

        // 1. the closed list: the first look goes back by creation date; later ones go by last update and stop at what is known
        var closed: [[String: Any]] = []
        var complete = true
        var page = 1
        var more = true
        let sort = backfill ? "created" : "updated"
        while more {
            switch ask(client, mayAsk, "repos/\(slug)/pulls?state=closed&base=\(encode(config.base))&sort=\(sort)&direction=desc&per_page=\(perPage)&page=\(page)") {
            case .success(let r):
                let list = (r.json as? [[String: Any]]) ?? []
                if backfill {
                    closed += list
                    let oldest = list.compactMap { Date.parseISO($0["created_at"] as? String) }.min()
                    more = TrainLog.wantsAnotherPage(page: page, count: list.count, perPage: perPage, oldestCreated: oldest, cutoff: cutoff, maxPages: backfillPages)
                } else {
                    let items = list.map { (number: $0["number"] as? Int ?? 0, isTrain: TrainFetcher.isTrain($0, config: config), updatedAt: Date.parseISO($0["updated_at"] as? String)) }
                    let r = TrainLog.incrementalPage(items, settled: settled, latestClosedAt: latestClosed)
                    closed += list.prefix(r.consumed)
                    more = !r.stop && list.count >= perPage && page < incrementalPages
                }
                page += 1
            case .failure(let f):
                if f == .notFound || f == .forbidden {
                    // nothing to read here, and asking again at every poll would not change that
                    if backfill { history.markTrainLogBackfilled(repo: slug, at: now, pages: backfillPages) }
                    return .success(())
                }
                if page == 1 { return .failure(f) }
                complete = false
                more = false
            }
        }
        let index = Dictionary(closed.compactMap { p in (p["number"] as? Int).map { ($0, p) } }, uniquingKeysWith: { a, _ in a })

        // 2. what needs settling: trains seen in the list that are new or unsettled, then older rows still open or unsettled
        var work: [(run: TrainRun, pull: [String: Any]?)] = []
        var seen = Set<Int>()
        for p in closed {
            guard let r = TrainLog.run(from: p, config: config), r.startedAt >= cutoff else { continue }
            if let stored = history.trainRun(repo: slug, number: r.number), stored.resolved, stored.outcome.isFinished { continue }
            seen.insert(r.number)
            work.append((merge(r, with: history.trainRun(repo: slug, number: r.number)), p))
        }
        var budget = Budget()
        for stored in history.unsettledTrainRuns(repo: slug) where !seen.contains(stored.number) && stored.number != openTrain?.number {
            if stored.outcome == .onTheRoad {
                // it left the open list: ask for it by number
                guard budget.stale > 0 else { continue }
                budget.stale -= 1
                switch ask(client, mayAsk, "repos/\(slug)/pulls/\(stored.number)") {
                case .success(let r): if let p = r.json as? [String: Any], let run = TrainLog.run(from: p, config: config) { work.append((merge(run, with: stored), p)) }
                case .failure(let f): if case .rateLimited = f { return .failure(f) }
                }
            } else {
                work.append((stored, nil))
            }
        }

        // 3. settle them
        for item in work.sorted(by: { $0.run.startedAt > $1.run.startedAt }) {
            switch settle(item.run, pull: item.pull, client: client, mayAsk: mayAsk, config: config, history: history, index: index, budget: &budget, now: now) {
            case .success(let run): history.saveTrainRun(run)
            case .failure(let f): return .failure(f)
            }
        }
        if backfill && complete { history.markTrainLogBackfilled(repo: slug, at: now, pages: backfillPages) }
        let closes = closed.compactMap { p -> Date? in TrainFetcher.isTrain(p, config: config) ? Date.parseISO(p["closed_at"] as? String) : nil }.filter { $0 <= now }
        if let newest = closes.max() { history.markTrainLogLatestClosed(repo: slug, at: max(newest, latestClosed ?? .distantPast)) }
        history.markTrainLogUpdated(repo: slug, at: now)
        return .success(())
    }

    /// A run read from the PR list, keeping the member details an earlier round filled in.
    static func merge(_ fresh: TrainRun, with stored: TrainRun?) -> TrainRun {
        guard let stored else { return fresh }
        var out = fresh
        out.members = fresh.members.map { m in stored.members.first(where: { $0.number == m.number && !$0.title.isEmpty }) ?? m }
        // how it ended is read once
        if fresh.outcome.isFinished, stored.outcome != .unknown, stored.outcome.isFinished { out.outcome = stored.outcome; out.removed = stored.removed; out.reason = stored.reason }
        return out
    }

    private static func settle(_ input: TrainRun, pull: [String: Any]?, client: GitHubClient, mayAsk: () -> Bool, config: TrainConfig, history: History,
                               index: [Int: [String: Any]], budget: inout Budget, now: Date) -> Result<TrainRun, GitHubFailure> {
        var run = input
        let slug = config.repo
        guard run.endedAt != nil else { return .success(run) }   // still out: nothing to read yet

        // how it ended: the integrator's last 🚂 comment on the train PR
        var commentRead = run.resolved || (run.outcome != .unknown && run.outcome != .onTheRoad)
        if !commentRead {
            if budget.comments > 0 {
                budget.comments -= 1
                // the closing comment is the last one: read pages until a short one (a train with more than `commentPages` full pages stays unread)
                var comments: [(author: String?, body: String)] = []
                var page = 1
                var full = true
                var failed: GitHubFailure?
                while full {
                    switch ask(client, mayAsk, "repos/\(slug)/issues/\(run.number)/comments?per_page=\(perPage)&page=\(page)") {
                    case .success(let r):
                        let list = r.json as? [[String: Any]] ?? []
                        comments += list.map { (author: ($0["user"] as? [String: Any])?["login"] as? String, body: ($0["body"] as? String) ?? "") }
                        full = list.count >= perPage
                        page += 1
                        if full && page > commentPages { failed = .malformed; full = false }
                    case .failure(let f): failed = f; full = false
                    }
                }
                switch failed {
                case nil:
                    // only the integrators (the train PR's own author, or an account whose trains landed) are believed: anybody can write a 🚂 comment
                    let body = TrainLog.closingComment(comments, prAuthor: run.author, integrators: history.trainIntegrators(repo: slug))
                    let c = TrainLog.classify(comment: body, merged: run.outcome == .landed || pull?["merged_at"] is String, members: run.members.map(\.number))
                    run.outcome = c.outcome; run.removed = c.removed; run.reason = c.reason
                    commentRead = true
                case .notFound?, .forbidden?: commentRead = true
                case .rateLimited?: return .failure(failed!)
                case .offline?: return .failure(.offline)
                default: break
                }
            }
        }

        // who rode: from the closed list, the permanent cache, else one request each
        var membersDone = true
        var members: [TrainRunMember] = []
        for m in run.members {
            // a member in the closed list is over: keep what GitHub says of it, which also tells who the repo's integrators are (History.trainIntegrators)
            let listed = index[m.number].flatMap { member($0, slug: slug) }
            if let info = listed { history.cacheTrainMember(repo: slug, info, at: now) }
            if !m.title.isEmpty { members.append(m); continue }
            if let info = listed { members.append(info); continue }
            if let cached = history.cachedTrainMember(repo: slug, number: m.number) { members.append(cached); continue }
            guard budget.lookups > 0 else { members.append(m); membersDone = false; continue }
            budget.lookups -= 1
            switch ask(client, mayAsk, "repos/\(slug)/pulls/\(m.number)") {
            case .success(let r):
                guard let p = r.json as? [String: Any], let info = member(p, slug: slug) else { members.append(m); continue }
                members.append(info)
                // only a PR that is over stays the same: an open one may still be merged
                if (p["state"] as? String) == "closed" { history.cacheTrainMember(repo: slug, info, at: now) }
            case .failure(let f):
                if case .rateLimited = f { return .failure(f) }
                if f == .notFound || f == .forbidden { members.append(m) } else { members.append(m); membersDone = false }
            }
        }
        run.members = members.map { m in
            var m = m
            if run.outcome == .landed { m.merged = true }
            return m
        }
        run.resolved = commentRead && membersDone
        return .success(run)
    }

    /// A PR from the pulls API as a member of a train.
    static func member(_ p: [String: Any], slug: String) -> TrainRunMember? {
        guard let n = p["number"] as? Int else { return nil }
        return TrainRunMember(number: n, title: (p["title"] as? String) ?? "", author: (p["user"] as? [String: Any])?["login"] as? String,
                              url: (p["html_url"] as? String) ?? "https://github.com/\(slug)/pull/\(n)", merged: (p["merged_at"] as? String) != nil)
    }
}

/// Decides when the log asks GitHub, and runs the refresh on a quiet background queue. Only the device that holds the lease asks (`canFetch`);
/// the others read what they have, and what the holder shares (`TrainLogSnapshot`).
public final class TrainLogRecorder {
    private let client: GitHubClient
    private let history: History
    private var lastRefresh: [String: Date] = [:]
    private var running = Set<String>()
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "waitboard.trainlog", qos: .utility)
    /// Runs a piece of work off the poll; tests run it inline.
    var dispatch: (@escaping () -> Void) -> Void
    /// Below this share of the hourly quota nothing extra is asked for
    static let quotaFloor = 0.15
    /// Batches one refresh may chain while trains are still unsettled, and the pause between them
    static let maxCatchUpRounds = 40
    static let catchUpPause: TimeInterval = 2
    /// Waits between catch-up batches; tests skip the wait.
    var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    /// False on a follower and while degraded: no request leaves.
    public var canFetch: () -> Bool = { true }
    /// Called after a refresh that wrote to the log (the window reloads).
    public var onChange: (() -> Void)?

    public init(client: GitHubClient, history: History) {
        self.client = client; self.history = history
        dispatch = { [queue] work in queue.async(execute: work) }
    }

    /// The reasons to ask GitHub: the repo has no history at all yet, or the open train is gone or replaced. Time alone is never one.
    static func shouldRefreshOnPoll(hasHistory: Bool, previous: TrainPRInfo?, current: TrainPRInfo?) -> Bool {
        if !hasHistory { return true }
        if let previous, previous.number != current?.number { return true }
        return false
    }

    /// The log window is open: refresh when the last refresh of this device is at least `refreshEvery` old.
    static func shouldRefreshOnOpen(last: Date?, now: Date) -> Bool { last.map { now.timeIntervalSince($0) >= TrainLogFetcher.refreshEvery - 2 } ?? true }

    /// Each poll: record the train on the road (no request) and refresh only when the train disappeared (or the repo has no history).
    public func observe(config: TrainConfig, previous: TrainData?, current: TrainData, now: Date) {
        guard current.readable, !current.configInvalid else { return }
        // looked at before the open train is written, which would otherwise count as history
        let hasHistory = history.trainLogBackfilledAt(repo: config.repo) != nil || history.trainRuns(repo: config.repo, since: .distantPast).contains { $0.outcome.isFinished }
        if let t = current.train {
            let titles = Dictionary((current.passengers + current.removed).map { ($0.number, $0.title) }, uniquingKeysWith: { a, _ in a })
            TrainLogFetcher.recordOpen(t, repo: config.repo, titles: titles, history: history, now: now)
        }
        guard Self.shouldRefreshOnPoll(hasHistory: hasHistory, previous: previous?.train, current: current.train) else { return }
        start(config: config, openTrain: current.train, now: now)
    }

    /// The window was opened for this repo. Returns false when nothing is asked (not the holder, or refreshed recently).
    @discardableResult
    public func windowOpened(config: TrainConfig, openTrain: TrainPRInfo?, now: Date) -> Bool {
        lock.lock(); let last = lastRefresh[config.id]; lock.unlock()
        guard Self.shouldRefreshOnOpen(last: last, now: now) else { return false }
        return start(config: config, openTrain: openTrain, now: now)
    }

    @discardableResult
    private func start(config: TrainConfig, openTrain: TrainPRInfo?, now: Date) -> Bool {
        guard canFetch() else { return false }
        lock.lock()
        let go = !running.contains(config.id) && (client.rateFraction ?? 1) >= Self.quotaFloor
        if go { running.insert(config.id); lastRefresh[config.id] = now }
        lock.unlock()
        guard go else { return false }
        dispatch { [self] in
            // A refresh settles a few trains at most; a first backfill leaves most of them unsettled. Keep going in batches while each one
            // settles something, the lease is still held and the quota allows, so the log is complete in minutes instead of over many train closings.
            func unsettledCount() -> Int { history.unsettledTrainRuns(repo: config.repo).filter { $0.number != openTrain?.number }.count }
            var round = 0
            var unsettled = unsettledCount()
            while true {
                let result = TrainLogFetcher.refresh(client: client, config: config, history: history, now: round == 0 ? now : Date(), openTrain: openTrain, mayAsk: canFetch)
                guard case .success = result else { break }
                onChange?()
                round += 1
                let left = unsettledCount()
                // a first backfill starts with nothing stored: its first batch counts as progress when it left work behind
                guard left > 0, left < unsettled || (round == 1 && unsettled == 0), round < Self.maxCatchUpRounds, canFetch(), (client.rateFraction ?? 1) >= Self.quotaFloor else { break }
                unsettled = left
                pause(Self.catchUpPause)
            }
            lock.lock(); running.remove(config.id); lock.unlock()
        }
        return true
    }
}
