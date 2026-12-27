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
        /// The runners of this architecture. Runners of an architecture without a group of its own (all offline) are listed in the organization's first group.
        public var members: [Member]
        /// Set when the runners could not be read: when they were last read (null: never) and why
        public var asOf: Date?
        public var problem: String?
        public init(org: String, arch: String, busy: Int, total: Int, queued: Int, oldestWaitSeconds: Double, accessDenied: Bool = false, members: [Member] = []) {
            self.org = org; self.arch = arch; self.busy = busy; self.total = total; self.queued = queued; self.oldestWaitSeconds = oldestWaitSeconds; self.accessDenied = accessDenied
            self.members = members
        }

        /// A summary written by an older app has no `members`.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(org: try c.decode(String.self, forKey: .org), arch: try c.decode(String.self, forKey: .arch), busy: try c.decode(Int.self, forKey: .busy),
                      total: try c.decode(Int.self, forKey: .total), queued: try c.decode(Int.self, forKey: .queued),
                      oldestWaitSeconds: try c.decode(Double.self, forKey: .oldestWaitSeconds), accessDenied: try c.decode(Bool.self, forKey: .accessDenied),
                      members: try c.decodeIfPresent([Member].self, forKey: .members) ?? [])
            asOf = try c.decodeIfPresent(Date.self, forKey: .asOf); problem = try c.decodeIfPresent(String.self, forKey: .problem)
        }
    }

    public struct Member: Codable, Equatable {
        public var name: String
        public var arch: String
        /// busy | idle | offline
        public var status: String
        public var busy: Bool
        /// What a busy runner runs; null when idle, or when the job is in a repo that is not watched
        public var job: MemberJob?
        public init(name: String, arch: String, status: String, busy: Bool, job: MemberJob? = nil) {
            self.name = name; self.arch = arch; self.status = status; self.busy = busy; self.job = job
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(name, forKey: .name); try c.encode(arch, forKey: .arch); try c.encode(status, forKey: .status)
            try c.encode(busy, forKey: .busy); try c.encode(job, forKey: .job)
        }
    }

    public struct MemberJob: Codable, Equatable {
        public var repo: String
        public var name: String
        public var startedAt: Date
        public var url: String?
        public init(repo: String, name: String, startedAt: Date, url: String? = nil) { self.repo = repo; self.name = name; self.startedAt = startedAt; self.url = url }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(repo, forKey: .repo); try c.encode(name, forKey: .name); try c.encode(startedAt, forKey: .startedAt); try c.encode(url, forKey: .url)
        }
    }

    /// A Claude Code session related to a run.
    public struct SessionRef: Codable, Equatable {
        public var id: String
        public var name: String
        public var ended: Bool
        public init(id: String, name: String, ended: Bool) { self.id = id; self.name = name; self.ended = ended }
    }

    /// What `status --json` adds to a run of state.json, joined by run id.
    public struct RunFacts: Codable, Equatable {
        public var id: Int
        public var queuePosition: Int?
        public var estimatedStartAt: Date?
        public var estimatedDoneAt: Date?
        public var sessions: [SessionRef]
        public init(id: Int, queuePosition: Int? = nil, estimatedStartAt: Date? = nil, estimatedDoneAt: Date? = nil, sessions: [SessionRef] = []) {
            self.id = id; self.queuePosition = queuePosition; self.estimatedStartAt = estimatedStartAt; self.estimatedDoneAt = estimatedDoneAt; self.sessions = sessions
        }
    }

    /// What `status --json` adds to a PR of state.json.
    public struct PRFacts: Codable, Equatable {
        public var repo: String
        public var number: Int
        public var title: String
        public init(repo: String, number: Int, title: String) { self.repo = repo; self.number = number; self.title = title }
    }

    /// A self-hosted job that is queued or running: the history database holds finished jobs only.
    public struct LiveJob: Codable, Equatable {
        public var id: Int
        public var runID: Int
        public var repo: String
        public var name: String
        public var workflow: String
        public var branch: String
        public var labels: [String]
        public var runner: String?
        public var queuedAt: Date
        public var startedAt: Date?
        public init(id: Int, runID: Int, repo: String, name: String, workflow: String, branch: String, labels: [String], runner: String?, queuedAt: Date, startedAt: Date?) {
            self.id = id; self.runID = runID; self.repo = repo; self.name = name; self.workflow = workflow; self.branch = branch; self.labels = labels
            self.runner = runner; self.queuedAt = queuedAt; self.startedAt = startedAt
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
    /// Per merge train repo; absent from a summary written by an older app
    public var details: [TrainDetail]?
    /// The three below are absent from a summary written by an older app
    public var runs: [RunFacts]?
    public var prs: [PRFacts]?
    public var liveJobs: [LiveJob]?

    public init(version: Int = BoardSummary.currentVersion, updatedAt: Date, runners: [Runner] = [], failures: [Failure] = [], trains: [TrainEstimate] = [],
                details: [TrainDetail]? = nil, runs: [RunFacts]? = nil, prs: [PRFacts]? = nil, liveJobs: [LiveJob]? = nil) {
        self.runs = runs; self.prs = prs; self.liveJobs = liveJobs
        self.version = version; self.updatedAt = updatedAt; self.runners = runners; self.failures = failures; self.trains = trains; self.details = details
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
    public func boardSummary(now: Date = Date(), previous: BoardSummary? = nil) -> BoardSummary {
        let b = board(now: now)
        let failures: [BoardSummary.Failure] = b.ci.compactMap { row in
            guard row.tone == .fail, !row.stale, let key = row.failureKey else { return nil }
            return BoardSummary.Failure(key: key, title: row.title, detail: row.rowStatus, url: row.prURL ?? row.runURL, seen: seenFailures.contains(key))
        }
        return BoardSummary(updatedAt: now, runners: Self.carryingRunners(summaryRunners(b.runners), from: previous), failures: failures, trains: trainEstimates(now: now),
                            details: trainDetails(previous: previous, now: now), runs: runFacts(now: now), prs: prFacts(), liveJobs: liveJobs())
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
