// The UI vocabulary in one place (see docs/ui-copy.md): one concept, one word. Every string goes through L() so it follows the system language.
import Foundation

public enum Copy {
    // Section titles
    public static var sectionCI: String { L("CI checks") }
    public static var sectionTrain: String { L("Merge train") }
    public static var sectionRunner: String { L("Runners") }

    // CI status words
    public static var queued: String { L("Queued") }
    public static var running: String { L("Running") }
    public static var passed: String { L("Passed") }
    public static var failed: String { L("Failed") }
    public static var cancelled: String { L("Cancelled") }

    // Merge train states
    public static var trainRemoved: String { L("Removed") }
    public static var trainBoarded: String { L("Boarded") }

    /// "status · detail": empty parts are dropped.
    public static func status(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// "Related sessions: A, B, 1 more"; more than two names collapse into a count.
    public static func related(_ names: [String]) -> String {
        var seen = Set<String>()
        let unique = names.filter { seen.insert($0).inserted }   // NSOrderedSet does not de-duplicate Swift strings on Linux
        guard !unique.isEmpty else { return "" }
        let shown = unique.count > 2 ? Array(unique.prefix(2)) + [LF("%d more", unique.count - 2)] : unique
        return LF("Related sessions: %@", shown.localizedList())
    }

    public static var calmDetail: String { L("No CI in progress.") }
}

extension CheckStatus {
    public static var allLabels: [String] { [CheckStatus.pass, .fail, .run, .queue, .cancelled].map(\.label) }
    public var label: String {
        switch self {
        case .pass: return Copy.passed
        case .fail: return Copy.failed
        case .run: return Copy.running
        case .queue: return Copy.queued
        case .cancelled: return Copy.cancelled
        }
    }
}
