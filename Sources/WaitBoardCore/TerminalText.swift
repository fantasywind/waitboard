// Text from outside (GitHub, a relay) on its way to a terminal: it must not move the cursor, rewrite the screen or start a new line.
// `--json` output does not go through here: JSON escaping keeps it safe and the content stays as it is.
import Foundation

public enum TerminalText {
    private static func pattern(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }

    /// CSI, OSC, the other string sequences and two-byte escapes, in their 7-bit (ESC) and 8-bit (C1) forms. A string sequence
    /// that never ends loses its introducer only, so the text after it is still shown.
    private static let sequences = pattern("(?:\\x1B\\[|\\x9B)[0-?]*[ -/]*[@-~]|(?:\\x1B[\\]PX^_]|[\\x90\\x98\\x9D\\x9E\\x9F])[^\\x07\\x1B\\x9C\\n]*(?:\\x07|\\x1B\\\\|\\x9C)|\\x1B[ -/]*[0-~]")
    private static let breaks = pattern("\\r\\n|[\\t\\n\\x0B\\x0C\\r\\x85\\x{2028}\\x{2029}]")
    private static let controls = pattern("[\\x00-\\x1F\\x7F-\\x9F]")

    /// One line without escape sequences or control characters; line breaks and tabs become spaces.
    public static func clean(_ s: String) -> String {
        [(sequences, ""), (breaks, " "), (controls, "")].reduce(s) { text, rule in
            rule.0.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: rule.1)
        }
    }
}
