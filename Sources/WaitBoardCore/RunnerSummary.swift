// How runner groups are written: one capacity bar per architecture for each organization, and a queue badge only past the threshold.
import Foundation

/// The one place that decides which architecture a label or stored name means.
public enum RunnerArch {
    public static let x64 = "x64", arm64 = "ARM64", other = "Other"

    /// "Linux x64", "linux-x64", "X64", "amd64", "x86_64" -> "x64"; "ARM64", "arm64", "aarch64" -> "ARM64"; anything else -> "Other".
    public static func normalize(_ name: String) -> String {
        let lower = name.lowercased()
        let tokens = lower.split { !($0.isLetter || $0.isNumber) }.map(String.init)
        if tokens.contains(where: { ["arm64", "aarch64"].contains($0) }) { return arm64 }
        if tokens.contains(where: { ["x64", "amd64"].contains($0) }) || lower.contains("x86-64") || lower.contains("x86_64") { return x64 }
        return other
    }

    /// The architecture a runner's labels announce (first label that names one), else "Other".
    public static func of(labels: [String]) -> String {
        labels.map(normalize).first { $0 != other } ?? other
    }

    /// "org|arch" keys with the arch part normalized and duplicates dropped, so names saved from an older version still match.
    public static func normalizeKeys(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        return keys.map { key -> String in
            guard let bar = key.lastIndex(of: "|") else { return key }
            return key[..<bar] + "|" + normalize(String(key[key.index(after: bar)...]))
        }.filter { seen.insert($0).inserted }
    }
}

public enum RunnerSummary {
    /// Architectures of one organization side by side: x64 first, then ARM64, then the rest by name.
    public static func sorted(_ groups: [RunnerGroupRow]) -> [RunnerGroupRow] {
        groups.sorted { (archOrder($0.arch), $0.arch) < (archOrder($1.arch), $1.arch) }
    }

    public static func archOrder(_ arch: String) -> Int {
        switch RunnerArch.normalize(arch) { case RunnerArch.x64: return 0; case RunnerArch.arm64: return 1; default: return 2 }
    }

    /// "x64 2/2 busy" or "ARM64 0/2"
    public static func archText(busy: Int, total: Int, arch: String) -> String {
        busy > 0 ? LF("%@ %d/%d busy", L(arch), busy, total) : "\(L(arch)) \(busy)/\(total)"
    }

    /// "3 queued · oldest 19 min"
    public static func queueText(count: Int, oldest: TimeInterval) -> String { LF("%d queued · oldest %@", count, Fmt.duration(oldest)) }

    /// Jobs queued for an organization; the same job is not counted again for every architecture that could take it.
    public static func queuedCount(_ members: [RunnerGroupRow]) -> Int {
        let ids = members.reduce(into: Set<Int>()) { $0.formUnion($1.queuedJobIDs) }
        return ids.isEmpty ? members.reduce(0) { max($0, $1.queued) } : ids.count
    }

    /// A queue that has waited this long is worth a look (orange on the panel).
    public static let queueAttention: TimeInterval = 10 * 60

    /// "Queued 3": shown next to the organization name only when its oldest queued job has waited past `queueAttention`.
    public static func queueBadge(_ members: [RunnerGroupRow]) -> String? {
        let queued = queuedCount(members)
        guard queued > 0, (members.map(\.oldestWait).max() ?? 0) > queueAttention else { return nil }
        return "\(Copy.queued) \(queued)"
    }

    /// "x64 2/2 busy · ARM64 0/2 · 11 queued · oldest 19 min" for all architectures of an organization (pop-up subtitle).
    public static func orgText(_ members: [RunnerGroupRow]) -> String {
        let readable = sorted(members.filter { $0.total > 0 })
        var parts = readable.map { archText(busy: $0.busy, total: $0.total, arch: $0.arch) }
        let queued = queuedCount(members)
        let oldest = members.map(\.oldestWait).max() ?? 0
        if queued > 0 { parts.append(queueText(count: queued, oldest: oldest)) }
        if readable.isEmpty && queued > 0 { parts.append(L("runners unreadable")) }
        return parts.joined(separator: " · ")
    }
}
