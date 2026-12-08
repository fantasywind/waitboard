// Merge train status per repo: who drives, which stage the train is in, how many PRs wait, when it last released, and whether the integrator stalled.
// The stages follow plugins/merge-train/skills/adopt-merge-train/kit/train.mjs (`tick`): one open train PR at a time, opened by the integrator's own account;
// CI pending -> wait; CI red -> the integrator drops a member or bisects; CI green -> squash-merge the members one by one, push the deploy branch, close the train PR.
import Foundation

public struct TrainPRInfo: Equatable, Codable {
    public var number: Int
    public var title: String
    public var url: String
    public var author: String?
    public var headSha: String
    public var updatedAt: Date?
    /// The members the integrator recorded in the PR body, in train order
    public var members: [Int]
    /// When the train left (the departure log). Not part of the wire form: a view handed to another device does not carry it.
    public var createdAt: Date?
    public init(number: Int, title: String, url: String, author: String?, headSha: String, updatedAt: Date?, members: [Int], createdAt: Date? = nil) {
        self.number = number; self.title = title; self.url = url; self.author = author; self.headSha = headSha; self.updatedAt = updatedAt; self.members = members
        self.createdAt = createdAt
    }
    private enum CodingKeys: String, CodingKey { case number, title, url, author, headSha, updatedAt, members }
}

public struct TrainPassenger: Equatable, Codable {
    public var number: Int
    public var title: String
    public var url: String
    public var updatedAt: Date?
    /// The PR author's login; nil in data from before it was recorded
    public var author: String?
    public init(number: Int, title: String, url: String, updatedAt: Date?, author: String? = nil) {
        self.number = number; self.title = title; self.url = url; self.updatedAt = updatedAt; self.author = author
    }
}

/// Check runs of the train PR's head.
public struct TrainCI: Equatable, Codable {
    public var done: Int
    public var total: Int
    public var failed: Int
    /// When the last check finished (only meaningful once every check has)
    public var finishedAt: Date?
    public init(done: Int, total: Int, failed: Int, finishedAt: Date? = nil) { self.done = done; self.total = total; self.failed = failed; self.finishedAt = finishedAt }
    public var isFailed: Bool { failed > 0 }
    public var isGreen: Bool { total > 0 && done == total && failed == 0 }
}

/// What GitHub said about one repo's train, before any interpretation.
public struct TrainData: Equatable, Codable {
    public var repo: String
    /// False when GitHub refused or does not know the repo: the row then says so instead of showing an error.
    public var readable = true
    /// `.github/merge-train.json` names branches that are not usable (see TrainConfig.isValid)
    public var configInvalid = false
    public var driver: String?
    public var train: TrainPRInfo?
    public var ci: TrainCI?
    /// Open PRs carrying the member label (without the train PR itself)
    public var passengers: [TrainPassenger] = []
    /// Open PRs carrying the failed label and no member label
    public var removed: [TrainPassenger] = []
    /// The deploy branch's newest commit, or (no deploy branch) when the latest train PR closed
    public var lastRelease: Date?
    public var releaseIsDeploy = false
    /// The newest comment starting with the train emoji, repo wide
    public var lastComment: Date?
    /// Authors seen on trains, kept to name the driver when no train PR is open
    public var commentAuthor: String?
    public var closedTrainAuthor: String?
    public var closedFetchedAt: Date?
    public var fetchedAt: Date

    public init(repo: String, fetchedAt: Date) { self.repo = repo; self.fetchedAt = fetchedAt }

    public var id: String { repo.lowercased() }
}

public enum TrainPhase: Equatable {
    case idle
    case waiting
    case ci(done: Int, total: Int)
    case failed
    case merging(landed: Int, total: Int)
    case deploying
    case released

    /// Stable names for state.json
    public var key: String {
        switch self {
        case .idle: return "idle"
        case .waiting: return "waiting"
        case .ci: return "ci"
        case .failed: return "failed"
        case .merging: return "merging"
        case .deploying: return "deploying"
        case .released: return "released"
        }
    }
}

public enum TrainLogic {
    /// How long after a release (with nobody waiting) the train still reads "just released"
    public static let releasedWindow: TimeInterval = 15 * 60

    /// Members already gone from the open list (merged), by the numbers recorded in the train PR.
    public static func landed(_ d: TrainData) -> Int {
        guard let t = d.train else { return 0 }
        let open = Set(d.passengers.map(\.number)).union(d.removed.map(\.number))
        return t.members.filter { !open.contains($0) }.count
    }

    public static func phase(_ d: TrainData, now: Date) -> TrainPhase {
        guard let t = d.train else {
            if !d.passengers.isEmpty { return .waiting }
            if let r = d.lastRelease, now.timeIntervalSince(r) < releasedWindow, now >= r { return .released }
            return .idle
        }
        guard let ci = d.ci, ci.total > 0 else { return .ci(done: 0, total: 0) }
        if ci.isFailed { return .failed }
        if !ci.isGreen { return .ci(done: ci.done, total: ci.total) }
        let landed = landed(d)
        return landed >= t.members.count && !t.members.isEmpty ? .deploying : .merging(landed: landed, total: t.members.count)
    }

    /// The latest sign of life: the train PR, the newest train comment, the last release, the last check finishing and the newest waiting PR.
    public static func lastActivity(_ d: TrainData) -> Date? {
        let candidates: [Date?] = [d.train?.updatedAt, d.lastComment, d.lastRelease, d.ci?.finishedAt, d.passengers.compactMap(\.updatedAt).max()]
        return candidates.compactMap { $0 }.max()
    }

    /// People wait and nothing has moved for `minutes`. A train PR whose CI is still running is never a stall: the integrator has nothing to do until it ends.
    /// A green train that does not merge, a red one nobody judges and PRs nobody boards all count.
    public static func isStalled(_ d: TrainData, now: Date, minutes: Int) -> Bool {
        guard d.readable, !d.passengers.isEmpty, let last = lastActivity(d) else { return false }
        if case .ci = phase(d, now: now) { return false }
        return now.timeIntervalSince(last) > TimeInterval(minutes * 60)
    }
}

// MARK: - rows

public struct TrainLine: Equatable, Identifiable {
    public var id: Int { number }
    public let number: Int
    public let title: String
    public let url: String
    /// Members only: already merged
    public let merged: Bool
    /// The PR author's login; nil when the data does not say
    public let author: String?
    /// Waiting and removed PRs: when GitHub last saw them change
    public var updatedAt: Date? = nil
}

/// One merge train repo on the panel.
public struct TrainStatusRow: Identifiable, Equatable {
    public let id: String
    public let repo: String
    public let name: String
    public let phase: TrainPhase
    public let driver: String?
    public let trainNumber: Int?
    public let trainTitle: String
    public let trainURL: String?
    public let waiting: [TrainLine]
    public let removed: [TrainLine]
    public let members: [TrainLine]
    public let lastRelease: Date?
    public let releaseIsDeploy: Bool
    public let lastActivity: Date?
    public let stalled: Bool
    public let unreadable: Bool
    /// The one status line of the row
    public let text: String
    public let tone: Tone
    /// What the stall notification says
    public var stallText: String { text }
    public var url: String { trainURL ?? "https://github.com/\(repo)/pulls" }
    public var releaseLabel: String { releaseIsDeploy ? L("Last release") : L("Last merge") }
    public var releaseText: String { lastRelease.map { TrainText.clock($0, now: nil) } ?? "" }
}

public enum TrainText {
    private static func formatter(_ pattern: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = pattern
        return f
    }

    /// "14:20" today, "12/3 14:20" on another day
    public static func clock(_ date: Date, now: Date?, calendar: Calendar = .current) -> String {
        let sameDay = now.map { calendar.isDate(date, inSameDayAs: $0) } ?? false
        return formatter(sameDay ? "HH:mm" : "M/d HH:mm").string(from: date)
    }

    /// "32 min ago", "3 hr ago": minutes below an hour, then hours
    public static func ago(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int(seconds / 60))
        return minutes < 60 ? LF("%d min ago", minutes) : LF("%d hr ago", minutes / 60)
    }

    public static func phaseText(_ phase: TrainPhase, number: Int?) -> String {
        let n = number.map(String.init) ?? ""
        switch phase {
        case .idle: return L("Idle")
        case .waiting: return L("Waiting to assemble")
        case .ci(let done, let total): return total == 0 ? LF("Train #%@ · starting CI", n) : LF("Train #%1$@ · CI %2$d/%3$d", n, done, total)
        case .failed: return LF("Train #%@ · CI failed", n)
        case .merging(let landed, let total): return total == 0 ? LF("Train #%@ · merging", n) : LF("Train #%1$@ · merging %2$d/%3$d", n, landed, total)
        case .deploying: return LF("Train #%@ · deploying", n)
        case .released: return L("Just released")
        }
    }

    public static func stalledText(activityAge: TimeInterval, driver: String?) -> String {
        var parts = [L("Integrator may have stopped"), LF("Last activity %@", ago(activityAge))]
        if let driver { parts.append(LF("Driver %@", driver)) }
        return Copy.status(parts)
    }
}

public enum TrainStatusBuilder {
    public static func rows(_ data: [TrainData], now: Date, prefs: Prefs) -> [TrainStatusRow] {
        data.sorted { $0.id < $1.id }.map { row($0, now: now, minutes: prefs.trainStallMinutes) }
    }

    static func row(_ d: TrainData, now: Date, minutes: Int) -> TrainStatusRow {
        let name = String(d.repo.split(separator: "/").last ?? Substring(d.repo))
        func lines(_ list: [TrainPassenger]) -> [TrainLine] { list.sorted { $0.number < $1.number }.map { TrainLine(number: $0.number, title: $0.title, url: $0.url, merged: false, author: $0.author, updatedAt: $0.updatedAt) } }
        guard d.readable else {
            return TrainStatusRow(id: d.id, repo: d.repo, name: name, phase: .idle, driver: nil, trainNumber: nil, trainTitle: "", trainURL: nil, waiting: [], removed: [], members: [],
                                  lastRelease: nil, releaseIsDeploy: false, lastActivity: nil, stalled: false, unreadable: true,
                                  text: d.configInvalid ? L("Invalid merge train settings in .github/merge-train.json") : L("Can't read this repo's merge train (no access)"), tone: .neutral)
        }
        let phase = TrainLogic.phase(d, now: now)
        let stalled = TrainLogic.isStalled(d, now: now, minutes: minutes)
        let last = TrainLogic.lastActivity(d)
        let open = Set(d.passengers.map(\.number)).union(d.removed.map(\.number))
        let titles = Dictionary((d.passengers + d.removed).map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
        let members = (d.train?.members ?? []).map { n in
            TrainLine(number: n, title: titles[n]?.title ?? "", url: titles[n]?.url ?? "https://github.com/\(d.repo)/pull/\(n)", merged: !open.contains(n), author: titles[n]?.author)
        }
        var text: String
        var tone: Tone = .neutral
        if stalled, let last {
            text = TrainText.stalledText(activityAge: now.timeIntervalSince(last), driver: d.driver)
            tone = .warn
        } else {
            var parts: [String] = []
            if d.train != nil, let driver = d.driver { parts.append(LF("%@ driving", driver)) }
            parts.append(TrainText.phaseText(phase, number: d.train?.number))
            if !d.passengers.isEmpty { parts.append(LF("%d waiting", d.passengers.count)) }
            if !d.removed.isEmpty { parts.append(LF("%d removed", d.removed.count)) }
            if let r = d.lastRelease { parts.append("\(d.releaseIsDeploy ? L("Last release") : L("Last merge")) \(TrainText.clock(r, now: now))") }
            text = Copy.status(parts)
            switch phase {
            case .failed: tone = .fail
            case .ci, .merging, .deploying: tone = .run
            default: tone = .neutral
            }
        }
        return TrainStatusRow(id: d.id, repo: d.repo, name: name, phase: phase, driver: d.driver, trainNumber: d.train?.number, trainTitle: d.train?.title ?? "",
                              trainURL: d.train?.url, waiting: lines(d.passengers), removed: lines(d.removed), members: members, lastRelease: d.lastRelease,
                              releaseIsDeploy: d.releaseIsDeploy, lastActivity: last, stalled: stalled, unreadable: false, text: text, tone: tone)
    }
}
