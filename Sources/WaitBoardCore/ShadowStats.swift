// Counters of the Mac shadow mode (docs/engine/DESIGN.md 7.4). The app writes them, `waitboard shadow` reads them; no network, no engine.
import Foundation

public struct ShadowStats: Codable, Equatable {
    public var startedAt: Date?
    public var updatedAt: Date?
    /// `off` never appears in the file: the runner only exists while shadow mode is on.
    public var state: String = "running"
    public var rounds = 0
    public var roundsWithDiffs = 0
    public var diffs = 0
    public var planDiffs = 0
    public var jsErrors = 0
    public var skipped = 0
    public var resyncs = 0
    /// Milliseconds the JavaScript engine needed for one round (the call into the VM, replay included).
    public var jsMsP50: Double = 0
    public var jsMsP95: Double = 0
    public var jsMsMax: Double = 0
    public var footprintStart = 0
    public var footprintNow = 0
    public var footprintMax = 0

    public init() {}

    public static var url: URL { URL(fileURLWithPath: Paths.logDir).appendingPathComponent("shadow-stats.json") }
    public static var diffLogURL: URL { URL(fileURLWithPath: Paths.logDir).appendingPathComponent("shadow-diff.jsonl") }

    public static func load() -> ShadowStats? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? WaitJSON.decoder.decode(ShadowStats.self, from: data)
    }

    public func save() {
        try? FileManager.default.createDirectory(atPath: Paths.logDir, withIntermediateDirectories: true)
        guard let data = try? WaitJSON.encoder.encode(self) else { return }
        try? data.write(to: Self.url, options: .atomic)
    }
}
