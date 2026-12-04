// Settings logic for adding repos: candidates the user can read, the checks run on a chosen repo,
// and how watched repos and train repos are listed.
import Foundation

public struct RepoCandidate: Equatable, Identifiable {
    public let slug: String
    public let pushedAt: Date?
    public var id: String { slug.lowercased() }
    public init(slug: String, pushedAt: Date?) { self.slug = slug; self.pushedAt = pushedAt }
}

/// What the checks on a chosen repo found.
public struct RepoProbeInfo: Equatable {
    public let slug: String
    public let defaultBranch: String
    public let canPush: Bool
    /// The repo's `.github/merge-train.json`; nil when it has none
    public let trainConfig: TrainConfig?
    public init(slug: String, defaultBranch: String, canPush: Bool, trainConfig: TrainConfig?) {
        self.slug = slug; self.defaultBranch = defaultBranch; self.canPush = canPush; self.trainConfig = trainConfig
    }
}

public enum RepoProbeOutcome: Equatable {
    case ok(RepoProbeInfo)
    case notFound
    case failed(GitHubFailure)
}

public enum RepoDiscovery {
    /// `GET user/repos?sort=pushed`: archived repos left out, most recently pushed first.
    public static func parseCandidates(_ json: Any) -> [RepoCandidate] {
        guard let items = json as? [[String: Any]] else { return [] }
        return items.compactMap { o -> RepoCandidate? in
            guard let name = o["full_name"] as? String, (o["archived"] as? Bool) != true else { return nil }
            return RepoCandidate(slug: name, pushedAt: Date.parseISO(o["pushed_at"] as? String))
        }
        .sorted { ($0.pushedAt ?? .distantPast) > ($1.pushedAt ?? .distantPast) }
    }

    /// Candidates matching what was typed (case-insensitive, all words), without repos already listed.
    public static func filter(_ all: [RepoCandidate], query: String, excluding: [String]) -> [RepoCandidate] {
        let skip = Set(excluding.map { $0.lowercased() })
        let words = query.lowercased().split(whereSeparator: { $0 == " " || $0 == "/" }).map(String.init)
        return all.filter { c in
            let s = c.slug.lowercased()
            return !skip.contains(s) && words.allSatisfy { s.contains($0) }
        }
    }

    /// "5 min ago", "2 hr ago", "yesterday", "3 d ago"
    public static func pushedText(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "—" }
        let s = max(0, now.timeIntervalSince(date))
        if s < 3600 { return LF("%d min ago", max(1, Int(s / 60))) }
        if s < 86400 { return LF("%d hr ago", Int(s / 3600)) }
        if s < 2 * 86400 { return L("yesterday") }
        return LF("%d d ago", Int(s / 86400))
    }

    /// Combine the repo reply and the config file lookup into the result shown in the sheet.
    public static func makeInfo(slug: String, repo json: Any, trainConfig: TrainConfig?) -> RepoProbeOutcome {
        guard let o = json as? [String: Any] else { return .failed(.malformed) }
        let perms = o["permissions"] as? [String: Any]
        return .ok(RepoProbeInfo(slug: (o["full_name"] as? String) ?? slug, defaultBranch: (o["default_branch"] as? String) ?? "main",
                                 canPush: (perms?["push"] as? Bool) ?? false, trainConfig: trainConfig))
    }

    public static func fetchCandidates(client: GitHubClient) -> Result<[RepoCandidate], GitHubFailure> {
        do {
            let r = try client.rest("user/repos?sort=pushed&direction=desc&per_page=100&affiliation=owner,collaborator,organization_member", category: .discovery)
            return .success(parseCandidates(r.json))
        } catch let f as GitHubFailure {
            return .failure(f)
        } catch {
            return .failure(.malformed)
        }
    }

    /// Can the repo be read, what is its default branch, does it carry a train config.
    public static func probe(slug: String, client: GitHubClient) -> RepoProbeOutcome {
        do {
            let repo = try client.rest("repos/\(slug)", category: .discovery)
            var config: TrainConfig?
            do {
                let file = try client.rest("repos/\(slug)/contents/.github/merge-train.json", category: .discovery)
                config = TrainConfig.fromContents(file.json, repo: slug)
            } catch GitHubFailure.notFound {
                config = nil
            }
            return makeInfo(slug: slug, repo: repo.json, trainConfig: config)
        } catch GitHubFailure.notFound {
            return .notFound
        } catch GitHubFailure.forbidden {
            return .notFound
        } catch let f as GitHubFailure {
            return .failed(f)
        } catch {
            return .failed(.malformed)
        }
    }
}

public extension RepoDiscovery {
    /// Why a repo could not be checked, and what to do next.
    static func failureText(_ failure: GitHubFailure?, slug: String, account: String) -> (title: String, detail: String) {
        switch failure {
        case nil, .notFound?, .forbidden?:
            return (LF("Not found or no access: %@", slug), LF("The gh account %@ cannot read this repo. Check the name, or run gh auth login in a terminal with an account that has access.", account))
        case .notLoggedIn?:
            return (L("Not logged in to GitHub"), L("Run gh auth login in a terminal, then try again."))
        case .rateLimited?:
            return (L("GitHub API quota used up"), L("Try again after the quota resets; repos already watched are not affected."))
        case .offline?:
            return (L("Can't reach GitHub"), L("Check your network connection and try again."))
        case .http(let code)?:
            return (LF("Unexpected GitHub response (HTTP %d)", code), L("Try again later."))
        case .malformed?:
            return (L("Can't read the GitHub response"), L("Try again later."))
        }
    }
}

public struct WatchedRepoEntry: Equatable, Identifiable {
    public enum Origin: Equatable { case auto, manual }
    public let slug: String
    public let origin: Origin
    public var id: String { slug.lowercased() }
}

public enum WatchedRepoList {
    /// Watched repos in order; the ones the user added by hand are "manual", the rest came from a session.
    public static func entries(watched: [String], extra: [String]) -> [WatchedRepoEntry] {
        let manual = Set(extra.map { $0.lowercased() })
        return watched.map { WatchedRepoEntry(slug: $0, origin: manual.contains($0.lowercased()) ? .manual : .auto) }
    }

    /// Adding a repo by hand: it joins `extra` and stops being "removed".
    public static func adding(_ slug: String, to prefs: Prefs) -> Prefs {
        var p = prefs
        p.removedRepos.removeAll { $0.lowercased() == slug.lowercased() }
        if !p.extraRepos.contains(where: { $0.lowercased() == slug.lowercased() }) { p.extraRepos.append(slug) }
        return p
    }

    /// Removing: hand-added repos leave `extra`; every removal is remembered so a session cannot bring it back.
    public static func removing(_ slug: String, from prefs: Prefs) -> Prefs {
        var p = prefs
        p.extraRepos.removeAll { $0.lowercased() == slug.lowercased() }
        if !p.removedRepos.contains(where: { $0.lowercased() == slug.lowercased() }) { p.removedRepos.append(slug) }
        return p
    }
}

public struct TrainEntry: Equatable, Identifiable {
    public enum Origin: Equatable { case detected, manual }
    public let repo: String
    public let origin: Origin
    public var id: String { repo.lowercased() }
    /// Repos found through their config file go away only when the file does.
    public var removable: Bool { origin == .manual }
}

public enum TrainList {
    /// Detected repos first, then hand-added ones; a repo in both is listed once, as hand-added (its labels win).
    public static func entries(detected: [String], manual: [TrainConfig]) -> [TrainEntry] {
        let manualIDs = Set(manual.map(\.id))
        return detected.filter { !manualIDs.contains($0.lowercased()) }.map { TrainEntry(repo: $0, origin: .detected) }
            + manual.map { TrainEntry(repo: $0.repo, origin: .manual) }
    }

    public static func isListed(_ slug: String, detected: [String], manual: [TrainConfig]) -> Bool {
        let id = slug.lowercased()
        return detected.contains { $0.lowercased() == id } || manual.contains { $0.id == id }
    }

    /// A hand-added config needs all three fields.
    public static func config(repo: String, member: String, failed: String, prefix: String) -> TrainConfig? {
        let m = member.trimmingCharacters(in: .whitespaces), f = failed.trimmingCharacters(in: .whitespaces), p = prefix.trimmingCharacters(in: .whitespaces)
        guard RepoRef(slug: repo) != nil, !m.isEmpty, !f.isEmpty, !p.isEmpty else { return nil }
        return TrainConfig(repo: repo, memberLabel: m, failedLabel: f, trainTitlePrefix: p)
    }
}
