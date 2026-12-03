// GraphQL: PR and branch-head check state in one request, parsed into CheckSnapshot values.
import Foundation

public enum CheckStatus: String, Equatable, Codable {
    case pass, fail, run, queue, cancelled
    public var isComplete: Bool { self == .pass || self == .fail || self == .cancelled }
}

public struct CheckItem: Equatable {
    public let name: String
    public let status: CheckStatus
    public let startedAt: Date?
    public let completedAt: Date?
    public let url: String?
    public let workflow: String?
    public let runURL: String?

    public var duration: TimeInterval? {
        guard let s = startedAt, let c = completedAt else { return nil }
        return max(0, c.timeIntervalSince(s))
    }
}

public enum CheckTarget: Hashable {
    case pr(RepoRef, Int)
    case branch(RepoRef, String)

    public var repo: RepoRef {
        switch self { case .pr(let r, _), .branch(let r, _): return r }
    }
    public var key: String {
        switch self {
        case .pr(let r, let n): return "\(r.slug)#\(n)"
        case .branch(let r, let b): return "\(r.slug)@\(b)"
        }
    }
}

public struct TrainComment: Equatable {
    public let body: String
    public let at: Date?
    public var url: String? = nil
    public var author: String? = nil
    /// GitHub's authorAssociation: OWNER, MEMBER, COLLABORATOR, CONTRIBUTOR, NONE, ...
    public var association: String? = nil
}

public struct CheckSnapshot: Equatable {
    public let target: CheckTarget
    public var prTitle: String?
    public var prURL: String?
    public var prOpen: Bool
    public var isDraft: Bool
    public var headRef: String?
    public var labels: [String]
    public var comments: [TrainComment]
    public var sha: String
    public var headline: String
    public var committedAt: Date?
    public var checks: [CheckItem]
    public var fetchedAt: Date
    /// Login of whoever opened the PR
    public var prAuthor: String? = nil
    /// The author's relationship to the repo (GitHub's authorAssociation of the PR)
    public var prAuthorAssociation: String? = nil

    public var failed: [CheckItem] { checks.filter { $0.status == .fail } }
    public var unfinished: [CheckItem] { checks.filter { !$0.status.isComplete } }
    public var finishedAt: Date? { checks.compactMap(\.completedAt).max() }
    public var startedAt: Date? { checks.compactMap(\.startedAt).min() }
}

public enum CheckQuery {
    static func lit(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s], options: [.withoutEscapingSlashes])) ?? Data()
        let arr = String(decoding: data, as: UTF8.self)
        return String(arr.dropFirst().dropLast())
    }

    static let rollup = """
    statusCheckRollup { state contexts(first: 60) { nodes {
      __typename
      ... on CheckRun { name status conclusion startedAt completedAt detailsUrl checkSuite { workflowRun { url workflow { name } } } }
      ... on StatusContext { context state targetUrl createdAt }
    } } }
    """

    static let commit = "oid messageHeadline committedDate \(rollup)"

    public static func build(_ targets: [CheckTarget]) -> String {
        var parts: [String] = []
        for (i, t) in targets.enumerated() {
            switch t {
            case .pr(let r, let n):
                parts.append("""
                t\(i): repository(owner: \(lit(r.owner)), name: \(lit(r.name))) { pullRequest(number: \(n)) {
                  title url state isDraft headRefName author { login } authorAssociation labels(first: 10) { nodes { name } }
                  comments(last: 5) { nodes { body createdAt url author { login } authorAssociation } }
                  commits(last: 1) { nodes { commit { \(commit) } } } } }
                """)
            case .branch(let r, let b):
                parts.append("""
                t\(i): repository(owner: \(lit(r.owner)), name: \(lit(r.name))) { ref(qualifiedName: \(lit("refs/heads/" + b))) { target { ... on Commit { \(commit) } } } }
                """)
            }
        }
        return "query { \(parts.joined(separator: "\n")) rateLimit { cost remaining limit resetAt } }"
    }

    public static func parse(_ data: [String: Any], targets: [CheckTarget], now: Date) -> [CheckTarget: CheckSnapshot] {
        var out: [CheckTarget: CheckSnapshot] = [:]
        for (i, t) in targets.enumerated() {
            guard let repo = data["t\(i)"] as? [String: Any] else { continue }
            switch t {
            case .pr:
                guard let pr = repo["pullRequest"] as? [String: Any] else { continue }
                let node = ((pr["commits"] as? [String: Any])?["nodes"] as? [[String: Any]])?.first?["commit"] as? [String: Any]
                let labels = (((pr["labels"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
                let comments = (((pr["comments"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []).compactMap { c -> TrainComment? in
                    guard let b = c["body"] as? String else { return nil }
                    return TrainComment(body: b, at: Date.parseISO(c["createdAt"] as? String), url: c["url"] as? String,
                                        author: (c["author"] as? [String: Any])?["login"] as? String, association: c["authorAssociation"] as? String)
                }
                var snap = snapshot(t, node: node, now: now, title: pr["title"] as? String, url: pr["url"] as? String,
                                    open: (pr["state"] as? String) == "OPEN", draft: (pr["isDraft"] as? Bool) ?? false,
                                    head: pr["headRefName"] as? String, labels: labels, comments: comments)
                snap.prAuthor = (pr["author"] as? [String: Any])?["login"] as? String
                snap.prAuthorAssociation = pr["authorAssociation"] as? String
                out[t] = snap
            case .branch:
                let node = (repo["ref"] as? [String: Any])?["target"] as? [String: Any]
                guard node != nil else { continue }
                out[t] = snapshot(t, node: node, now: now, title: nil, url: nil, open: true, draft: false, head: nil, labels: [], comments: [])
            }
        }
        return out
    }

    private static func snapshot(_ t: CheckTarget, node: [String: Any]?, now: Date, title: String?, url: String?, open: Bool,
                                 draft: Bool, head: String?, labels: [String], comments: [TrainComment]) -> CheckSnapshot {
        let rollupObj = node?["statusCheckRollup"] as? [String: Any]
        let nodes = ((rollupObj?["contexts"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
        return CheckSnapshot(
            target: t, prTitle: title, prURL: url, prOpen: open, isDraft: draft, headRef: head, labels: labels, comments: comments,
            sha: (node?["oid"] as? String) ?? "", headline: (node?["messageHeadline"] as? String) ?? "",
            committedAt: Date.parseISO(node?["committedDate"] as? String),
            checks: nodes.compactMap(parseContext), fetchedAt: now)
    }

    static func parseContext(_ n: [String: Any]) -> CheckItem? {
        switch n["__typename"] as? String {
        case "CheckRun":
            guard let name = n["name"] as? String else { return nil }
            let run = (n["checkSuite"] as? [String: Any])?["workflowRun"] as? [String: Any]
            return CheckItem(
                name: name, status: mapRun(status: n["status"] as? String, conclusion: n["conclusion"] as? String),
                startedAt: Date.parseISO(n["startedAt"] as? String), completedAt: Date.parseISO(n["completedAt"] as? String),
                url: n["detailsUrl"] as? String, workflow: (run?["workflow"] as? [String: Any])?["name"] as? String, runURL: run?["url"] as? String)
        case "StatusContext":
            guard let name = n["context"] as? String else { return nil }
            let st: CheckStatus
            switch n["state"] as? String {
            case "SUCCESS": st = .pass
            case "FAILURE", "ERROR": st = .fail
            default: st = .run
            }
            return CheckItem(name: name, status: st, startedAt: Date.parseISO(n["createdAt"] as? String), completedAt: nil,
                             url: n["targetUrl"] as? String, workflow: nil, runURL: nil)
        default: return nil
        }
    }

    public static func mapRun(status: String?, conclusion: String?) -> CheckStatus {
        switch status {
        case "COMPLETED":
            switch conclusion {
            case "SUCCESS", "NEUTRAL", "SKIPPED": return .pass
            case "FAILURE", "TIMED_OUT", "STARTUP_FAILURE": return .fail
            default: return .cancelled
            }
        case "IN_PROGRESS": return .run
        default: return .queue   // QUEUED, WAITING, PENDING, REQUESTED
        }
    }
}
