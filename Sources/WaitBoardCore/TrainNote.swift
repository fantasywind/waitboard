// One-line summaries of merge train comments (see plugins/merge-train/skills/adopt-merge-train/kit/train.mjs for the wording).
// Two generations of wording are understood: the English one the kit emits since 0.2.0, and the Chinese one older integrators still post.
// The summaries are shown in the system language.
import Foundation

public enum TrainNote {
    private static let englishDropPrefix = "Merge train removed this PR"

    /// Whether the comment says the PR was taken off the train (either wording).
    public static func isRemoval(_ note: String) -> Bool {
        note.contains("移出") || note.lowercased().contains("removed this pr")
    }

    /// "🚂 Boarded merge train #120 (url). ..." (or the older Chinese-language wording) -> "Train #120"; other wording falls back to its first sentence without emoji.
    public static func boardedText(_ note: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "^\\s*🚂\\s*(?:Boarded merge train|搭上列車)\\s*#(\\d+)"),
              let m = re.firstMatch(in: note, range: NSRange(note.startIndex..., in: note)),
              let n = Range(m.range(at: 1), in: note) else {
            // Older Chinese-language integrators posted the boarding note with only the train PR URL.
            if let url = try? NSRegularExpression(pattern: "/pull/(\\d+)"),
               let u = url.firstMatch(in: note, range: NSRange(note.startIndex..., in: note)),
               let n = Range(u.range(at: 1), in: note) { return LF("Train #%@", String(note[n])) }
            return firstSentence(stripEmoji(note))
        }
        return LF("Train #%@", String(note[n]))
    }

    /// Why a PR left the train, in one short line: "Conflicts with #130 #131", "Train #121: test failed".
    /// Anything it does not recognise falls back to the comment's first sentence without emoji.
    public static func dropReason(_ body: String) -> String {
        let first = stripEmoji(body.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")
        var reason = first
        let separators = CharacterSet(charactersIn: "：: ")
        if reason.hasPrefix(englishDropPrefix) {
            reason = String(reason.dropFirst(englishDropPrefix.count)).trimmingCharacters(in: separators)
        } else if let marker = reason.range(of: "移出"), reason.distance(from: reason.startIndex, to: marker.lowerBound) <= 12 {
            // Older Chinese-language integrators open with a removal phrase that ends in this keyword.
            reason = String(reason[marker.upperBound...]).trimmingCharacters(in: separators)
        }
        if let conflict = conflictText(reason) { return conflict }
        if let failure = trainFailureText(reason) { return failure }
        if let base = baseText(reason) { return base }
        return firstSentence(reason.isEmpty ? first : reason)
    }

    public enum RemovalKind: String, Equatable { case ciFailed = "ci-failed", conflict, headChanged = "head-changed", baseChanged = "base-changed", other }

    /// Why a PR left the train as one of a fixed set of kinds (plus the failed check's name for `ciFailed`). The comment's own words are never passed on.
    public struct Removal: Equatable {
        public var kind: RemovalKind
        public var check: String
        public init(kind: RemovalKind = .other, check: String = "") { self.kind = kind; self.check = check }
    }

    public static func classify(_ body: String) -> Removal {
        let first = stripEmoji(body.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")
        var reason = first
        let separators = CharacterSet(charactersIn: "：: ")
        if reason.hasPrefix(englishDropPrefix) { reason = String(reason.dropFirst(englishDropPrefix.count)).trimmingCharacters(in: separators) }
        else if let marker = reason.range(of: "移出"), reason.distance(from: reason.startIndex, to: marker.lowerBound) <= 12 { reason = String(reason[marker.upperBound...]).trimmingCharacters(in: separators) }
        if conflictText(reason) != nil { return Removal(kind: .conflict) }
        if let re = try? NSRegularExpression(pattern: "^Train\\s*#\\d+ CI failed\\s*\\(([^)]+)\\)", options: .caseInsensitive),
           let m = re.firstMatch(in: reason, range: NSRange(reason.startIndex..., in: reason)), let r = Range(m.range(at: 1), in: reason) {
            return Removal(kind: .ciFailed, check: String(reason[r]))
        }
        if let re = try? NSRegularExpression(pattern: "(?:合併)?列車\\s*#\\d+\\s*的\\s*(.+?)\\s*失敗"),
           let m = re.firstMatch(in: reason, range: NSRange(reason.startIndex..., in: reason)), let r = Range(m.range(at: 1), in: reason) {
            return Removal(kind: .ciFailed, check: String(reason[r]))
        }
        if baseText(reason) != nil { return Removal(kind: .baseChanged) }
        let lower = reason.lowercased()
        if lower.hasPrefix("head") || lower.contains("head changed") || lower.contains("new commit") || lower.contains("head sha") { return Removal(kind: .headChanged) }
        return Removal()
    }

    /// Older Chinese-language integrators: a conflict keyword preceded by the PR numbers -> "Conflicts with #130 #131"
    static func conflictText(_ reason: String) -> String? {
        if let english = englishConflictText(reason) { return english }
        guard let end = reason.range(of: "衝突") else { return nil }
        let numbers = prNumbers(String(reason[..<end.lowerBound]))
        guard !numbers.isEmpty else { return nil }
        return conflictLine(numbers)
    }

    private static func conflictLine(_ numbers: [Int]) -> String {
        LF("Conflicts with %@", numbers.map { "#\($0)" }.joined(separator: " "))
    }

    /// "Conflicts with main or train members (#130 #131):" -> "Conflicts with #130 #131"; "(none)" -> "Conflicts with main"
    static func englishConflictText(_ reason: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "^Conflicts with (\\S+) or train members \\(([^)]*)\\)", options: .caseInsensitive),
              let m = re.firstMatch(in: reason, range: NSRange(reason.startIndex..., in: reason)),
              let base = Range(m.range(at: 1), in: reason), let members = Range(m.range(at: 2), in: reason) else { return nil }
        let numbers = prNumbers(String(reason[members]))
        return numbers.isEmpty ? LF("Conflicts with %@", String(reason[base])) : conflictLine(numbers)
    }

    /// "Base is `develop`, not `main` (...)" -> "Base is not main"
    static func baseText(_ reason: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "^Base is `?[^`,]+`?,\\s*not `?([^`\\s(]+)`?", options: .caseInsensitive),
              let m = re.firstMatch(in: reason, range: NSRange(reason.startIndex..., in: reason)),
              let want = Range(m.range(at: 1), in: reason) else { return nil }
        return LF("Base is not %@", String(reason[want]))
    }

    /// Older Chinese-language integrators: train number and check name before a failure keyword -> "Train #121: test failed"
    static func trainFailureText(_ reason: String) -> String? {
        if let re = try? NSRegularExpression(pattern: "^Train\\s*#(\\d+) CI failed\\s*\\(([^)]+)\\)", options: .caseInsensitive),
           let m = re.firstMatch(in: reason, range: NSRange(reason.startIndex..., in: reason)),
           let n = Range(m.range(at: 1), in: reason), let what = Range(m.range(at: 2), in: reason) {
            return LF("Train #%1$@: %2$@ failed", String(reason[n]), String(reason[what]))
        }
        guard let re = try? NSRegularExpression(pattern: "(?:合併)?列車\\s*#(\\d+)\\s*的\\s*(.+?)\\s*失敗"),
              let m = re.firstMatch(in: reason, range: NSRange(reason.startIndex..., in: reason)),
              let n = Range(m.range(at: 1), in: reason), let what = Range(m.range(at: 2), in: reason) else { return nil }
        return LF("Train #%1$@: %2$@ failed", String(reason[n]), String(reason[what]))
    }

    static func prNumbers(_ text: String) -> [Int] {
        guard let re = try? NSRegularExpression(pattern: "#(\\d+)") else { return [] }
        let found = re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            Range(m.range(at: 1), in: text).flatMap { Int(text[$0]) }
        }
        return found.reduce(into: [Int]()) { if !$0.contains($1) { $0.append($1) } }
    }

    static func firstSentence(_ text: String) -> String {
        let stops = text.indices.first { i in
            let c = text[i]
            if "。：:".contains(c) { return true }
            guard c == "." else { return false }
            let next = text.index(after: i)
            return next == text.endIndex || text[next].isWhitespace
        }
        return String(text[..<(stops ?? text.endIndex)]).trimmingCharacters(in: .whitespaces)
    }

    static func stripEmoji(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { !($0.properties.isEmojiPresentation || $0.value == 0xFE0F || $0.value >= 0x1F000) }
        return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
    }
}
