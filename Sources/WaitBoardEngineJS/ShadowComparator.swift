// Normalization and comparison of what the two engines produced in one round (docs/engine/DESIGN.md 7.3).
#if canImport(JavaScriptCore)
import Foundation

public struct ShadowDiff: Codable, Equatable {
    public let output: String
    public let path: String
    public let swift: String
    public let js: String
}

/// What one engine produced in a round, as plain JSON values.
public struct RoundOutputs {
    /// Request plan: `METHOD path`, GraphQL with its query text, `[if-none-match]` appended when the header was sent. Order does not matter.
    public var requests: [String]
    public var view: [String: Any]
    public var events: [Any]
    public var nextInterval: Double

    public init(requests: [String], view: [String: Any], events: [Any], nextInterval: Double) {
        self.requests = requests; self.view = view; self.events = events; self.nextInterval = nextInterval
    }
}

public enum ShadowComparator {
    private static func canonical(_ v: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
    }

    private static func sorted(_ v: Any?, by key: ((Any) -> String)? = nil) -> [Any] {
        let k = key ?? { canonical($0) }
        return ((v as? [Any]) ?? []).sorted { k($0) < k($1) }
    }

    private static func targetKey(_ v: Any) -> String { canonical((v as? [String: Any])?["target"] ?? v) }
    private static func field(_ name: String) -> (Any) -> String { { canonical(($0 as? [String: Any])?[name] ?? "") } }

    /// Set-like arrays sorted by their key; the fields that cannot match (process id, write time) dropped.
    public static func normalizeView(_ view: [String: Any]) -> [String: Any] {
        var v = view
        v["snapshots"] = sorted(v["snapshots"], by: targetKey)
        v["closedPRs"] = sorted(v["closedPRs"])
        v["trainSnapshots"] = sorted(v["trainSnapshots"], by: targetKey)
        v["trainData"] = sorted(v["trainData"], by: field("repo"))
        v["discoveredTrains"] = sorted(v["discoveredTrains"], by: field("repo"))
        v["runnerHistories"] = sorted(v["runnerHistories"], by: field("org")).map { h -> Any in
            var h = (h as? [String: Any]) ?? [:]
            h["hiddenArchs"] = ((h["hiddenArchs"] as? [String]) ?? []).sorted()
            return h
        }
        if var wait = v["waitState"] as? [String: Any] {
            wait["pid"] = nil
            wait["updatedAt"] = nil
            v["waitState"] = wait
        }
        return v
    }

    /// `stall` is the structured twin of `stallText` that only the TypeScript engine writes. `stallText` itself is a rendered string: Swift
    /// writes it in the app language, the TypeScript engine in English (receivers render from `stall`, DESIGN 5), so only whether it is
    /// present is compared.
    public static func normalizeEvents(_ events: [Any]) -> [Any] {
        events.map { e in
            var e = (e as? [String: Any]) ?? [:]
            e["stall"] = nil
            e["stallText"] = ((e["stallText"] as? String) ?? "").isEmpty ? "" : "<text>"
            return e
        }
    }

    /// Doubles compare with a 1e-6 relative tolerance, everything else exactly.
    public static func diff(_ a: Any, _ b: Any, output: String, path: String = "$", into out: inout [ShadowDiff]) {
        func add() { out.append(ShadowDiff(output: output, path: path, swift: String(canonical(a).prefix(512)), js: String(canonical(b).prefix(512)))) }
        switch (a, b) {
        case (let x as [String: Any], let y as [String: Any]):
            for k in Set(x.keys).union(y.keys).sorted() {
                switch (x[k], y[k]) {
                case (let p?, let q?): diff(p, q, output: output, path: path + "." + k, into: &out)
                case (let p?, nil): out.append(ShadowDiff(output: output, path: path + "." + k, swift: String(canonical(p).prefix(512)), js: "<missing>"))
                case (nil, let q?): out.append(ShadowDiff(output: output, path: path + "." + k, swift: "<missing>", js: String(canonical(q).prefix(512))))
                default: break
                }
            }
        case (let x as [Any], let y as [Any]):
            if x.count != y.count { out.append(ShadowDiff(output: output, path: path + ".count", swift: String(x.count), js: String(y.count))) }
            for i in 0..<min(x.count, y.count) { diff(x[i], y[i], output: output, path: path + "[\(i)]", into: &out) }
        case (let x as NSNumber, let y as NSNumber):
            // booleans are NSNumbers too: a Bool and a number never compare equal
            if (CFGetTypeID(x) == CFBooleanGetTypeID()) != (CFGetTypeID(y) == CFBooleanGetTypeID()) { add() }
            else if abs(x.doubleValue - y.doubleValue) > 1e-6 * max(1, abs(x.doubleValue), abs(y.doubleValue)) { add() }
        case (let x as String, let y as String): if x != y { add() }
        case (is NSNull, is NSNull): break
        default: add()
        }
    }

    /// All differences of one round: request plan (as sets), view, events, interval.
    public static func compare(swift: RoundOutputs, js: RoundOutputs, compareEvents: Bool = true) -> [ShadowDiff] {
        var out: [ShadowDiff] = []
        let s = Set(swift.requests), j = Set(js.requests)
        for r in s.subtracting(j).sorted() { out.append(ShadowDiff(output: "plan", path: "missing", swift: String(r.prefix(512)), js: "")) }
        for r in j.subtracting(s).sorted() { out.append(ShadowDiff(output: "plan", path: "extra", swift: "", js: String(r.prefix(512)))) }
        diff(normalizeView(swift.view), normalizeView(js.view), output: "view", into: &out)
        if compareEvents { diff(normalizeEvents(swift.events), normalizeEvents(js.events), output: "events", into: &out) }
        diff(swift.nextInterval, js.nextInterval, output: "nextInterval", into: &out)
        return out
    }
}
#endif
