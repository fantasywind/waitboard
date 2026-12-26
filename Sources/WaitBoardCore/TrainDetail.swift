// What a merge train holds beyond its counts, for `waitboard train --json`: the waiting, removed and riding PRs, the train PR's checks
// and the last trips. Built from what the poll already fetched and from the local departure log, so it costs no request.
import Foundation

public struct TrainDetail: Codable, Equatable {
    public struct PR: Codable, Equatable {
        public var number: Int
        public var title: String
        public var url: String
        public var author: String?
        /// When GitHub last saw the PR change
        public var updatedAt: Date?
        /// Waiting PRs: when this app first saw it waiting; nil when it was already there at the first look (it waits longer than any dated one)
        public var waitingSince: Date?
        /// Removed PRs: what the integrator wrote about the train that sent it back
        public var reason: String?
        /// Members of the train on the road: already merged
        public var merged: Bool?
        /// The latest train comment on the PR, verbatim, and when it was written; only for PRs the board follows
        public var note: String?
        public var noteAt: Date?
    }

    public struct Checks: Codable, Equatable {
        public var done: Int
        public var total: Int
        public var failed: Int
    }

    public struct Trip: Codable, Equatable {
        public var number: Int
        public var seconds: Double
        public var outcome: String
        public var endedAt: Date
    }

    public var repo: String
    public var waitingPRs: [PR]
    public var removedPRs: [PR]
    /// The train on the road; all nil or empty when none is
    public var trainTitle: String?
    public var trainAuthor: String?
    public var departedAt: Date?
    public var members: [PR]
    public var checks: Checks?
    public var deployBranch: String?
    /// The last finished trains, oldest first
    public var recentTrips: [Trip]

    static let tripLimit = 12
    /// A summary older than this says nothing about who joined since it was written
    static let continuity: TimeInterval = 600

    static func make(_ d: TrainData, config: TrainConfig?, runs: [TrainRun], cached: (Int) -> TrainRunMember?, previous: BoardSummary?, now: Date) -> TrainDetail {
        let before = previous?.details?.first { $0.repo.lowercased() == d.repo.lowercased() }
        let dated = Dictionary((before?.waitingPRs ?? []).map { ($0.number, $0.waitingSince) }, uniquingKeysWith: { a, _ in a })
        let continuous = before != nil && previous.map { now.timeIntervalSince($0.updatedAt) < continuity } == true
        func open(_ p: TrainPassenger) -> PR { PR(number: p.number, title: p.title, url: p.url, author: p.author, updatedAt: p.updatedAt) }
        let waiting = d.passengers.map { p -> PR in
            var out = open(p)
            if let known = dated[p.number] { out.waitingSince = known } else if continuous { out.waitingSince = now }
            return out
        }
        let newestFirst = runs.sorted { ($0.startedAt, $0.number) > ($1.startedAt, $1.number) }
        let removed = d.removed.map { p -> PR in
            var out = open(p)
            out.reason = newestFirst.first { $0.removed.contains(p.number) }?.reason
            return out
        }
        let listed = Dictionary((d.passengers + d.removed).map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
        let logged = Dictionary((d.train.flatMap { t in runs.first { $0.number == t.number } }?.members ?? []).map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
        let members = (d.train?.members ?? []).map { n -> PR in
            let known = logged[n] ?? cached(n)
            return PR(number: n, title: listed[n]?.title ?? known?.title ?? "", url: listed[n]?.url ?? "https://github.com/\(d.repo)/pull/\(n)",
                      author: listed[n]?.author ?? known?.author, updatedAt: listed[n]?.updatedAt, merged: listed[n] == nil)
        }
        let trips = newestFirst.compactMap { r -> Trip? in
            guard r.outcome.isFinished, let ended = r.endedAt, let seconds = r.duration else { return nil }
            return Trip(number: r.number, seconds: seconds, outcome: r.outcome.rawValue, endedAt: ended)
        }
        return TrainDetail(repo: d.repo, waitingPRs: waiting, removedPRs: removed, trainTitle: d.train?.title, trainAuthor: d.train?.author,
                           departedAt: d.train?.createdAt, members: members, checks: d.ci.map { Checks(done: $0.done, total: $0.total, failed: $0.failed) },
                           deployBranch: config?.deployBranch, recentTrips: Array(trips.prefix(tripLimit).reversed()))
    }
}

extension Engine {
    func trainDetails(previous: BoardSummary?, now: Date) -> [TrainDetail] {
        let since = now.addingTimeInterval(-30 * 86400)
        return trainData.values.filter(\.readable).sorted { $0.repo.lowercased() < $1.repo.lowercased() }.map { d in
            noted(TrainDetail.make(d, config: trainConfigs[d.id], runs: history.trainRuns(repo: d.repo, since: since),
                                   cached: { history.cachedTrainMember(repo: d.repo, number: $0) }, previous: previous, now: now))
        }
    }
}
