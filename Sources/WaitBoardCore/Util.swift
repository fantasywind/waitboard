// Small shared helpers: time formatting, ISO dates, median.
import Foundation

public let homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path

public enum Fmt {
    /// How long ago / how long it has been: "8 sec", "35 min" (under an hour), "5 hr" (floored, up to 48 hours), "3 d".
    public static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        if s < 60 { return LF("%d sec", s) }
        let m = s / 60
        if m < 60 { return LF("%d min", m) }
        let h = m / 60
        return h < 48 ? LF("%d hr", h) : LF("%d d", h / 24)
    }

    /// Whole minutes, always approximate: "about 18 min", "about 2 hr".
    public static func estimate(_ seconds: TimeInterval) -> String { LF("about %@", approx(seconds)) }

    /// The estimate without its "about": "18 min", "2 hr".
    public static func approx(_ seconds: TimeInterval) -> String {
        let m = max(1, Int((seconds / 60).rounded()))
        return m < 60 ? LF("%d min", m) : LF("%d hr", m / 60)
    }

    /// "1 min 20 sec", "3 min 08 sec", "45 sec"
    public static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return LF("%d sec", s) }
        return LF("%d min %02d sec", s / 60, s % 60)
    }

    public static func ago(_ seconds: TimeInterval) -> String {
        seconds < 5 ? L("just now") : LF("%@ ago", duration(seconds))
    }
}

extension Date {
    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()

    public static func parseISO(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        return isoFrac.date(from: s) ?? isoPlain.date(from: s)
    }
}

public func median(_ xs: [Double]) -> Double? {
    guard !xs.isEmpty else { return nil }
    let s = xs.sorted()
    let n = s.count
    return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
}

public func shortSHA(_ sha: String) -> String { String(sha.prefix(7)) }
