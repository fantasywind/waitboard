// GitHub Actions: queued / in-progress jobs per repo, org runners, and queue estimates.
import Foundation

public struct ActionJob: Equatable, Codable {
    public let id: Int
    public let runID: Int
    public let repo: RepoRef
    public let name: String
    public let labels: [String]
    public let status: String          // queued | in_progress | waiting
    public let createdAt: Date
    public let startedAt: Date?
    public let runnerName: String?
    public let workflow: String
    public let runNumber: Int
    public let runURL: String
    public let headSHA: String
    public let headBranch: String
    // Only known for a job looked up after it finished (backfill and reconcile).
    public var completedAt: Date? = nil
    public var runnerID: Int? = nil
    public var conclusion: String? = nil

    public var isSelfHosted: Bool { labels.contains { $0.lowercased() == "self-hosted" } }
    public var isQueued: Bool { status != "in_progress" }
}

public struct ActionRunner: Equatable, Codable {
    public let id: Int
    public let org: String
    public let name: String
    public let online: Bool
    public let busy: Bool
    public let labels: [String]

    public var arch: String { RunnerArch.of(labels: labels) }
    public func accepts(_ jobLabels: [String]) -> Bool {
        let mine = Set(labels.map { $0.lowercased() })
        return Set(jobLabels.map { $0.lowercased() }).isSubset(of: mine)
    }
}

public struct QueueSnapshot: Equatable, Codable {
    public var jobs: [ActionJob]
    public var runners: [ActionRunner]
    public var runnerOrgsDenied: [String]   // orgs where listing runners was refused
    public var fetchedAt: Date
    public static let empty = QueueSnapshot(jobs: [], runners: [], runnerOrgsDenied: [], fetchedAt: .distantPast)
}

public enum ActionsParser {
    /// Jobs of a run; finished ones are skipped unless `includeCompleted` (the backfill wants exactly those).
    public static func jobs(_ json: Any, repo: RepoRef, run: [String: Any], includeCompleted: Bool = false) -> [ActionJob] {
        guard let list = (json as? [String: Any])?["jobs"] as? [[String: Any]] else { return [] }
        let runID = run["id"] as? Int ?? 0
        return list.compactMap { j in
            guard let id = j["id"] as? Int, let status = j["status"] as? String, includeCompleted || status != "completed",
                  let created = Date.parseISO(j["created_at"] as? String) else { return nil }
            return ActionJob(
                id: id, runID: runID, repo: repo, name: (j["name"] as? String) ?? "", labels: (j["labels"] as? [String]) ?? [],
                status: status, createdAt: created, startedAt: Date.parseISO(j["started_at"] as? String),
                runnerName: j["runner_name"] as? String, workflow: (run["name"] as? String) ?? "",
                runNumber: run["run_number"] as? Int ?? 0, runURL: (run["html_url"] as? String) ?? "",
                headSHA: (run["head_sha"] as? String) ?? "", headBranch: (run["head_branch"] as? String) ?? (j["head_branch"] as? String) ?? "",
                completedAt: Date.parseISO(j["completed_at"] as? String), runnerID: j["runner_id"] as? Int, conclusion: j["conclusion"] as? String)
        }
    }

    public static func runners(_ json: Any, org: String) -> [ActionRunner] {
        guard let list = (json as? [String: Any])?["runners"] as? [[String: Any]] else { return [] }
        return list.compactMap { r in
            guard let id = r["id"] as? Int, let name = r["name"] as? String else { return nil }
            let labels = ((r["labels"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
            return ActionRunner(id: id, org: org, name: name, online: (r["status"] as? String) == "online",
                                busy: (r["busy"] as? Bool) ?? false, labels: labels)
        }
    }
}

public enum ActionsFetcher {
    public static func jobs(client: GitHubClient, repo: RepoRef) throws -> [ActionJob] {
        // both run lists at once, then every run's jobs at once
        let lists = Parallel.map(["queued", "in_progress"]) { status in
            attempt { try client.rest("repos/\(repo.slug)/actions/runs?status=\(status)&per_page=30", category: .queueRuns).json }
        }
        var seen = Set<Int>()
        var runs: [(id: Int, run: [String: Any])] = []
        for list in lists {
            let json = try list.get()
            for run in ((json as? [String: Any])?["workflow_runs"] as? [[String: Any]] ?? []).prefix(20) {
                guard let id = run["id"] as? Int, seen.insert(id).inserted else { continue }
                runs.append((id, run))
            }
        }
        let details = Parallel.map(runs) { r in
            attempt { ActionsParser.jobs(try client.rest("repos/\(repo.slug)/actions/runs/\(r.id)/jobs?per_page=100", category: .queueJobs).json, repo: repo, run: r.run) }
        }
        return try details.flatMap { try $0.get() }
    }

    public static func runners(client: GitHubClient, org: String) throws -> [ActionRunner] {
        ActionsParser.runners(try client.rest("orgs/\(org)/actions/runners?per_page=100", category: .runners).json, org: org)
    }
}

/// Which repos' queues to ask about this round.
public enum QueuePacing {
    /// A repo with nothing running is asked at most this often.
    public static let idleEvery: TimeInterval = 300

    public static func due(_ repos: [RepoRef], hot: Set<String>, lastAsked: [RepoRef: Date], now: Date, idleEvery: TimeInterval = QueuePacing.idleEvery) -> [RepoRef] {
        repos.filter { hot.contains($0.slug.lowercased()) || lastAsked[$0].map { now.timeIntervalSince($0) >= idleEvery } ?? true }
    }
}

/// Queue order and time estimates (see docs/ui-copy.md).
public enum QueueEstimator {
    /// Queued jobs that compete for the same runners (same label set), oldest first.
    public static func line(for job: ActionJob, in jobs: [ActionJob]) -> [ActionJob] {
        let key = Set(job.labels.map { $0.lowercased() })
        return jobs.filter { $0.isQueued && Set($0.labels.map { $0.lowercased() }) == key }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    /// 1-based position, nil when the job is not queued.
    public static func position(of job: ActionJob, in jobs: [ActionJob]) -> Int? {
        line(for: job, in: jobs).firstIndex { $0.id == job.id }.map { $0 + 1 }
    }

    /// ceil(jobs ahead / usable runners) * median job duration. Fewer than `minSamples` samples: no estimate.
    public static func startEstimate(ahead: Int, runners: Int, medianJob: Double?, samples: Int, minSamples: Int = 5) -> TimeInterval? {
        guard runners > 0, samples >= minSamples, let m = medianJob else { return nil }
        let waves = Int((Double(ahead) / Double(runners)).rounded(.up))
        return Double(max(waves, 1)) * m
    }

    /// Keep the previous number when the new one moved less than two minutes, so the panel does not flicker.
    public static func smoothed(previous: TimeInterval?, new: TimeInterval?, threshold: TimeInterval = 120) -> TimeInterval? {
        guard let new else { return nil }
        guard let previous, abs(previous - new) < threshold else { return new }
        return previous
    }
}

/// What happened to jobs/runs between two polls: those that vanished have finished and are looked up once.
public enum Reconcile {
    public static func vanished(previous: Set<Int>, current: Set<Int>) -> Set<Int> { previous.subtracting(current) }
}
