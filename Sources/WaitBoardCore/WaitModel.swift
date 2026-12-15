// What the app and `waitboard wait` exchange through files: state.json (app -> CLI) and wait-requests/<uuid>.json (CLI -> app).
// No token or other secret ever goes into either file.
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum WaitFiles {
    public static var supportDir: String { Paths.dataDir }
    public static var statePath: String { supportDir + "/state.json" }
    public static var requestsDir: String { supportDir + "/wait-requests" }
    public static var hookModePath: String { supportDir + "/hook-mode" }
    /// Posted by the CLI after it wrote a request file, so the app polls at once instead of at its next turn.
    public static let notificationName = Notification.Name("io.github.fantasywind.waitboard.wait-request")
}

// MARK: requests

public struct WaitRequest: Codable, Equatable {
    public enum Kind: String, Codable { case run, pr, sha }
    public var id: String
    public var kind: Kind
    public var repo: String
    public var run: Int?
    public var pr: Int?
    public var sha: String?
    public var workflow: String?
    public var createdAt: Date
    public var expiresAt: Date

    public init(id: String = UUID().uuidString.lowercased(), kind: Kind, repo: String, run: Int? = nil, pr: Int? = nil, sha: String? = nil,
                workflow: String? = nil, createdAt: Date = Date(), expiresAt: Date) {
        self.id = id; self.kind = kind; self.repo = repo; self.run = run; self.pr = pr; self.sha = sha; self.workflow = workflow
        self.createdAt = createdAt; self.expiresAt = expiresAt
    }

    public var repoRef: RepoRef? { RepoRef(slug: repo) }
}

public enum WaitJSON {
    public static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
    public static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// Write to a temporary file in the same directory, then rename over the target: a reader never sees half a file.
    /// With `privateToOwner` the directory is created 0700 and the temporary file is created 0600 (never widened and narrowed afterwards).
    public static func writeAtomically(_ data: Data, to path: String, privateToOwner: Bool = false) throws {
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: privateToOwner ? [.posixPermissions: 0o700] : nil)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        if privateToOwner {
            let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do { try handle.write(contentsOf: data) } catch { try? FileManager.default.removeItem(at: tmp); throw error }
        } else {
            try data.write(to: tmp)
        }
        if rename(tmp.path, url.path) != 0 {
            try? FileManager.default.removeItem(at: tmp)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

public struct WaitRequestStore {
    public let directory: String
    public init(directory: String = WaitFiles.requestsDir) { self.directory = directory }

    private func path(_ id: String) -> String { directory + "/" + id + ".json" }

    public func write(_ r: WaitRequest) throws { try WaitJSON.writeAtomically(try WaitJSON.encoder.encode(r), to: path(r.id)) }
    public func remove(id: String) { try? FileManager.default.removeItem(atPath: path(id)) }

    /// Requests that have not expired; expired and unreadable files are deleted.
    public func loadActive(now: Date = Date()) -> [WaitRequest] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        var out: [WaitRequest] = []
        for n in names where n.hasSuffix(".json") {
            let p = directory + "/" + n
            guard let data = FileManager.default.contents(atPath: p), let r = try? WaitJSON.decoder.decode(WaitRequest.self, from: data) else {
                // a file that cannot be read is left alone for a minute (it may be mid-write elsewhere), then dropped
                if let m = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date, now.timeIntervalSince(m) > 60 { try? FileManager.default.removeItem(atPath: p) }
                continue
            }
            if r.expiresAt <= now { try? FileManager.default.removeItem(atPath: p); continue }
            out.append(r)
        }
        return out.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }
}

// MARK: state.json

public struct WaitState: Codable, Equatable {
    public static let currentVersion = 1

    public struct Run: Codable, Equatable {
        public var repo: String
        public var id: Int
        public var workflow: String
        public var headSha: String
        public var branch: String
        public var event: String
        public var pr: Int?
        public var status: String           // queued | in_progress | completed | waiting ...
        public var conclusion: String?      // success | failure | cancelled | ...
        public var failedJobs: [String]
        public var url: String
        public var createdAt: Date?
        public var updatedAt: Date

        public var isComplete: Bool { status == "completed" }
    }

    public struct Counts: Codable, Equatable {
        public var pass = 0, fail = 0, run = 0, queue = 0, cancelled = 0
        public var total: Int { pass + fail + run + queue + cancelled }
        public init(pass: Int = 0, fail: Int = 0, run: Int = 0, queue: Int = 0, cancelled: Int = 0) {
            self.pass = pass; self.fail = fail; self.run = run; self.queue = queue; self.cancelled = cancelled
        }
    }

    public struct PR: Codable, Equatable {
        public var repo: String
        public var number: Int
        public var headSha: String
        public var open: Bool
        public var url: String
        public var checks: Counts
        public var failedChecks: [String]
        public var updatedAt: Date
    }

    public struct Quota: Codable, Equatable {
        public var limit: Int
        public var remaining: Int
        public var resetAt: Date?
    }

    public struct Rate: Codable, Equatable {
        public var rest: Quota?
        public var graphql: Quota?
        public init(rest: Quota? = nil, graphql: Quota? = nil) { self.rest = rest; self.graphql = graphql }
    }

    /// What the app made of one request file; `notFound` means GitHub does not know the target.
    public struct Ack: Codable, Equatable {
        public var id: String
        public var status: String           // tracking | notFound
        public init(id: String, status: String) { self.id = id; self.status = status }
    }

    /// One merge train repo, as `waitboard train` prints it
    public struct Train: Codable, Equatable {
        public var repo: String
        /// idle | waiting | ci | failed | merging | deploying | released
        public var phase: String
        public var readable: Bool
        public var driver: String?
        public var trainPR: Int?
        public var trainURL: String?
        public var ciDone: Int?
        public var ciTotal: Int?
        public var membersTotal: Int?
        public var membersMerged: Int?
        public var waiting: Int
        public var removed: Int
        public var stalled: Bool
        public var lastActivityAt: Date?
        public var lastReleaseAt: Date?
        /// True: the deploy branch's newest commit; false: the latest closed train PR
        public var releaseIsDeploy: Bool

        init(_ row: TrainStatusRow, data: TrainData?) {
            repo = row.repo; readable = !row.unreadable; driver = row.driver; trainPR = row.trainNumber; trainURL = row.trainURL
            waiting = row.waiting.count; removed = row.removed.count; stalled = row.stalled
            lastActivityAt = row.lastActivity; lastReleaseAt = row.lastRelease; releaseIsDeploy = row.releaseIsDeploy
            phase = row.phase.key
            switch row.phase {
            case .ci(let d, let t): ciDone = d; ciTotal = t
            case .merging(let l, let t): membersMerged = l; membersTotal = t
            default: break
            }
            if row.trainNumber != nil, membersTotal == nil { membersTotal = row.members.count; membersMerged = row.members.filter(\.merged).count }
            if let ci = data?.ci, ciTotal == nil, row.trainNumber != nil { ciDone = ci.done; ciTotal = ci.total }
        }

        public init(repo: String, phase: String, readable: Bool = true, driver: String? = nil, trainPR: Int? = nil, trainURL: String? = nil, ciDone: Int? = nil, ciTotal: Int? = nil,
                    membersTotal: Int? = nil, membersMerged: Int? = nil, waiting: Int = 0, removed: Int = 0, stalled: Bool = false, lastActivityAt: Date? = nil,
                    lastReleaseAt: Date? = nil, releaseIsDeploy: Bool = false) {
            self.repo = repo; self.phase = phase; self.readable = readable; self.driver = driver; self.trainPR = trainPR; self.trainURL = trainURL
            self.ciDone = ciDone; self.ciTotal = ciTotal; self.membersTotal = membersTotal; self.membersMerged = membersMerged; self.waiting = waiting
            self.removed = removed; self.stalled = stalled; self.lastActivityAt = lastActivityAt; self.lastReleaseAt = lastReleaseAt; self.releaseIsDeploy = releaseIsDeploy
        }
    }

    public var version: Int
    public var updatedAt: Date
    public var pollInterval: Double
    /// The app's process id, so the CLI can tell a quit app from a quiet one.
    public var pid: Int32?
    public var runs: [Run]
    public var prs: [PR]
    public var rate: Rate
    public var waits: [Ack]
    /// Merge train repos (added in 0.5.0; a state file from an older app has none)
    public var trains: [Train]
    /// Relay mode only (relay DESIGN 5.3): who polls. Absent in standalone; an older CLI ignores it.
    public var source: Source?

    public struct Source: Codable, Equatable {
        public var mode: String          // "relay" | "local"
        public var holder: String?
        public var holderKind: String?
        public var degraded: Bool
        public init(mode: String, holder: String? = nil, holderKind: String? = nil, degraded: Bool = false) { self.mode = mode; self.holder = holder; self.holderKind = holderKind; self.degraded = degraded }
    }

    public init(version: Int = WaitState.currentVersion, updatedAt: Date, pollInterval: Double, pid: Int32? = nil, runs: [Run] = [], prs: [PR] = [], rate: Rate = Rate(), waits: [Ack] = [],
                trains: [Train] = []) {
        self.version = version; self.updatedAt = updatedAt; self.pollInterval = pollInterval; self.pid = pid
        self.runs = runs; self.prs = prs; self.rate = rate; self.waits = waits; self.trains = trains
    }

    private enum CodingKeys: String, CodingKey { case version, updatedAt, pollInterval, pid, runs, prs, rate, waits, trains, source }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(version: try c.decode(Int.self, forKey: .version), updatedAt: try c.decode(Date.self, forKey: .updatedAt), pollInterval: try c.decode(Double.self, forKey: .pollInterval),
                  pid: try c.decodeIfPresent(Int32.self, forKey: .pid), runs: try c.decode([Run].self, forKey: .runs), prs: try c.decode([PR].self, forKey: .prs),
                  rate: try c.decode(Rate.self, forKey: .rate), waits: try c.decode([Ack].self, forKey: .waits), trains: try c.decodeIfPresent([Train].self, forKey: .trains) ?? [])
        source = try c.decodeIfPresent(Source.self, forKey: .source)
    }

    public static func read(path: String = WaitFiles.statePath) -> WaitState? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? WaitJSON.decoder.decode(WaitState.self, from: data)
    }

    public func write(path: String = WaitFiles.statePath) throws {
        try WaitJSON.writeAtomically(try WaitJSON.encoder.encode(self), to: path)
    }

    /// State is trusted while it is younger than 3 minutes, or than one poll turn plus a minute when the app polls slower than that
    /// (low quota stretches the turn to 5 minutes; falling back to `gh` then would spend more of the scarce quota, not less).
    public func isFresh(now: Date = Date()) -> Bool {
        now.timeIntervalSince(updatedAt) <= max(180, pollInterval + 60)
    }
}
