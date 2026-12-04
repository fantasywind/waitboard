// What the app and `waitboard wait` exchange through files: state.json (app -> CLI) and wait-requests/<uuid>.json (CLI -> app).
// No token or other secret ever goes into either file.
import Foundation

public enum WaitFiles {
    public static var supportDir: String { homeDirectory + "/Library/Application Support/WaitBoard" }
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
    public static func writeAtomically(_ data: Data, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: tmp)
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

    public init(version: Int = WaitState.currentVersion, updatedAt: Date, pollInterval: Double, pid: Int32? = nil, runs: [Run] = [], prs: [PR] = [], rate: Rate = Rate(), waits: [Ack] = []) {
        self.version = version; self.updatedAt = updatedAt; self.pollInterval = pollInterval; self.pid = pid
        self.runs = runs; self.prs = prs; self.rate = rate; self.waits = waits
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
