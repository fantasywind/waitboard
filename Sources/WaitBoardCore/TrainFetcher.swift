// Reads one merge train repo from GitHub: the open PR list (train PR, waiting and removed PRs), the train PR's checks,
// the newest train comment and the last release. Every request is a plain REST GET with an ETag (an unchanged answer is a free 304) and counts as `train`.
import Foundation

public enum TrainFetcher {
    /// With people waiting or a train on the road the repo is looked at every minute, otherwise every 5 minutes.
    public static let activeEvery: TimeInterval = 60
    public static let idleEvery: TimeInterval = 300
    /// The list of closed train PRs (for the last merge time when there is no deploy branch) is refreshed at most this often
    static let closedEvery: TimeInterval = 300

    public static func isActive(_ d: TrainData?) -> Bool { d.map { $0.train != nil || !$0.passengers.isEmpty } ?? true }

    public static func due(_ d: TrainData?, asked: Date?, now: Date) -> Bool {
        guard let asked else { return true }
        return now.timeIntervalSince(asked) >= (isActive(d) ? activeEvery : idleEvery) - 2
    }

    private static func encode(_ s: String) -> String { URLSafety.component(s) }

    private static func date(_ v: Any?) -> Date? { Date.parseISO(v as? String) }

    public static func fetch(client: GitHubClient, config: TrainConfig, previous: TrainData?, now: Date,
                             integrators: Set<String> = []) -> Result<TrainData, GitHubFailure> {
        let slug = config.repo
        var data = TrainData(repo: slug, fetchedAt: now)
        // a config from a repo's own file that names odd branches is not used for any request
        guard config.isValid else { data.readable = false; data.configInvalid = true; return .success(data) }
        data.closedFetchedAt = previous?.closedFetchedAt
        // the author of the train seen last time stays known after that train closes
        data.closedTrainAuthor = previous?.train?.author ?? previous?.closedTrainAuthor
        data.lastRelease = previous?.lastRelease
        data.releaseIsDeploy = previous?.releaseIsDeploy ?? false

        // 1. open PRs of the base branch (up to 300): the train PR, the passengers and the removed ones
        var pulls: [[String: Any]] = []
        for page in 1...3 {
            let r: RESTRead
            do { r = try client.rest("repos/\(slug)/pulls?state=open&base=\(encode(config.base))&per_page=100&page=\(page)", category: .train) }
            catch let f as GitHubFailure {
                if f == .notFound || f == .forbidden { var d = data; d.readable = false; return .success(d) }
                return .failure(f)
            } catch { return .failure(.offline) }
            let list = (r.json as? [[String: Any]]) ?? []
            pulls += list
            if list.count < 100 { break }
        }
        let trainPR = pulls.filter { isTrain($0, config: config) }.max { ($0["number"] as? Int ?? 0) < ($1["number"] as? Int ?? 0) }
        data.train = trainPR.flatMap { info($0) }
        let trainNumber = data.train?.number
        func labels(_ p: [String: Any]) -> Set<String> { Set((p["labels"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }) }
        func passenger(_ p: [String: Any]) -> TrainPassenger? {
            guard let n = p["number"] as? Int else { return nil }
            return TrainPassenger(number: n, title: (p["title"] as? String) ?? "", url: (p["html_url"] as? String) ?? "https://github.com/\(slug)/pull/\(n)", updatedAt: date(p["updated_at"]),
                                 author: (p["user"] as? [String: Any])?["login"] as? String)
        }
        data.passengers = pulls.filter { ($0["number"] as? Int) != trainNumber && labels($0).contains(config.memberLabel) }.compactMap(passenger)
        data.removed = pulls.filter { ($0["number"] as? Int) != trainNumber && labels($0).contains(config.failedLabel) && !labels($0).contains(config.memberLabel) }.compactMap(passenger)

        // 2. the train PR's checks
        data.ci = nil
        if let t = data.train {
            switch attempt({ try client.rest("repos/\(slug)/commits/\(encode(t.headSha))/check-runs?per_page=100", category: .train) }) {
            case .success(let r): data.ci = checks(r.json)
            case .failure(let f): if f != .notFound && f != .forbidden { return .failure(f) }
            }
        }

        // 3. the newest 🚂 comments of the repo (only worth a request while someone waits or a train is out); whose count is settled after step 4
        var trainComments: [[String: Any]] = []
        if data.train != nil || !data.passengers.isEmpty {
            switch attempt({ try client.rest("repos/\(slug)/issues/comments?sort=created&direction=desc&per_page=30", category: .train) }) {
            case .success(let r):
                trainComments = (r.json as? [[String: Any]] ?? []).filter { (($0["body"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("🚂") }
            case .failure(let f): if f != .notFound && f != .forbidden { return .failure(f) }
            }
        }

        // 4. the last release: the deploy branch's newest commit; without one (or when it does not exist) the latest closed train PR
        var released = false
        if let branch = config.deployBranch {
            switch attempt({ try client.rest("repos/\(slug)/branches/\(URLSafety.branchPath(branch))", category: .train) }) {
            case .success(let r):
                let commit = ((r.json as? [String: Any])?["commit"] as? [String: Any])?["commit"] as? [String: Any]
                if let t = date((commit?["committer"] as? [String: Any])?["date"]) ?? date((commit?["author"] as? [String: Any])?["date"]) {
                    data.lastRelease = t; data.releaseIsDeploy = true; released = true
                }
            case .failure(let f): if f != .notFound && f != .forbidden { return .failure(f) }
            }
        }
        if !released {
            data.releaseIsDeploy = false
            let vanished = previous?.train != nil && data.train == nil
            if data.closedFetchedAt.map({ now.timeIntervalSince($0) >= closedEvery }) ?? true || vanished {
                switch attempt({ try client.rest("repos/\(slug)/pulls?state=closed&base=\(encode(config.base))&sort=updated&direction=desc&per_page=30", category: .train) }) {
                case .success(let r):
                    let closed = (r.json as? [[String: Any]] ?? []).filter { isTrain($0, config: config) }
                        .compactMap { p -> (Date, String?)? in date(p["closed_at"]).map { ($0, (p["user"] as? [String: Any])?["login"] as? String) } }
                        .max { $0.0 < $1.0 }
                    data.lastRelease = closed?.0
                    data.closedTrainAuthor = closed?.1 ?? data.closedTrainAuthor
                    data.closedFetchedAt = now
                case .failure(let f): if f != .notFound && f != .forbidden { return .failure(f) }
                }
            }
        }

        // anyone can write a 🚂 comment: only a train PR's author or a known integrator names the driver or counts as activity
        let trusted = TrainLog.trustedAuthors([data.train?.author, data.closedTrainAuthor], integrators: integrators)
        func login(_ c: [String: Any]) -> String? { (c["user"] as? [String: Any])?["login"] as? String }
        let hit = trainComments.first { TrainLog.isTrusted(login($0), trusted) }
        data.lastComment = hit.flatMap { date($0["created_at"]) }
        data.commentAuthor = hit.flatMap(login) ?? previous?.commentAuthor.flatMap { TrainLog.isTrusted($0, trusted) ? $0 : nil }
        data.driver = data.train?.author ?? data.commentAuthor ?? data.closedTrainAuthor
        return .success(data)
    }

    typealias RESTRead = GitHubClient.RESTResult

    /// The integrator's own PR: from this repo (not a fork), its branch and title start with the configured prefixes.
    static func isTrain(_ p: [String: Any], config: TrainConfig) -> Bool {
        let head = p["head"] as? [String: Any]
        let ref = (head?["ref"] as? String) ?? ""
        let from = ((head?["repo"] as? [String: Any])?["full_name"] as? String) ?? ""
        return ref.hasPrefix(config.trainBranchPrefix) && ((p["title"] as? String) ?? "").hasPrefix(config.trainTitlePrefix)
            && from.lowercased() == config.repo.lowercased()
    }

    static func info(_ p: [String: Any]) -> TrainPRInfo? {
        guard let n = p["number"] as? Int, let sha = (p["head"] as? [String: Any])?["sha"] as? String else { return nil }
        return TrainPRInfo(number: n, title: (p["title"] as? String) ?? "", url: (p["html_url"] as? String) ?? "", author: (p["user"] as? [String: Any])?["login"] as? String,
                           headSha: sha, updatedAt: date(p["updated_at"]), members: members(body: (p["body"] as? String) ?? ""), createdAt: date(p["created_at"]))
    }

    /// The members the integrator wrote into the PR body: `<!-- merge-train-meta {"members":[{"number":12,...}]} -->`, else the `- #12` lines.
    static func members(body: String) -> [Int] {
        if let start = body.range(of: "<!-- merge-train-meta"), let end = body.range(of: "-->", range: start.upperBound..<body.endIndex),
           let data = body[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
           let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let list = o["members"] as? [[String: Any]] {
            return list.compactMap { $0["number"] as? Int }
        }
        return body.split(whereSeparator: \.isNewline).compactMap { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("- #") else { return nil }
            return Int(t.dropFirst(3).prefix { $0.isNumber })
        }
    }

    /// Done = finished checks; failed = failure, cancelled and the like (the kit treats a cancelled check as red too).
    static func checks(_ json: Any) -> TrainCI {
        let runs = (json as? [String: Any])?["check_runs"] as? [[String: Any]] ?? []
        let redConclusions: Set<String> = ["failure", "cancelled", "timed_out", "action_required", "startup_failure", "stale"]
        let finished = runs.filter { ($0["status"] as? String) == "completed" }
        let failed = finished.filter { redConclusions.contains(($0["conclusion"] as? String) ?? "") }.count
        let at = finished.compactMap { date($0["completed_at"]) }.max()
        return TrainCI(done: finished.count, total: runs.count, failed: failed, finishedAt: finished.count == runs.count ? at : nil)
    }
}
