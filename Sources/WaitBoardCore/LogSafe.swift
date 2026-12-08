// What may go into a log line when the text came from outside (a relay, a device it listed, a URL in a view): one shared rule, so a newline, a control
// character or an escape sequence in a relay-controlled string cannot forge a line or hide one.
import Foundation

public enum LogSafe {
    public static let maxLength = 100

    /// Only `[A-Za-z0-9._:-]` survive, everything else (newlines, control characters, spaces, decoded `%0a`) becomes `?`; at most `maxLength` characters.
    public static func clean(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return "" }
        return String(String.UnicodeScalarView(s.unicodeScalars.prefix(maxLength).map { u in
            (u.isASCII && (CharacterSet.alphanumerics.contains(u) || u == "." || u == "_" || u == ":" || u == "-")) ? u : "?"
        }))
    }
}
