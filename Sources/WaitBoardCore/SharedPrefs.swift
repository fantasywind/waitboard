// The preferences every owner device shares through the relay (relay DESIGN 8.5, type 6), with the checks a value read from the relay has to pass.
// The TypeScript engine (`packages/engine/src/prefs.ts`) carries the same fields, limits and rules; `shared-prefs-cases.json` is read by both.
import Foundation

/// Any JSON value, so that a body can be checked field by field without trusting its shape (a `Bool` is not a number, a fraction is not an integer).
public indirect enum RawJSON: Codable, Equatable {
    case null, bool(Bool), int(Int64), double(Double), string(String), array([RawJSON]), object([String: RawJSON])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([RawJSON].self) { self = .array(v) }
        else { self = .object(try c.decode([String: RawJSON].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

public struct SharedPrefs: Codable, Equatable {
    public var extraRepos: [String] = []
    public var removedRepos: [String] = []
    public var trainRepos: [TrainConfig] = []
    public var runnerQueueMinutes = 30
    public var trainStallMinutes = 20
    public var activePollSeconds = 15
    public var idlePollSeconds = 60
    public var historyDays = 30
    public var markedTargets: [String] = []
    public var hiddenRunnerOrgs: [String] = []
    public var hiddenRunnerArchs: [String] = []
    public var notifyOn: NotifyOn = .activeDevice
    public var ownerLogin: String?

    public init() {}

    /// The shared part of a device's own preferences.
    public init(_ p: Prefs, notifyOn: NotifyOn = .activeDevice, ownerLogin: String? = nil) {
        extraRepos = p.extraRepos; removedRepos = p.removedRepos; trainRepos = p.trainRepos
        runnerQueueMinutes = p.runnerQueueMinutes; trainStallMinutes = p.trainStallMinutes
        activePollSeconds = p.activePollSeconds; idlePollSeconds = p.idlePollSeconds; historyDays = p.historyDays
        markedTargets = p.markedTargets; hiddenRunnerOrgs = p.hiddenRunnerOrgs; hiddenRunnerArchs = p.hiddenRunnerArchs
        self.notifyOn = notifyOn; self.ownerLogin = ownerLogin
    }

    /// Put the shared fields into a device's preferences; the fields that stay on the device are left alone.
    public func apply(to p: inout Prefs) {
        p.extraRepos = extraRepos; p.removedRepos = removedRepos; p.trainRepos = trainRepos
        p.runnerQueueMinutes = runnerQueueMinutes; p.trainStallMinutes = trainStallMinutes
        p.activePollSeconds = activePollSeconds; p.idlePollSeconds = idlePollSeconds; p.historyDays = historyDays
        p.markedTargets = markedTargets; p.hiddenRunnerOrgs = hiddenRunnerOrgs; p.hiddenRunnerArchs = hiddenRunnerArchs
    }

    /// Put only the given shared fields into a device's preferences (what another device changed), so a field the user is changing right now is not set back.
    public func apply(to p: inout Prefs, fields: Set<Field>) {
        SharedPrefs(p).overlaying(self, fields: fields).apply(to: &p)
    }

    public enum Field: String, CaseIterable {
        case extraRepos, removedRepos, trainRepos, runnerQueueMinutes, trainStallMinutes, activePollSeconds, idlePollSeconds, historyDays,
             markedTargets, hiddenRunnerOrgs, hiddenRunnerArchs, notifyOn, ownerLogin
    }

    /// The fields in which the two differ. The lists that are sets by meaning (`removedRepos`, `markedTargets`, `hiddenRunnerOrgs`, `hiddenRunnerArchs`) are compared without
    /// their order, so two devices that keep them in another order never see a change that is not one.
    public func changedFields(from other: SharedPrefs) -> Set<Field> {
        var out = Set<Field>()
        if extraRepos != other.extraRepos { out.insert(.extraRepos) }
        if Set(removedRepos) != Set(other.removedRepos) { out.insert(.removedRepos) }
        if trainRepos != other.trainRepos { out.insert(.trainRepos) }
        if runnerQueueMinutes != other.runnerQueueMinutes { out.insert(.runnerQueueMinutes) }
        if trainStallMinutes != other.trainStallMinutes { out.insert(.trainStallMinutes) }
        if activePollSeconds != other.activePollSeconds { out.insert(.activePollSeconds) }
        if idlePollSeconds != other.idlePollSeconds { out.insert(.idlePollSeconds) }
        if historyDays != other.historyDays { out.insert(.historyDays) }
        if Set(markedTargets) != Set(other.markedTargets) { out.insert(.markedTargets) }
        if Set(hiddenRunnerOrgs) != Set(other.hiddenRunnerOrgs) { out.insert(.hiddenRunnerOrgs) }
        if Set(hiddenRunnerArchs) != Set(other.hiddenRunnerArchs) { out.insert(.hiddenRunnerArchs) }
        if notifyOn != other.notifyOn { out.insert(.notifyOn) }
        if ownerLogin != other.ownerLogin { out.insert(.ownerLogin) }
        return out
    }

    /// `self` with the given fields taken from `source`: two devices that changed different fields do not overwrite each other.
    public func overlaying(_ source: SharedPrefs, fields: Set<Field>) -> SharedPrefs {
        var out = self
        for f in fields {
            switch f {
            case .extraRepos: out.extraRepos = source.extraRepos
            case .removedRepos: out.removedRepos = source.removedRepos
            case .trainRepos: out.trainRepos = source.trainRepos
            case .runnerQueueMinutes: out.runnerQueueMinutes = source.runnerQueueMinutes
            case .trainStallMinutes: out.trainStallMinutes = source.trainStallMinutes
            case .activePollSeconds: out.activePollSeconds = source.activePollSeconds
            case .idlePollSeconds: out.idlePollSeconds = source.idlePollSeconds
            case .historyDays: out.historyDays = source.historyDays
            case .markedTargets: out.markedTargets = source.markedTargets
            case .hiddenRunnerOrgs: out.hiddenRunnerOrgs = source.hiddenRunnerOrgs
            case .hiddenRunnerArchs: out.hiddenRunnerArchs = source.hiddenRunnerArchs
            case .notifyOn: out.notifyOn = source.notifyOn
            case .ownerLogin: out.ownerLogin = source.ownerLogin
            }
        }
        return out
    }

    // MARK: what may be read from the relay

    /// A value outside these limits is dropped and the device keeps what it has (a poll interval of one second would burn the GitHub quota).
    public enum Limits {
        public static let repos = 500, trainRepos = 50, markedTargets = 500, runnerOrgs = 100, runnerArchs = 200, text = 200, targetText = 300
        public static let minutes = 1...1440, activePollSeconds = 10...3600, idlePollSeconds = 30...3600, historyDays = 1...365
    }

    /// Apply what another device sealed on top of `base`, one field at a time. A field that is missing or fails its check keeps the value in `base`; a body that is
    /// not an object changes nothing. A cleared `ownerLogin` does not travel (the wire has no way to say it).
    public static func sanitized(_ raw: RawJSON, onto base: SharedPrefs) -> SharedPrefs {
        guard case .object(let o) = raw else { return base }
        var out = base
        if let v = list(o["extraRepos"], max: Limits.repos, isRepoSlug) { out.extraRepos = v }
        if let v = list(o["removedRepos"], max: Limits.repos, isRepoSlug) { out.removedRepos = v }
        if let v = trains(o["trainRepos"]) { out.trainRepos = v }
        if let v = int(o["runnerQueueMinutes"], Limits.minutes) { out.runnerQueueMinutes = v }
        if let v = int(o["trainStallMinutes"], Limits.minutes) { out.trainStallMinutes = v }
        if let v = int(o["activePollSeconds"], Limits.activePollSeconds) { out.activePollSeconds = v }
        if let v = int(o["idlePollSeconds"], Limits.idlePollSeconds) { out.idlePollSeconds = v }
        if let v = int(o["historyDays"], Limits.historyDays) { out.historyDays = v }
        if let v = list(o["markedTargets"], max: Limits.markedTargets, isTargetKey) { out.markedTargets = v }
        if let v = list(o["hiddenRunnerOrgs"], max: Limits.runnerOrgs, { isSlugPart($0) && $0 != "." && $0 != ".." }) { out.hiddenRunnerOrgs = v }
        if let v = list(o["hiddenRunnerArchs"], max: Limits.runnerArchs, { $0.utf16.count <= Limits.text && noControl($0) && $0.contains("|") }) { out.hiddenRunnerArchs = v }
        if case .string(let s)? = o["notifyOn"], let v = NotifyOn(rawValue: s) { out.notifyOn = v }
        if case .string(let s)? = o["ownerLogin"], isLogin(s) { out.ownerLogin = s }
        return out
    }

    private static func int(_ v: RawJSON?, _ range: ClosedRange<Int>) -> Int? {
        guard case .int(let n)? = v, n >= Int64(range.lowerBound), n <= Int64(range.upperBound) else { return nil }
        return Int(n)
    }

    private static func list(_ v: RawJSON?, max: Int, _ ok: (String) -> Bool) -> [String]? {
        guard case .array(let items)? = v, items.count <= max else { return nil }
        var out: [String] = []
        for item in items {
            guard case .string(let s) = item, ok(s) else { return nil }
            out.append(s)
        }
        return out
    }

    private static func text(_ v: RawJSON?) -> String? {
        guard case .string(let s)? = v, s.utf16.count <= Limits.text, noControl(s) else { return nil }
        return s
    }

    private static func trains(_ v: RawJSON?) -> [TrainConfig]? {
        guard case .array(let items)? = v, items.count <= Limits.trainRepos else { return nil }
        var out: [TrainConfig] = []
        for item in items {
            guard case .object(let o) = item, case .string(let repo)? = o["repo"], isRepoSlug(repo),
                  let member = text(o["memberLabel"]), let failed = text(o["failedLabel"]), let prefix = text(o["trainTitlePrefix"]),
                  let base = text(o["base"]), let branchPrefix = text(o["trainBranchPrefix"]) else { return nil }
            var deploy: String?
            if let d = o["deployBranch"] { guard let t = text(d) else { return nil }; deploy = t }
            let config = TrainConfig(repo: repo, memberLabel: member, failedLabel: failed, trainTitlePrefix: prefix, base: base, trainBranchPrefix: branchPrefix, deployBranch: deploy)
            guard config.isValid else { return nil }      // the branch names reach request paths: the same check as for a config file of a repo
            out.append(config)
        }
        return out
    }

    private static func isSlugPart(_ s: String) -> Bool {
        guard (1...100).contains(s.utf8.count) else { return false }
        return s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x61 && $0 <= 0x7a) || $0 == 0x5f || $0 == 0x2e || $0 == 0x2d }
    }

    /// `owner/name`; a dot segment is not a name (it would walk out of the path the request is built from).
    static func isRepoSlug(_ s: String) -> Bool {
        let parts = s.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 2 && parts.allSatisfy { isSlugPart($0) && $0 != "." && $0 != ".." }
    }

    /// `owner/name#12` or `owner/name@branch`.
    static func isTargetKey(_ s: String) -> Bool {
        guard s.utf16.count <= Limits.targetText, let i = s.firstIndex(where: { $0 == "#" || $0 == "@" }) else { return false }
        let rest = s[s.index(after: i)...]
        return isRepoSlug(String(s[..<i])) && !rest.isEmpty && noControl(String(rest))
    }

    private static func isLogin(_ s: String) -> Bool {
        (1...39).contains(s.utf8.count) && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x61 && $0 <= 0x7a) || $0 == 0x2d }
    }

    private static func noControl(_ s: String) -> Bool { s.unicodeScalars.allSatisfy { $0.value > 0x1f && $0.value != 0x7f } }
}
