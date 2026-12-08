// The departure log as it travels between devices: the holder's DeviceManifest and the handoff carry a compact snapshot, and every device merges the
// newest one it sees into its own SQLite. Wire format and rules: docs/relay/DESIGN.md "Departure log snapshot"; shared fixtures in test/trainlog/.
// Everything here is a pure function so the TypeScript engine can port it line by line.
import Foundation

public struct TrainLogSnapshot: Codable, Equatable {
    public static let currentSchema = 1
    /// What the whole snapshot (compact JSON, UTF-8) may weigh
    public static let maxBytes = 64 * 1024
    public static let windowDays = 30
    public static let titleLimit = 80
    public static let reasonLimit = 160

    /// An element that reads as nil instead of failing the whole array.
    struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) { value = try? T(from: decoder) }
    }

    public struct Member: Codable, Equatable {
        public var number: Int
        public var title: String
        public var author: String?
        /// Absent when it is the usual `https://github.com/<repo>/pull/<number>`
        public var url: String?
        public var merged: Bool
    }

    public struct Run: Codable, Equatable {
        public var number: Int
        public var title: String
        public var url: String?
        public var startedAt: Date
        public var endedAt: Date?
        public var outcome: TrainOutcome
        public var author: String?
        public var members: [Member]
        /// Absent when empty
        public var removed: [Int]?
        public var reason: String?
        public var resolved: Bool

        private enum CodingKeys: String, CodingKey { case number, title, url, startedAt, endedAt, outcome, author, members, removed, reason, resolved }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            number = try c.decode(Int.self, forKey: .number)
            title = try c.decode(String.self, forKey: .title)
            url = try? c.decodeIfPresent(String.self, forKey: .url)
            startedAt = try c.decode(Date.self, forKey: .startedAt)
            endedAt = try? c.decodeIfPresent(Date.self, forKey: .endedAt)
            outcome = (try? c.decode(TrainOutcome.self, forKey: .outcome)) ?? .unknown
            author = try? c.decodeIfPresent(String.self, forKey: .author)
            members = ((try? c.decode([Lossy<Member>].self, forKey: .members)) ?? []).compactMap(\.value)
            removed = try? c.decodeIfPresent([Int].self, forKey: .removed)
            reason = try? c.decodeIfPresent(String.self, forKey: .reason)
            resolved = (try? c.decode(Bool.self, forKey: .resolved)) ?? false
        }

        public init(number: Int, title: String, url: String?, startedAt: Date, endedAt: Date?, outcome: TrainOutcome, author: String?, members: [Member], removed: [Int]?, reason: String?, resolved: Bool) {
            self.number = number; self.title = title; self.url = url; self.startedAt = startedAt; self.endedAt = endedAt; self.outcome = outcome; self.author = author
            self.members = members; self.removed = removed; self.reason = reason; self.resolved = resolved
        }
    }

    public struct Repo: Codable, Equatable {
        public var repo: String
        public var runs: [Run]

        private enum CodingKeys: String, CodingKey { case repo, runs }

        public init(repo: String, runs: [Run]) { self.repo = repo; self.runs = runs }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            repo = try c.decode(String.self, forKey: .repo)
            runs = ((try? c.decode([Lossy<Run>].self, forKey: .runs)) ?? []).compactMap(\.value)
        }
    }

    public var schema: Int = TrainLogSnapshot.currentSchema
    public var generatedAt: Date
    public var repos: [Repo]

    public init(generatedAt: Date, repos: [Repo]) { self.generatedAt = generatedAt; self.repos = repos }

    private enum CodingKeys: String, CodingKey { case schema, generatedAt, repos }

    /// Never throws: a snapshot comes from another device and must not take the manifest or handoff that carries it down. Whatever cannot be read is
    /// left out (a bad run, a bad member, a repo of the wrong shape); a value of another shape, or of a schema this build does not know, reads as empty.
    public init(from decoder: Decoder) {
        if let c = try? decoder.container(keyedBy: CodingKeys.self), let schema = try? c.decode(Int.self, forKey: .schema), schema == TrainLogSnapshot.currentSchema,
           let at = try? c.decode(Date.self, forKey: .generatedAt) {
            self.schema = schema
            generatedAt = at
            repos = ((try? c.decode([Lossy<Repo>].self, forKey: .repos)) ?? []).compactMap(\.value)
        } else {
            generatedAt = .distantPast
            repos = []
        }
    }

    public var isEmpty: Bool { repos.allSatisfy { $0.runs.isEmpty } }

    // MARK: build

    /// Lengths count Unicode scalars (not grapheme clusters, not UTF-16 units), so a port in any language counts the same.
    static func clip(_ s: String, _ limit: Int) -> String { TrainLog.clip(s, limit) }
    static func defaultURL(_ repo: String, _ n: Int) -> String { "https://github.com/\(repo)/pull/\(n)" }

    /// The last `windowDays` days of the given runs, repo by repo (a repo without a run is left out), titles and reasons cut.
    public static func build(_ runs: [TrainRun], now: Date) -> TrainLogSnapshot {
        let from = now.addingTimeInterval(-Double(windowDays) * 86400)
        let byRepo = Dictionary(grouping: runs.filter { $0.startedAt >= from }) { $0.repo.lowercased() }
        let repos = byRepo.keys.sorted().map { key -> Repo in
            let list = byRepo[key]!.sorted { ($0.startedAt, $0.number) > ($1.startedAt, $1.number) }
            return Repo(repo: key, runs: list.map { r in
                Run(number: r.number, title: clip(r.title, titleLimit), url: r.url == defaultURL(r.repo, r.number) ? nil : r.url, startedAt: r.startedAt, endedAt: r.endedAt,
                    outcome: r.outcome, author: r.author,
                    members: r.members.map { Member(number: $0.number, title: clip($0.title, titleLimit), author: $0.author,
                                                    url: $0.url == defaultURL(r.repo, $0.number) ? nil : $0.url, merged: $0.merged) },
                    removed: r.removed.isEmpty ? nil : r.removed, reason: r.reason.map { clip($0, reasonLimit) }, resolved: r.resolved)
            })
        }
        return TrainLogSnapshot(generatedAt: now, repos: repos)
    }

    /// The runs of one repo as the local model.
    public func runs(of repo: String) -> [TrainRun] {
        guard let r = repos.first(where: { $0.repo.lowercased() == repo.lowercased() }) else { return [] }
        return runs(in: r)
    }

    public var allRuns: [TrainRun] { repos.flatMap { runs(in: $0) } }

    func runs(in r: Repo) -> [TrainRun] {
        r.runs.map { x in
            TrainRun(repo: r.repo, number: x.number, title: x.title, url: x.url ?? Self.defaultURL(r.repo, x.number), startedAt: x.startedAt, endedAt: x.endedAt, outcome: x.outcome,
                     members: x.members.map { TrainRunMember(number: $0.number, title: $0.title, author: $0.author, url: $0.url ?? Self.defaultURL(r.repo, $0.number), merged: $0.merged) },
                     removed: x.removed ?? [], reason: x.reason, resolved: x.resolved, author: x.author)
        }
    }

    // MARK: size

    /// Compact JSON with sorted keys and ISO 8601 dates (what the wire carries).
    public func encoded() -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return (try? e.encode(self)) ?? Data()
    }

    /// At most `limit` bytes: the oldest runs (by start time, over all repos) are dropped first, as many as it takes. Repos left empty are dropped.
    public func trimmed(toBytes limit: Int = TrainLogSnapshot.maxBytes) -> TrainLogSnapshot {
        if encoded().count <= limit { return self }
        // newest first over all repos; keep the longest prefix that fits
        let order = repos.enumerated().flatMap { ri, r in r.runs.enumerated().map { (ri, $0.offset, $0.element.startedAt, $0.element.number) } }
            .sorted { ($0.2, $0.3, $0.0) > ($1.2, $1.3, $1.0) }
        func keeping(_ k: Int) -> TrainLogSnapshot {
            let keep = Set(order.prefix(k).map { "\($0.0)/\($0.1)" })
            let kept = repos.enumerated().map { ri, r in Repo(repo: r.repo, runs: r.runs.enumerated().filter { keep.contains("\(ri)/\($0.offset)") }.map(\.element)) }
            return TrainLogSnapshot(generatedAt: generatedAt, repos: kept.filter { !$0.runs.isEmpty })
        }
        var lo = 0, hi = order.count   // largest k with keeping(k) <= limit; keeping(0) is the empty snapshot
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if keeping(mid).encoded().count <= limit { lo = mid } else { hi = mid - 1 }
        }
        return keeping(lo)
    }

    // MARK: validation

    public static let maxRepos = 50
    public static let maxRunsPerRepo = 2000
    public static let maxMembers = 100
    public static let storeDays = 90

    static func validAuthor(_ a: String) -> Bool {
        (1...39).contains(a.count) && a.unicodeScalars.allSatisfy { ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) || $0 == "-" }
    }

    static func validRepo(_ r: String) -> Bool {
        guard let ref = RepoRef(slug: r) else { return false }
        return URLSafety.isSafeRefName(ref.owner) && URLSafety.isSafeRefName(ref.name) && !ref.owner.contains("/") && !ref.name.contains("/")
    }

    /// What may be taken in from another device: everything it sent is checked, and what fails is dropped one run at a time (a bad run does not cost the rest).
    /// A snapshot over `maxBytes` is refused whole. Only repos in `knownRepos` (lowercased slugs of the configured or discovered trains) are kept; counts are capped;
    /// titles and reasons are cut to their limits; an author must look like a GitHub login; a URL must pass `SafeURL` (https on github.com or a configured host),
    /// else the usual one is used; `startedAt` must lie within [now - 90 days, now + 1 day], `endedAt` not before it nor later than now + 1 day, numbers above 0.
    public func sanitized(now: Date, knownRepos: Set<String>, hosts: Set<String>) -> TrainLogSnapshot {
        let empty = TrainLogSnapshot(generatedAt: min(generatedAt, now.addingTimeInterval(86400)), repos: [])
        guard schema == Self.currentSchema, encoded().count <= Self.maxBytes else { return empty }
        let from = now.addingTimeInterval(-Double(Self.storeDays) * 86400), to = now.addingTimeInterval(86400)
        func url(_ u: String?, _ repo: String, _ n: Int) -> String? {
            guard let u, u != Self.defaultURL(repo, n) else { return nil }
            return SafeURL.check(u, extraHosts: hosts) != nil ? u : nil
        }
        func author(_ a: String?) -> String? { a.flatMap { Self.validAuthor($0) ? $0 : nil } }
        var seenRepos = Set<String>()
        let repos: [Repo] = self.repos.compactMap { r in
            let key = r.repo.lowercased()
            guard Self.validRepo(r.repo), knownRepos.contains(key), seenRepos.insert(key).inserted else { return nil }
            var seen = Set<Int>()
            let runs: [Run] = r.runs.prefix(Self.maxRunsPerRepo).compactMap { x in
                guard x.number > 0, x.startedAt >= from, x.startedAt <= to, x.endedAt.map({ $0 >= x.startedAt && $0 <= to }) ?? true,
                      x.outcome != .onTheRoad || x.endedAt == nil, seen.insert(x.number).inserted else { return nil }
                let members: [Member] = x.members.prefix(Self.maxMembers).filter { $0.number > 0 }.map {
                    Member(number: $0.number, title: Self.clip($0.title, Self.titleLimit), author: author($0.author), url: url($0.url, key, $0.number), merged: $0.merged)
                }
                let removed = (x.removed ?? []).prefix(Self.maxMembers).filter { $0 > 0 }
                return Run(number: x.number, title: Self.clip(x.title, Self.titleLimit), url: url(x.url, key, x.number), startedAt: x.startedAt, endedAt: x.endedAt, outcome: x.outcome,
                           author: author(x.author), members: members, removed: removed.isEmpty ? nil : Array(removed), reason: x.reason.map { Self.clip($0, Self.reasonLimit) }, resolved: x.resolved)
            }
            return Repo(repo: key, runs: runs)
        }
        return TrainLogSnapshot(generatedAt: min(generatedAt, to), repos: Array(repos.prefix(Self.maxRepos)))
    }

    // MARK: merge

    /// How settled a run is: a train that ended and was read to the end beats one that ended with something left to read, which beats one still out.
    static func rank(_ r: TrainRun?) -> Int {
        guard let r else { return 0 }
        return r.outcome == .onTheRoad ? 1 : r.resolved ? 3 : 2
    }

    /// Train numbers further than this beyond the highest one the local log knows of for a repo are refused (a repo with no local runs accepts any).
    public static let numberLeap = 500

    /// The runs that should be saved after taking `incoming` in: those the local log does not have, and those the incoming one knows better.
    /// Key is (repo, train number), repo without regard to case. A train that has ended and is settled is never overwritten; at equal rank the local one stands.
    /// A run that replaces a local one is saved as not yet settled (`resolved` false): another device's word improves the record, but this device reads the comment
    /// itself when it holds the lease; only a run with no local counterpart arrives settled. A run numbered more than `numberLeap` above the highest local one of its repo is refused.
    public static func merge(existing: [TrainRun], incoming: TrainLogSnapshot) -> [TrainRun] {
        let have = Dictionary(existing.map { ("\($0.repo.lowercased())#\($0.number)", $0) }, uniquingKeysWith: { a, _ in a })
        var top: [String: Int] = [:]
        for r in existing { top[r.repo.lowercased()] = max(top[r.repo.lowercased()] ?? 0, r.number) }
        return incoming.allRuns.compactMap { r in
            let mine = have["\(r.repo.lowercased())#\(r.number)"]
            guard rank(r) > rank(mine) else { return nil }
            if let t = top[r.repo.lowercased()], r.number > t + numberLeap { return nil }
            var out = r
            if mine != nil { out.resolved = false }
            return out == mine ? nil : out
        }
    }
}

extension TrainLogStats {
    /// The figures of one repo over a range, from a snapshot.
    public static func summary(_ s: TrainLogSnapshot, repo: String, range: TrainLogRange, now: Date) -> TrainLogSummary {
        summary(within(s.runs(of: repo), range: range, now: now))
    }

    public static func dailyCounts(_ s: TrainLogSnapshot, repo: String, range: TrainLogRange, now: Date, calendar: Calendar = .current) -> [TrainDayCount] {
        dailyCounts(within(s.runs(of: repo), range: range, now: now), days: range.days, now: now, calendar: calendar)
    }
}

// MARK: - engine and history

extension History {
    /// Everything the log holds for the last 30 days, as a snapshot (nil when there is nothing to share).
    public func trainLogSnapshot(now: Date = Date()) -> TrainLogSnapshot? {
        let from = now.addingTimeInterval(-Double(TrainLogSnapshot.windowDays) * 86400)
        let s = TrainLogSnapshot.build(trainLogRepos().flatMap { trainRuns(repo: $0, since: from) }, now: now).trimmed()
        return s.isEmpty ? nil : s
    }

    /// Takes a snapshot from another device in, after checking it (`sanitized`). Returns how many runs were added or improved.
    @discardableResult
    public func mergeTrainLog(_ s: TrainLogSnapshot, knownRepos: Set<String>, hosts: Set<String> = SafeURL.configuredHosts(), now: Date = Date()) -> Int {
        let clean = s.sanitized(now: now, knownRepos: knownRepos, hosts: hosts)
        let mine = clean.repos.flatMap { r in trainRuns(repo: r.repo, since: .distantPast) }
        let take = TrainLogSnapshot.merge(existing: mine, incoming: clean)
        for r in take { saveTrainRun(r) }
        for r in clean.repos { markTrainLogUpdated(repo: r.repo, at: max(trainLogUpdatedAt(repo: r.repo) ?? .distantPast, clean.generatedAt)) }
        // a device that never holds the lease would otherwise never purge
        purgeTrainLog(now: now)
        return take.count
    }
}
