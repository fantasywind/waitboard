// board-summary.json: the board facts `waitboard status`, `runners`, `ack` and `train --json` need that state.json does not carry
// (runner groups, failed CI rows, train time estimates). A file of its own so the state.json wire shape stays the one both engines produce.
// Written by the app next to state.json; no token or other secret goes into it.
import Foundation

public struct BoardSummary: Codable, Equatable {
    public struct Runner: Codable, Equatable {
        public var org: String
        public var arch: String
        public var busy: Int
        public var total: Int
        public var queued: Int
        public var oldestWaitSeconds: Double
        /// GitHub refused the runner list of this organization
        public var accessDenied: Bool
        public init(org: String, arch: String, busy: Int, total: Int, queued: Int, oldestWaitSeconds: Double, accessDenied: Bool = false) {
            self.org = org; self.arch = arch; self.busy = busy; self.total = total; self.queued = queued; self.oldestWaitSeconds = oldestWaitSeconds; self.accessDenied = accessDenied
        }
    }

    /// One failed CI row on the board; `waitboard ack` marks it seen.
    public struct Failure: Codable, Equatable {
        public var key: String
        public var title: String
        public var detail: String
        public var url: String?
        public var seen: Bool
        public init(key: String, title: String, detail: String, url: String? = nil, seen: Bool = false) {
            self.key = key; self.title = title; self.detail = detail; self.url = url; self.seen = seen
        }
    }

    /// How long a merge train of this repo usually runs, and when the one on the road should arrive.
    public struct TrainEstimate: Codable, Equatable {
        public var repo: String
        /// Median running time of the trains that ended in the last 30 days; the row exists only when the log has any (nothing is guessed)
        public var estimateSeconds: Double
        /// The departure of the train on the road plus `estimateSeconds`; nil when none is on the road
        public var estimatedDoneAt: Date?
        public init(repo: String, estimateSeconds: Double, estimatedDoneAt: Date? = nil) { self.repo = repo; self.estimateSeconds = estimateSeconds; self.estimatedDoneAt = estimatedDoneAt }
    }

    public static let currentVersion = 1
    public var version: Int
    public var updatedAt: Date
    public var runners: [Runner]
    public var failures: [Failure]
    public var trains: [TrainEstimate]

    public init(version: Int = BoardSummary.currentVersion, updatedAt: Date, runners: [Runner] = [], failures: [Failure] = [], trains: [TrainEstimate] = []) {
        self.version = version; self.updatedAt = updatedAt; self.runners = runners; self.failures = failures; self.trains = trains
    }

    public static var path: String { WaitFiles.supportDir + "/board-summary.json" }

    public static func read(path: String = BoardSummary.path) -> BoardSummary? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? WaitJSON.decoder.decode(BoardSummary.self, from: data)
    }

    public func write(path: String = BoardSummary.path) throws {
        try WaitJSON.writeAtomically(try WaitJSON.encoder.encode(self), to: path)
    }
}

extension Engine {
    /// What the app writes beside state.json after each poll.
    public func boardSummary(now: Date = Date()) -> BoardSummary {
        let b = board(now: now)
        let failures: [BoardSummary.Failure] = b.ci.compactMap { row in
            guard row.tone == .fail, !row.stale, let key = row.failureKey else { return nil }
            return BoardSummary.Failure(key: key, title: row.title, detail: row.rowStatus, url: row.prURL ?? row.runURL, seen: seenFailures.contains(key))
        }
        let runners = b.runners.map {
            BoardSummary.Runner(org: $0.org, arch: $0.arch, busy: $0.busy, total: $0.total, queued: $0.queued, oldestWaitSeconds: $0.oldestWait, accessDenied: $0.accessDenied)
        }
        return BoardSummary(updatedAt: now, runners: runners, failures: failures, trains: trainEstimates(now: now))
    }

    func trainEstimates(now: Date) -> [BoardSummary.TrainEstimate] {
        let since = now.addingTimeInterval(-30 * 86400)
        return trainData.values.sorted { $0.repo.lowercased() < $1.repo.lowercased() }.compactMap { d in
            let finished = history.trainRuns(repo: d.repo, since: since).filter { $0.outcome.isFinished }
            guard let est = TrainLogStats.summary(finished).medianDuration else { return nil }
            return BoardSummary.TrainEstimate(repo: d.repo, estimateSeconds: est, estimatedDoneAt: d.train?.createdAt.map { $0.addingTimeInterval(est) })
        }
    }
}
