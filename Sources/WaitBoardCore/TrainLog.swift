// The departure log of a merge train repo: every train that left (when, who rode, how it ended, how long it ran), kept locally in SQLite.
// The outcome of a closed train is read from the integrator's last 🚂 comment on the train PR; the reasons follow
// plugins/merge-train/skills/adopt-merge-train/kit/train.mjs (`closeTrain` and `dropMember`).
import Foundation

public enum TrainOutcome: String, Codable, Equatable, CaseIterable {
    /// The train PR is still open
    case onTheRoad
    /// All members merged
    case landed
    /// CI failed, or a member was removed / failed to merge
    case failed
    /// Closed so the next tick reassembles (members changed, base advanced, meta not trusted)
    case voided
    case unknown

    public var isFinished: Bool { self != .onTheRoad }

    /// A value this build does not know reads as unknown, so a newer device's outcome does not spoil the rest of a snapshot.
    public init(from decoder: Decoder) throws {
        self = (try? decoder.singleValueContainer().decode(String.self)).flatMap(TrainOutcome.init(rawValue:)) ?? .unknown
    }
}

public struct TrainRunMember: Codable, Equatable, Identifiable {
    public var id: Int { number }
    public var number: Int
    public var title: String
    public var author: String?
    public var url: String
    public var merged: Bool
    public init(number: Int, title: String, author: String?, url: String, merged: Bool) {
        self.number = number; self.title = title; self.author = author; self.url = url; self.merged = merged
    }
}

/// One train that left the station.
public struct TrainRun: Codable, Equatable, Identifiable {
    public var id: String { "\(repo.lowercased())#\(number)" }
    public var repo: String
    public var number: Int
    public var title: String
    public var url: String
    public var startedAt: Date
    public var endedAt: Date?
    public var outcome: TrainOutcome
    public var members: [TrainRunMember]
    /// Members the integrator sent back (failed trains)
    public var removed: [Int]
    /// Why, cut to `TrainLog.reasonLimit` characters
    public var reason: String?
    /// The closing comment was read and every member has its title: nothing more to fetch for this train
    public var resolved: Bool
    /// The integrator's login (the train PR's author): only its 🚂 comments say how the train ended
    public var author: String?

    public init(repo: String, number: Int, title: String, url: String, startedAt: Date, endedAt: Date?, outcome: TrainOutcome,
                members: [TrainRunMember], removed: [Int] = [], reason: String? = nil, resolved: Bool = false, author: String? = nil) {
        self.repo = repo; self.number = number; self.title = title; self.url = url; self.startedAt = startedAt; self.endedAt = endedAt
        self.outcome = outcome; self.members = members; self.removed = removed; self.reason = reason; self.resolved = resolved; self.author = author
    }

    /// How long the train ran; nil while it is on the road.
    public var duration: TimeInterval? { endedAt.map { max(0, $0.timeIntervalSince(startedAt)) } }
}

public struct TrainClosure: Equatable {
    public var outcome: TrainOutcome
    public var removed: [Int]
    public var reason: String?
}

public enum TrainLog {
    /// Closed trains older than this are dropped from the local history.
    public static let retentionDays = 90
    public static let reasonLimit = 240

    // MARK: outcome of a closed train

    /// What the last 🚂 comment on a closed train PR says about how it ended. `members` are the numbers recorded in the PR body
    /// (a train closed because its only member failed names no number in the comment); `merged` is the train PR's own merged flag.
    public static func classify(comment: String?, merged: Bool = false, members: [Int] = []) -> TrainClosure {
        func done(_ o: TrainOutcome, removed: [Int] = [], reason: String? = nil) -> TrainClosure {
            TrainClosure(outcome: o, removed: removed, reason: reason.map { clip($0) })
        }
        let text = (comment ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let closed = "🚂 Train closed:"
        if text.hasPrefix(closed) {
            let rest = firstParagraph(String(text.dropFirst(closed.count)))
            if rest.hasPrefix("All members merged") { return done(.landed) }
            if let (n, why) = removal(rest) { return done(.failed, removed: [n], reason: why) }
            if rest.hasPrefix("CI failed; the only member was removed") { return done(.failed, removed: members.count == 1 ? members : [], reason: "CI failed") }
            if rest.hasPrefix("CI failed") { return done(.failed, reason: rest) }
            if rest.hasPrefix("Members "), rest.contains(" changed") { return done(.voided, reason: rest) }
            if rest.contains("advanced from a direct merge") || rest.hasPrefix("Meta is not trustworthy") || rest.range(of: #"^#\d+ changed"#, options: .regularExpression) != nil {
                return done(.voided, reason: rest)
            }
            return done(merged ? .landed : .unknown, reason: rest)
        }
        // kits before 0.3 wrote their comments in Chinese
        let closedZh = "🚂 關閉列車："
        if text.hasPrefix(closedZh) {
            let rest = firstParagraph(String(text.dropFirst(closedZh.count)))
            if rest.hasPrefix("成員全部 merge") { return done(.landed) }
            if let (n, why) = removal(rest, marker: " 被移出（", open: "（", close: "）") { return done(.failed, removed: [n], reason: why) }
            if rest.hasPrefix("CI 紅，唯一成員已移出") { return done(.failed, removed: members.count == 1 ? members : [], reason: "CI failed") }
            if rest.hasPrefix("CI 紅") { return done(.failed, reason: rest) }
            if rest.contains("被直接 merge 而前進") || rest.hasPrefix("meta 不可信") || (rest.hasPrefix("成員 ") && rest.contains("有變動")) {
                return done(.voided, reason: rest)
            }
            return done(merged ? .landed : .unknown, reason: rest)
        }
        // a member whose merge failed halts the integrator; the train PR is then closed by hand
        if text.hasPrefix("🚂 #"), text.range(of: #"^🚂 #\d+ (merge failed|merge 失敗)"#, options: .regularExpression) != nil {
            let n = Int(text.dropFirst(3).prefix { $0.isNumber })
            return done(.failed, removed: n.map { [$0] } ?? [], reason: firstParagraph(String(text.dropFirst(2))))
        }
        return done(merged ? .landed : .unknown)
    }

    /// `#4849 was removed (Train #4894 failed (lint); ...)`: the number and the text of the outermost parentheses.
    static func removal(_ s: String, marker: String = " was removed (", open: Character = "(", close: Character = ")") -> (Int, String)? {
        guard s.hasPrefix("#") else { return nil }
        let digits = s.dropFirst().prefix { $0.isNumber }
        guard let n = Int(digits) else { return nil }
        let rest = s.dropFirst(1 + digits.count)
        guard rest.hasPrefix(marker) else { return nil }
        var depth = 1
        var out = ""
        for ch in rest.dropFirst(marker.count) {
            if ch == open { depth += 1 } else if ch == close { depth -= 1; if depth == 0 { break } }
            out.append(ch)
        }
        return (n, out)
    }

    /// The comment that says how a train ended: the last 🚂 comment written by the train PR's own author or by another integrator of the repo (an account
    /// whose trains have landed members; integrators hand over, and one may close another's train). Anyone can comment on a PR, so a 🚂 comment from any
    /// other account, or any comment when the author is unknown, is ignored. Logins compare without regard to case.
    /// Bumped when the classification reads comments differently: trains stored as unknown under an older version are read once more.
    public static let classifierVersion = 4

    /// The accounts whose 🚂 comments are believed: the authors of train PRs and the repo's known integrators, lowercased. Anyone can comment on a PR.
    public static func trustedAuthors(_ prAuthors: [String?], integrators: Set<String>) -> Set<String> {
        Set((prAuthors.compactMap { $0 } + integrators).map { $0.lowercased() }.filter { !$0.isEmpty })
    }

    public static func isTrusted(_ author: String?, _ trusted: Set<String>) -> Bool { author.map { trusted.contains($0.lowercased()) } ?? false }

    public static func closingComment(_ comments: [(author: String?, body: String)], prAuthor: String?, integrators: Set<String> = []) -> String? {
        guard let prAuthor, !prAuthor.isEmpty else { return nil }
        let allowed = trustedAuthors([prAuthor], integrators: integrators)
        let trusted = comments.filter { isTrusted($0.author, allowed) }.map { $0.body.trimmingCharacters(in: .whitespacesAndNewlines) }
        // the kit closes with "🚂 Train closed: …" (before 0.3 "🚂 關閉列車：…"); an integrator may add a free-form 🚂 note after it, which must not hide how the train ended
        return trusted.last { $0.range(of: "🚂 Train closed", options: [.anchored, .caseInsensitive]) != nil || $0.hasPrefix("🚂 關閉列車") } ?? trusted.last { $0.hasPrefix("🚂") }
    }

    /// One page of the closed list when it is asked newest-updated first, for a repo whose history is known: the train PRs to read (those not yet settled),
    /// how many items of the page count, and whether to stop. A settled train is skipped, not a reason to stop (a newer one may follow it when updates are
    /// uneven); the walk stops at the first PR not updated after `latestClosedAt`, the newest close this device itself has read, because nothing newer follows it.
    public static func incrementalPage(_ items: [(number: Int, isTrain: Bool, updatedAt: Date?)], settled: Set<Int>, latestClosedAt: Date?) -> (take: [Int], consumed: Int, stop: Bool) {
        var take: [Int] = []
        for (index, i) in items.enumerated() {
            if let known = latestClosedAt, let u = i.updatedAt, u <= known { return (take, index, true) }
            if i.isTrain, !settled.contains(i.number) { take.append(i.number) }
        }
        return (take, items.count, false)
    }

    static func firstParagraph(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.components(separatedBy: "\n\n").first?.replacingOccurrences(of: "\n", with: " ") ?? t
    }

    static func clip(_ s: String) -> String { clip(s, reasonLimit) }

    /// Cut to `limit` Unicode scalars (so a port in any language counts the same), the last one an ellipsis when something was cut.
    static func clip(_ s: String, _ limit: Int) -> String {
        let scalars = s.unicodeScalars
        guard scalars.count > limit else { return s }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scalars.prefix(limit - 1))
        return String(out) + "…"
    }

    // MARK: a train PR as a run

    /// A train PR (open or closed) as the pulls API returns it. Members come from the body's meta block; their titles are filled in later.
    static func run(from p: [String: Any], config: TrainConfig) -> TrainRun? {
        guard TrainFetcher.isTrain(p, config: config), let n = p["number"] as? Int, let started = Date.parseISO(p["created_at"] as? String) else { return nil }
        let slug = config.repo
        let ended = Date.parseISO(p["closed_at"] as? String)
        let isOpen = (p["state"] as? String) == "open" || ended == nil
        let numbers = TrainFetcher.members(body: (p["body"] as? String) ?? "")
        let members = numbers.map { TrainRunMember(number: $0, title: "", author: nil, url: "https://github.com/\(slug)/pull/\($0)", merged: false) }
        return TrainRun(repo: slug, number: n, title: (p["title"] as? String) ?? "", url: (p["html_url"] as? String) ?? "https://github.com/\(slug)/pull/\(n)",
                        startedAt: started, endedAt: isOpen ? nil : ended, outcome: isOpen ? .onTheRoad : (p["merged_at"] is String ? .landed : .unknown), members: members,
                        author: (p["user"] as? [String: Any])?["login"] as? String)
    }

    /// Paging of the closed list (newest created first): another page is worth asking for while this one was full, still holds PRs
    /// newer than `cutoff`, and the page limit is not reached.
    public static func wantsAnotherPage(page: Int, count: Int, perPage: Int = 100, oldestCreated: Date?, cutoff: Date, maxPages: Int) -> Bool {
        guard page < maxPages, count >= perPage, let oldest = oldestCreated else { return false }
        return oldest > cutoff
    }
}

// MARK: - statistics

public enum TrainLogRange: String, CaseIterable, Identifiable {
    case day, week, month
    public var id: String { rawValue }
    public var days: Int { self == .day ? 1 : self == .week ? 7 : 30 }
    public var seconds: TimeInterval { TimeInterval(days) * 86400 }
}

public struct TrainLogSummary: Equatable {
    public var departures = 0
    public var landed = 0
    public var failed = 0
    public var voided = 0
    public var onTheRoad = 0
    /// Mean time between consecutive departures
    public var averageInterval: TimeInterval?
    /// Median running time of the trains that ended
    public var medianDuration: TimeInterval?
    /// Distinct PRs that rode
    public var carriedPRs = 0
}

public struct TrainDayCount: Equatable, Identifiable {
    public var id: Date { day }
    public let day: Date
    public let count: Int
}

public enum TrainLogStats {
    public static func summary(_ runs: [TrainRun]) -> TrainLogSummary {
        var s = TrainLogSummary()
        s.departures = runs.count
        for r in runs {
            switch r.outcome {
            case .landed: s.landed += 1
            case .failed: s.failed += 1
            case .voided: s.voided += 1
            case .onTheRoad: s.onTheRoad += 1
            case .unknown: break
            }
        }
        let starts = runs.map(\.startedAt).sorted()
        if starts.count > 1 { s.averageInterval = zip(starts.dropFirst(), starts).map { $0.timeIntervalSince($1) }.reduce(0, +) / Double(starts.count - 1) }
        s.medianDuration = median(runs.compactMap(\.duration))
        s.carriedPRs = Set(runs.flatMap { $0.members.map(\.number) }).count
        return s
    }

    /// The runs that left inside `[now - range, now]`, repo by repo.
    public static func within(_ runs: [TrainRun], range: TrainLogRange, now: Date) -> [TrainRun] {
        let from = now.addingTimeInterval(-range.seconds)
        return runs.filter { $0.startedAt >= from && $0.startedAt <= now.addingTimeInterval(60) }
    }

    /// Departures per calendar day, oldest first, the last `days` days ending with the day of `now` (days without a train count 0).
    public static func dailyCounts(_ runs: [TrainRun], days: Int, now: Date, calendar: Calendar = .current) -> [TrainDayCount] {
        let today = calendar.startOfDay(for: now)
        let counts = Dictionary(grouping: runs) { calendar.startOfDay(for: $0.startedAt) }.mapValues(\.count)
        return (0..<max(1, days)).reversed().compactMap { back in
            calendar.date(byAdding: .day, value: -back, to: today).map { TrainDayCount(day: $0, count: counts[$0] ?? 0) }
        }
    }
}
