// User preferences (persisted by the app as JSON in UserDefaults).
import Foundation

public enum CIScope: String, Codable, CaseIterable { case all, marked }

public struct Prefs: Codable, Equatable {
    public var extraRepos: [String] = []
    public var removedRepos: [String] = []
    /// Repos added by hand to the merge train list; repos with `.github/merge-train.json` are found on their own
    public var trainRepos: [TrainConfig] = []
    public var runnerQueueMinutes = 30
    /// Scope of the "CI passed" notifications (failures are governed by `notifyCIFailed` only)
    public var ciScope: CIScope = .all
    public var notifyCIFailed = true
    public var notifyCIDone = true
    public var notifyRunnerQueue = true
    /// A merge train with people waiting and no activity for `trainStallMinutes`
    public var notifyTrainStall = true
    public var trainStallMinutes = 20
    public var quietStartMinute: Int? = nil   // minutes after midnight; only failures get through
    public var quietEndMinute: Int? = nil
    public var activePollSeconds = 15
    public var idlePollSeconds = 60
    public var historyDays = 30
    public var markedTargets: [String] = []
    public var mutedUntil: Date? = nil
    /// Organizations whose runners are neither fetched nor shown
    public var hiddenRunnerOrgs: [String] = []
    /// "org|arch" runner groups that are fetched but not shown
    public var hiddenRunnerArchs: [String] = []

    public init() {}

    /// Whether the "org|arch" group is hidden; stored names are compared by architecture, so "Linux x64" and "x64" are the same group.
    public func isRunnerArchHidden(org: String, arch: String) -> Bool {
        RunnerArch.normalizeKeys(hiddenRunnerArchs).contains("\(org)|\(RunnerArch.normalize(arch))")
    }

    /// Show or hide an architecture group, replacing any stored spelling of it.
    public mutating func setRunnerArch(org: String, arch: String, shown: Bool) {
        let key = "\(org)|\(RunnerArch.normalize(arch))"
        hiddenRunnerArchs = RunnerArch.normalizeKeys(hiddenRunnerArchs).filter { $0 != key }
        if !shown { hiddenRunnerArchs.append(key) }
    }

    /// Decode stored preferences, filling keys added after they were saved with today's defaults. Keys that no longer
    /// exist (the waiting-for-you settings) are ignored.
    public static func decodeTolerant(_ data: Data) -> Prefs {
        guard let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let defaultsData = try? JSONEncoder().encode(Prefs()),
              let defaults = (try? JSONSerialization.jsonObject(with: defaultsData)) as? [String: Any],
              let merged = try? JSONSerialization.data(withJSONObject: defaults.merging(stored) { _, s in s }) else { return Prefs() }
        var prefs = (try? JSONDecoder().decode(Prefs.self, from: merged)) ?? Prefs()
        prefs.hiddenRunnerArchs = RunnerArch.normalizeKeys(prefs.hiddenRunnerArchs)
        return prefs
    }

    public func isMuted(_ now: Date) -> Bool { mutedUntil.map { $0 > now } ?? false }

    /// `timeZone`: the zone of the device the hours belong to (the relay holder judges for each device, and an agent itself runs in UTC).
    public func inQuietHours(_ now: Date, calendar: Calendar = .current, timeZone: TimeZone? = nil) -> Bool {
        guard let s = quietStartMinute, let e = quietEndMinute, s != e else { return false }
        var calendar = calendar
        if let timeZone { calendar.timeZone = timeZone }
        let c = calendar.dateComponents([.hour, .minute], from: now)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return s < e ? (m >= s && m < e) : (m >= s || m < e)
    }
}
