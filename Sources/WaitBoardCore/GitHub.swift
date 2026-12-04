// Minimal GitHub client: token from `gh auth token` (memory only), GraphQL, REST with ETag,
// rate-limit tracking and an hourly usage meter.
import Foundation

public enum GitHubFailure: Error, Equatable {
    case notLoggedIn
    case rateLimited(resetAt: Date?)
    case offline
    case forbidden            // e.g. no admin permission for org runners
    case notFound
    case http(Int)
    case malformed
}

public struct HTTPReply {
    public let status: Int
    public let headers: [String: String]
    public let body: Data
    public init(status: Int, headers: [String: String], body: Data) { self.status = status; self.headers = headers; self.body = body }
}

public protocol HTTPTransport {
    func send(_ request: URLRequest) throws -> HTTPReply
}

public struct URLSessionTransport: HTTPTransport {
    /// No URL cache: with `URLSession.shared` a 304 answer to our own If-None-Match is swapped for the cached 200, so the client could not
    /// tell a free request from a charged one and counted every request toward its hourly budget.
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()
    public init() {}
    public func send(_ request: URLRequest) throws -> HTTPReply {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<HTTPReply, Error> = .failure(GitHubFailure.offline)
        var req = request
        req.timeoutInterval = 10
        Self.session.dataTask(with: req) { data, resp, err in
            if let http = resp as? HTTPURLResponse {
                var h: [String: String] = [:]
                for (k, v) in http.allHeaderFields { h[String(describing: k).lowercased()] = String(describing: v) }
                result = .success(HTTPReply(status: http.statusCode, headers: h, body: data ?? Data()))
            } else if let err { result = .failure(err) }
            sem.signal()
        }.resume()
        sem.wait()
        return try result.get()
    }
}

public struct RateInfo: Equatable {
    public var limit: Int
    public var remaining: Int
    public var resetAt: Date?
    public var fraction: Double { limit > 0 ? Double(remaining) / Double(limit) : 1 }
}

/// What a request was for, so the hourly spend can be traced to a part of the app.
public enum UsageCategory: String, CaseIterable {
    case runsList = "runs-list"          // recent runs of a watched repo (state.json)
    case run                              // one run looked up by id
    case jobs                             // jobs of a run: failed job names for state.json
    case queueRuns = "queue-runs"         // queued / in_progress run lists of the queue section
    case queueJobs = "queue-jobs"         // jobs of each unfinished run of the queue section
    case runners                          // organization runner list
    case prGraphql = "pr-graphql"         // checks of PRs and branches
    case train                            // merge train PR lookups
    case reconcile                        // timings of jobs and runs that just finished
    case backfill                         // finished runs for the Gantt chart
    case discovery                        // repo discovery and merge-train config lookups
    case waitTarget = "wait-target"       // targets of `waitboard wait`
    case other
}

/// Rolling one-hour count of what we spent: GraphQL points and REST requests that were not 304.
/// With a `History` the events are kept in SQLite for two hours, so a restart does not hand out a fresh budget.
public final class UsageMeter {
    public static let retention: TimeInterval = 2 * 3600
    private var graphql: [(Date, Int)] = []
    private var rest: [Date] = []
    private let lock = NSLock()
    private let history: History?

    public init(history: History? = nil, now: Date = Date()) {
        self.history = history
        guard let history else { return }
        for e in history.usageEvents(since: now.addingTimeInterval(-Self.retention)) {
            if e.kind == .graphql { graphql.append((e.at, e.points)) } else if e.points > 0 { rest.append(e.at) }
        }
    }

    public func recordGraphQL(points: Int, category: UsageCategory = .other, at: Date = Date()) {
        lock.lock(); graphql.append((at, points)); lock.unlock()
        history?.recordUsage(kind: .graphql, points: points, category: category.rawValue, at: at)
    }
    public func recordREST(category: UsageCategory = .other, at: Date = Date()) {
        lock.lock(); rest.append(at); lock.unlock()
        history?.recordUsage(kind: .rest, points: 1, category: category.rawValue, at: at)
    }
    /// A 304 answer: GitHub does not charge it, so it is kept for the report but never counts toward the hourly total.
    public func recordCached(category: UsageCategory = .other, at: Date = Date()) {
        history?.recordUsage(kind: .rest, points: 0, category: category.rawValue, at: at)
    }

    public func hourly(now: Date = Date()) -> (graphqlPoints: Int, restCalls: Int) {
        window(from: now.addingTimeInterval(-3600), to: nil, now: now)
    }

    /// Spend inside `[from, to)`; events older than the retention are forgotten.
    public func window(from: Date, to: Date?, now: Date = Date()) -> (graphqlPoints: Int, restCalls: Int) {
        lock.lock(); defer { lock.unlock() }
        let cutoff = now.addingTimeInterval(-Self.retention)
        graphql.removeAll { $0.0 < cutoff }
        rest.removeAll { $0 < cutoff }
        let g = graphql.filter { $0.0 >= from && (to == nil || $0.0 < to!) }.reduce(0) { $0 + $1.1 }
        let r = rest.filter { $0 >= from && (to == nil || $0 < to!) }.count
        return (g, r)
    }
}

public final class GitHubClient {
    private let transport: HTTPTransport
    private let tokenSource: () -> String?
    private var token: String?
    private var etags: [String: (etag: String, json: Any)] = [:]
    private let lock = NSLock()
    public let usage: UsageMeter
    private var graphqlRateInfo: RateInfo?
    private var restRateInfo: RateInfo?
    /// Requests allowed in flight at once, however many threads ask.
    private let inFlight = DispatchSemaphore(value: 6)
    public var graphqlRate: RateInfo? { lock.lock(); defer { lock.unlock() }; return graphqlRateInfo }
    public var restRate: RateInfo? { lock.lock(); defer { lock.unlock() }; return restRateInfo }

    public init(transport: HTTPTransport = URLSessionTransport(), tokenSource: @escaping () -> String? = GitHubClient.ghToken, usage: UsageMeter = UsageMeter()) {
        self.usage = usage
        self.transport = transport
        self.tokenSource = tokenSource
    }

    /// Lowest remaining fraction across both quotas.
    public var rateFraction: Double? {
        let f = [graphqlRate, restRate].compactMap { $0?.fraction }
        return f.min()
    }

    // MARK: token

    public static func ghToken() -> String? {
        if let t = ProcessInfo.processInfo.environment["GH_TOKEN"], !t.isEmpty { return t }
        let r = Shell.run("gh auth token")
        return r.status == 0 && !r.output.isEmpty ? r.output : nil
    }

    private func currentToken(refresh: Bool = false) throws -> String {
        lock.lock(); defer { lock.unlock() }
        if refresh || token == nil { token = tokenSource() }
        guard let t = token else { throw GitHubFailure.notLoggedIn }
        return t
    }

    // MARK: requests

    private func perform(_ build: (String) -> URLRequest) throws -> HTTPReply {
        var retried = false
        while true {
            let tok = try currentToken(refresh: retried)
            let reply: HTTPReply
            inFlight.wait()
            defer { inFlight.signal() }
            do { reply = try transport.send(build(tok)) } catch let e as GitHubFailure { throw e } catch { throw GitHubFailure.offline }
            track(reply)
            if reply.status == 401 {
                if retried { throw GitHubFailure.notLoggedIn }
                retried = true
                continue
            }
            return reply
        }
    }

    private func track(_ r: HTTPReply) {
        guard let limit = r.headers["x-ratelimit-limit"].flatMap(Int.init),
              let rem = r.headers["x-ratelimit-remaining"].flatMap(Int.init) else { return }
        let reset = r.headers["x-ratelimit-reset"].flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
        let info = RateInfo(limit: limit, remaining: rem, resetAt: reset)
        lock.lock(); defer { lock.unlock() }
        if r.headers["x-ratelimit-resource"] == "graphql" { graphqlRateInfo = info } else { restRateInfo = info }
    }

    private func check(_ r: HTTPReply) throws {
        switch r.status {
        case 200..<300, 304: return
        case 403, 429:
            if r.headers["x-ratelimit-remaining"] == "0" || r.status == 429 {
                throw GitHubFailure.rateLimited(resetAt: r.headers["x-ratelimit-reset"].flatMap(Double.init).map { Date(timeIntervalSince1970: $0) })
            }
            throw GitHubFailure.forbidden
        case 404: throw GitHubFailure.notFound
        default: throw GitHubFailure.http(r.status)
        }
    }

    public func graphql(_ query: String, category: UsageCategory = .other) throws -> [String: Any] {
        let reply = try perform { tok in
            var req = URLRequest(url: URL(string: "https://api.github.com/graphql")!)
            req.httpMethod = "POST"
            req.setValue("bearer \(tok)", forHTTPHeaderField: "Authorization")
            req.setValue("WaitBoard", forHTTPHeaderField: "User-Agent")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query])
            return req
        }
        try check(reply)
        guard let obj = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any] else { throw GitHubFailure.malformed }
        if let data = obj["data"] as? [String: Any] {
            if let rl = data["rateLimit"] as? [String: Any], let cost = rl["cost"] as? Int { usage.recordGraphQL(points: cost, category: category) }
            else { usage.recordGraphQL(points: 1, category: category) }
            return data
        }
        if let errs = obj["errors"] as? [[String: Any]], errs.contains(where: { ($0["type"] as? String) == "RATE_LIMITED" }) {
            throw GitHubFailure.rateLimited(resetAt: graphqlRate?.resetAt)
        }
        throw GitHubFailure.malformed
    }

    public struct RESTResult { public let json: Any; public let notModified: Bool }

    /// GET with ETag: an unchanged resource answers 304, which costs no quota, and the cached body is returned.
    public func rest(_ path: String, category: UsageCategory = .other) throws -> RESTResult {
        guard URLSafety.isSafeAPIPath(path) else { throw GitHubFailure.malformed }
        let cached: (etag: String, json: Any)? = { lock.lock(); defer { lock.unlock() }; return etags[path] }()
        let reply = try perform { tok in
            var req = URLRequest(url: URL(string: "https://api.github.com/" + path) ?? URL(string: "https://api.github.com/rate_limit")!)
            req.setValue("bearer \(tok)", forHTTPHeaderField: "Authorization")
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("WaitBoard", forHTTPHeaderField: "User-Agent")
            if let c = cached { req.setValue(c.etag, forHTTPHeaderField: "If-None-Match") }
            return req
        }
        try check(reply)
        if reply.status == 304, let c = cached { usage.recordCached(category: category); return RESTResult(json: c.json, notModified: true) }
        usage.recordREST(category: category)
        guard let json = try? JSONSerialization.jsonObject(with: reply.body) else { throw GitHubFailure.malformed }
        if let etag = reply.headers["etag"] {
            lock.lock(); etags[path] = (etag, json); lock.unlock()
        }
        return RESTResult(json: json, notModified: false)
    }
}

/// Names that come from files in someone else's repo (branch names, prefixes) end up in request paths that carry the token.
/// They are encoded segment by segment and checked before any request goes out.
public enum URLSafety {
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// One path segment or query value: everything but letters, digits and `-._~` is percent-encoded (so `/ ? # & = +` and spaces cannot leave their place).
    public static func component(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }

    /// A branch name as a path: each `/`-separated segment encoded on its own.
    public static func branchPath(_ name: String) -> String { name.split(separator: "/", omittingEmptySubsequences: false).map { component(String($0)) }.joined(separator: "/") }

    /// Letters, digits, `-._~`, `/` between non-empty segments, no `.` or `..` segment; the query (after `?`) has no whitespace, control character or `#`.
    public static func isSafeAPIPath(_ p: String) -> Bool {
        let parts = p.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard let path = parts.first else { return false }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty, segments.allSatisfy({ s in
            !s.isEmpty && s != "." && s != ".." && s.unicodeScalars.allSatisfy { unreserved.contains($0) || $0 == "%" }
        }) else { return false }
        guard parts.count == 2 else { return true }
        return parts[1].unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7f && $0 != "#" }
    }

    /// Branch names and prefixes from a train config: `[A-Za-z0-9._/-]`, at most 100 characters, no `..`, no `//`, no leading `/` (a trailing `/` only for prefixes).
    public static func isSafeRefName(_ s: String, prefix: Bool = false) -> Bool {
        guard !s.isEmpty, s.count <= 100, !s.contains(".."), !s.contains("//"), !s.hasPrefix("/"), prefix || !s.hasSuffix("/"),
              !s.hasPrefix("-"), !s.hasSuffix(".lock") else { return false }
        return s.unicodeScalars.allSatisfy { ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains(Character($0)))) || "._/-".unicodeScalars.contains($0) }
    }
}

public enum Shell {
    /// Run a command in the user's login shell so PATH matches their terminal (GUI apps get a minimal PATH).
    @discardableResult
    public static func run(_ command: String, timeout: TimeInterval = 8) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
        p.arguments = ["-lc", command]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Polling cadence: follows whether anything is running, and backs off when our own spending or the account's quota gets high.
public enum PollPolicy {
    /// `rateFraction` is the lower of the REST and GraphQL remaining/limit ratios of the account (shared with every other tool using the token).
    public static func interval(active: Bool, rateFraction: Double?, usedThisHour: Int, activeSeconds: Int = 15, idleSeconds: Int = 60) -> TimeInterval {
        if let f = rateFraction, f <= 0.10 { return 300 }
        if usedThisHour > 650 { return 300 }
        if let f = rateFraction, f < 0.40 { return TimeInterval(max(active ? activeSeconds : idleSeconds, 60)) }
        return TimeInterval(active ? activeSeconds : idleSeconds)
    }
}
