// The end of a job log, fit to read and to pass on: no colour codes, no timestamps, and nothing that looks like a secret.
// GitHub masks the secrets it knows about; this is a second net for the ones it does not.
import Foundation

public enum LogExcerpt {
    public static let maxLineLength = 500
    static let redacted = "[redacted]"

    private static func rule(_ pattern: String, _ template: String = "[redacted]") -> (NSRegularExpression, String) {
        (try! NSRegularExpression(pattern: pattern), template)
    }

    private static let escapes = rule("\u{1B}\\[[0-?]*[ -/]*[@-~]|\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)|\u{1B}.|[\\x00-\\x08\\x0B-\\x1F\\x7F]", "")
    private static let timestamp = rule("^\u{FEFF}?\\d{4}-\\d\\d-\\d\\dT\\d\\d:\\d\\d:\\d\\d(?:\\.\\d+)?Z ?", "")

    private static let secrets: [(NSRegularExpression, String)] = [
        // whatever follows an `Authorization` header is a credential, however short or plain it looks: up to the closing quote or the end of the line
        rule(#"(?i)(authorization\\?["']?\s*(?:=>|:|=)\s*\\?["']?(?:(?:bearer|basic|token)[ \t]+)?)(?!(?:(?:bearer|basic|token)[ \t]+)?(?:\*\*\*|\[redacted\]))[^\s"'\\][^"'\\\r\n]*"#, "$1[redacted]"),
        rule("gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{20,}"),
        rule("\\b(?:AKIA|ASIA)[0-9A-Z]{16}\\b"),
        rule("AIza[0-9A-Za-z_-]{30,}|ya29\\.[0-9A-Za-z_-]{20,}"),
        rule("xox[abeprs]-[0-9A-Za-z-]{10,}"),
        rule("\\bsk-[A-Za-z0-9_-]{20,}|\\b(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{16,}|\\bnpm_[A-Za-z0-9]{30,}|\\bglpat-[A-Za-z0-9_-]{16,}"),
        rule("eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}"),
        rule("(?i)\\b(bearer|basic|token)\\s+(?=[A-Za-z._~+/=-]*[0-9])[A-Za-z0-9._~+/=-]{12,}", "$1 [redacted]"),
        rule("([A-Za-z][A-Za-z0-9+.-]*://)[^/\\s:@]*:[^/\\s@]+@", "$1[redacted]@"),
        rule("(?i)([?&](?:sig|signature|token|x-amz-signature|x-amz-credential|x-amz-security-token|x-goog-signature)=)[^&\\s\"']+", "$1[redacted]"),
        rule("(?i)(--(?:password|token|secret|api-?key)[ =])\\S+", "$1[redacted]"),
        rule("(?i)([A-Za-z0-9_.-]*(?:token|secret|passwd|password|api[_-]?key|access[_-]?key|private[_-]?key|(?:secret|signing|encryption|master|deploy|ssh|gpg)[_-]?key|credential|authorization)[A-Za-z0-9_.-]*[\"']?\\s*(?:=|:)\\s*[\"']?)(?!\\*\\*\\*|\\[redacted\\]|(?:bearer|basic|token) )[^\\s\"',;]{4,}", "$1[redacted]"),
    ]

    private static func apply(_ r: (NSRegularExpression, String), _ s: String) -> String {
        r.0.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: r.1)
    }

    /// One line of outside text, cleaned and redacted.
    public static func line(_ raw: String) -> String {
        let plain = apply(timestamp, apply(escapes, raw))
        return String(secrets.reduce(String(plain.prefix(4 * maxLineLength))) { apply($1, $0) }.prefix(maxLineLength))
    }

    /// The last `limit` lines up to the last error GitHub marked (the lines after it are the job cleaning up), or the last lines of the log.
    public static func tail(_ log: String, limit: Int) -> [String] {
        // "\r\n" is one Character: split on scalars
        var lines = log.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String(String.UnicodeScalarView($0)) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        let end = lines.lastIndex { $0.contains("##[error]") }.map { min(lines.count, $0 + 3) } ?? lines.count
        let start = max(0, end - limit)
        // a private key block is many lines, none of which looks like a secret by itself; it may have begun before the window
        var inKey = false
        var out: [String] = []
        for i in 0..<end {
            let l = lines[i]
            if l.contains("-----BEGIN") && l.contains("PRIVATE KEY") { inKey = !l.contains("-----END"); if i >= start { out.append(redacted) } }
            else if inKey { if l.contains("-----END") { inKey = false }; if i >= start { out.append(redacted) } }
            else if i >= start { out.append(line(l)) }
        }
        return out
    }
}
