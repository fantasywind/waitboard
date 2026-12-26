// Minimal GitHub client: token from `gh auth token` (memory only), GraphQL, REST with ETag,
// rate-limit tracking and an hourly usage meter.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum GitHubFailure: Error, Equatable, Codable {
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
    /// Same settings, but a redirect is handed back as its 3xx reply instead of being followed, so the token never travels to another address.
    static let unfollowingSession: URLSession = URLSession(configuration: session.configuration, delegate: RedirectRefusal(), delegateQueue: nil)
    private let followRedirects: Bool
    public init(followRedirects: Bool = true) { self.followRedirects = followRedirects }
    public func send(_ request: URLRequest) throws -> HTTPReply {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<HTTPReply, Error> = .failure(GitHubFailure.offline)
        var req = request
        req.timeoutInterval = 10
        (followRedirects ? Self.session : Self.unfollowingSession).dataTask(with: req) { data, resp, err in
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

private final class RedirectRefusal: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

public struct RateInfo: Equatable, Codable {
    public var limit: Int
    public var remaining: Int
    public var resetAt: Date?
    public var fraction: Double { limit > 0 ? Double(remaining) / Double(limit) : 1 }
}

/// The account quota as one line for a screen (relay DESIGN 6.1): the tighter of the REST and GraphQL limits, plus what this app spent in the current hour.
/// Computed by the holder and sent in the view; a follower shows it as it came.
public struct QuotaInfo: Equatable, Codable {
    public var limit: Int
    public var remaining: Int
    public var resetAt: Date?
    public var usedThisHour: Int
    public init(limit: Int, remaining: Int, resetAt: Date?, usedThisHour: Int) { self.limit = limit; self.remaining = remaining; self.resetAt = resetAt; self.usedThisHour = usedThisHour }
    public var fraction: Double { limit > 0 ? Double(remaining) / Double(limit) : 1 }
    /// "Quota left N%", rounded down so 0 only appears when nothing is left.
    public var percentLeft: Int { Int((fraction * 100).rounded(.down)) }

    /// Nil when GitHub has not answered yet (no rate headers seen). The lower fraction wins; a tie takes GraphQL, which is what the board spends most of.
    public static func of(rest: RateInfo?, graphql: RateInfo?, usedThisHour: Int) -> QuotaInfo? {
        let r: RateInfo
        switch (rest, graphql) {
        case (nil, nil): return nil
        case (let a?, nil): r = a
        case (nil, let b?): r = b
        case (let a?, let b?): r = a.fraction < b.fraction ? a : b
        }
        return QuotaInfo(limit: r.limit, remaining: r.remaining, resetAt: r.resetAt, usedThisHour: usedThisHour)
    }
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
    /// "Now" for events recorded and totals read without an explicit time. Tests (the golden recorder) drive it; the app keeps the wall clock.
    public var clock: () -> Date = { Date() }

    public init(history: History? = nil, now: Date = Date()) {
        self.history = history
        guard let history else { return }
        for e in history.usageEvents(since: now.addingTimeInterval(-Self.retention)) {
            if e.kind == .graphql { graphql.append((e.at, e.points)) } else if e.points > 0 { rest.append(e.at) }
        }
    }

    public func recordGraphQL(points: Int, category: UsageCategory = .other, at: Date? = nil) {
        let at = at ?? clock()
        lock.lock(); graphql.append((at, points)); lock.unlock()
        history?.recordUsage(kind: .graphql, points: points, category: category.rawValue, at: at)
    }
    public func recordREST(category: UsageCategory = .other, at: Date? = nil) {
        let at = at ?? clock()
        lock.lock(); rest.append(at); lock.unlock()
        history?.recordUsage(kind: .rest, points: 1, category: category.rawValue, at: at)
    }
    /// A 304 answer: GitHub does not charge it, so it is kept for the report but never counts toward the hourly total.
    public func recordCached(category: UsageCategory = .other, at: Date? = nil) {
        history?.recordUsage(kind: .rest, points: 0, category: category.rawValue, at: at ?? clock())
    }

    public func hourly(now: Date? = nil) -> (graphqlPoints: Int, restCalls: Int) {
        let now = now ?? clock()
        return window(from: now.addingTimeInterval(-3600), to: nil, now: now)
    }

    /// Spend inside `[from, to)`; events older than the retention are forgotten.
    public func window(from: Date, to: Date?, now: Date? = nil) -> (graphqlPoints: Int, restCalls: Int) {
        let now = now ?? clock()
        lock.lock(); defer { lock.unlock() }
        let cutoff = now.addingTimeInterval(-Self.retention)
        graphql.removeAll { $0.0 < cutoff }
        rest.removeAll { $0 < cutoff }
        let g = graphql.filter { $0.0 >= from && (to == nil || $0.0 < to!) }.reduce(0) { $0 + $1.1 }
        let r = rest.filter { $0 >= from && (to == nil || $0 < to!) }.count
        return (g, r)
    }
}

/// One request as the client saw it, for shadow mode (docs/engine/DESIGN.md 7.2): recorded at the result level, so a 304 carries the
/// cached body it was answered with and a replay never needs the network.
public struct TapeEntry: Codable, Equatable {
    public let method: String
    /// REST: the path with its query, starting with `/`. GraphQL: `/graphql`.
    public let path: String
    /// GraphQL: the query text.
    public let query: String?
    public let ifNoneMatch: String?
    /// 0 when the request failed before any answer (`failure` says how).
    public let status: Int
    public let headers: [String: String]
    /// The resolved body: the cached one when GitHub answered 304.
    public let body: String
    public let failure: String?
    /// Order in which the Swift client took the answers into account (the order its rate tracking saw them). Concurrent requests finish in
    /// any order, so a replay delivers them in this order to end with the same last-seen quota. Nil for a request that got no answer, and
    /// for tapes recorded before this field existed.
    public var seq: Int? = nil
}

public final class GitHubClient {
    /// Called for every request with its result. Nil (the default) costs nothing.
    public var tape: ((TapeEntry) -> Void)?
    private let transport: HTTPTransport
    /// Without a trailing slash. Tests and the end-to-end harness point this at a fake GitHub.
    public let baseURL: String
    private let tokenSource: () -> String?
    private var token: String?
    private var etags: [String: (etag: String, json: Any)] = [:]
    private let lock = NSLock()
    public let usage: UsageMeter
    private var graphqlRateInfo: RateInfo?
    private var restRateInfo: RateInfo?
    private var trackSeq = 0
    /// Requests allowed in flight at once, however many threads ask.
    private let inFlight = DispatchSemaphore(value: 6)
    public var graphqlRate: RateInfo? { lock.lock(); defer { lock.unlock() }; return graphqlRateInfo }
    public var restRate: RateInfo? { lock.lock(); defer { lock.unlock() }; return restRateInfo }

    /// A new holder starts from the quota the previous one last saw instead of assuming a full one.
    public func seedRates(rest: RateInfo?, graphql: RateInfo?) {
        lock.lock(); defer { lock.unlock() }
        restRateInfo = rest ?? restRateInfo; graphqlRateInfo = graphql ?? graphqlRateInfo
    }

    public init(transport: HTTPTransport = URLSessionTransport(), tokenSource: @escaping () -> String?, usage: UsageMeter = UsageMeter(),
                baseURL: String = "https://api.github.com") {
        self.baseURL = baseURL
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

    private func currentToken(refresh: Bool = false) throws -> String {
        lock.lock(); defer { lock.unlock() }
        if refresh || token == nil { token = tokenSource() }
        guard let t = token else { throw GitHubFailure.notLoggedIn }
        return t
    }

    // MARK: requests

    private func perform(_ build: (String) -> URLRequest) throws -> (reply: HTTPReply, seq: Int) {
        var retried = false
        while true {
            let tok = try currentToken(refresh: retried)
            let reply: HTTPReply
            inFlight.wait()
            defer { inFlight.signal() }
            do { reply = try transport.send(build(tok)) } catch let e as GitHubFailure { throw e } catch { throw GitHubFailure.offline }
            let seq = track(reply)
            if reply.status == 401 {
                if retried { throw GitHubFailure.notLoggedIn }
                retried = true
                continue
            }
            return (reply, seq)
        }
    }

    /// Takes the reply's quota headers in; the sequence number and the write happen under one lock, so `seq` is exactly the order of the writes.
    private func track(_ r: HTTPReply) -> Int {
        let info: RateInfo? = {
            guard let limit = r.headers["x-ratelimit-limit"].flatMap(Int.init),
                  let rem = r.headers["x-ratelimit-remaining"].flatMap(Int.init) else { return nil }
            let reset = r.headers["x-ratelimit-reset"].flatMap(Double.init).map { Date(timeIntervalSince1970: $0) }
            return RateInfo(limit: limit, remaining: rem, resetAt: reset)
        }()
        lock.lock(); defer { lock.unlock() }
        trackSeq += 1
        if let info {
            if r.headers["x-ratelimit-resource"] == "graphql" { graphqlRateInfo = info } else { restRateInfo = info }
        }
        return trackSeq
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

    /// The ETag cache for handoff and shadow start: path, ETag, body as JSON text; sorted by path.
    public func exportCache() -> [(path: String, etag: String, body: String)] {
        lock.lock(); defer { lock.unlock() }
        return etags.map { path, v in
            let data = (try? JSONSerialization.data(withJSONObject: v.json, options: [.fragmentsAllowed])) ?? Data("null".utf8)
            return (path, v.etag, String(decoding: data, as: UTF8.self))
        }.sorted { $0.path < $1.path }
    }

    private func record(method: String, path: String, query: String? = nil, ifNoneMatch: String? = nil, reply: HTTPReply?, seq: Int? = nil, body: String? = nil, failure: GitHubFailure? = nil) {
        guard let tape else { return }
        let text = body ?? reply.map { String(decoding: $0.body, as: UTF8.self) } ?? ""
        tape(TapeEntry(method: method, path: path, query: query, ifNoneMatch: ifNoneMatch, status: reply?.status ?? 0, headers: reply?.headers ?? [:], body: text,
                       failure: failure.map { f -> String in if case .notLoggedIn = f { return "notLoggedIn" }; return "offline" }, seq: seq))
    }

    public func graphql(_ query: String, category: UsageCategory = .other) throws -> [String: Any] {
        let reply: HTTPReply
        let seq: Int
        do {
            (reply, seq) = try perform { tok in
                var req = URLRequest(url: URL(string: baseURL + "/graphql")!)
                req.httpMethod = "POST"
                req.setValue("bearer \(tok)", forHTTPHeaderField: "Authorization")
                req.setValue("WaitBoard", forHTTPHeaderField: "User-Agent")
                req.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query])
                return req
            }
        } catch let f as GitHubFailure { record(method: "POST", path: "/graphql", query: query, reply: nil, failure: f); throw f }
        record(method: "POST", path: "/graphql", query: query, reply: reply, seq: seq)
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

    /// One REST call whose status the caller reads itself: no ETag cache, and no error for a 3xx, 4xx or 5xx reply.
    public func call(_ method: String, _ path: String) throws -> HTTPReply {
        guard URLSafety.isSafeAPIPath(path), let url = URL(string: baseURL + "/" + path) else { throw GitHubFailure.malformed }
        let reply = try perform { tok in
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.setValue("bearer \(tok)", forHTTPHeaderField: "Authorization")
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("WaitBoard", forHTTPHeaderField: "User-Agent")
            return req
        }.reply
        usage.recordREST()
        return reply
    }

    /// A pre-signed download link GitHub redirected to: fetched without the token. Plain http is accepted only when the API itself is (a local fake).
    public func download(_ address: String) throws -> HTTPReply {
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), scheme == "https" || (scheme == "http" && baseURL.hasPrefix("http://"))
        else { throw GitHubFailure.malformed }
        var req = URLRequest(url: url)
        req.setValue("WaitBoard", forHTTPHeaderField: "User-Agent")
        do { return try transport.send(req) } catch let e as GitHubFailure { throw e } catch { throw GitHubFailure.offline }
    }

    public struct RESTResult { public let json: Any; public let notModified: Bool }

    /// GET with ETag: an unchanged resource answers 304, which costs no quota, and the cached body is returned.
    public func rest(_ path: String, category: UsageCategory = .other) throws -> RESTResult {
        guard URLSafety.isSafeAPIPath(path) else { throw GitHubFailure.malformed }
        let cached: (etag: String, json: Any)? = { lock.lock(); defer { lock.unlock() }; return etags[path] }()
        let reply: HTTPReply
        let seq: Int
        do {
            (reply, seq) = try perform { tok in
                var req = URLRequest(url: URL(string: baseURL + "/" + path) ?? URL(string: baseURL + "/rate_limit")!)
                req.setValue("bearer \(tok)", forHTTPHeaderField: "Authorization")
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                req.setValue("WaitBoard", forHTTPHeaderField: "User-Agent")
                if let c = cached { req.setValue(c.etag, forHTTPHeaderField: "If-None-Match") }
                return req
            }
        } catch let f as GitHubFailure { record(method: "GET", path: "/" + path, ifNoneMatch: cached?.etag, reply: nil, failure: f); throw f }
        if tape != nil {
            var resolved: String?
            if reply.status == 304, let c = cached, let d = try? JSONSerialization.data(withJSONObject: c.json, options: [.fragmentsAllowed]) { resolved = String(decoding: d, as: UTF8.self) }
            record(method: "GET", path: "/" + path, ifNoneMatch: cached?.etag, reply: reply, seq: seq, body: resolved)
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
