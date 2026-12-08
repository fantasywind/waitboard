// Shadow mode (docs/engine/DESIGN.md 7): the Swift engine stays in charge and makes every request; the TypeScript engine, running in
// JavaScriptCore on a queue of its own, replays the same round from the recording and the two outputs are compared. Off by default.
#if canImport(JavaScriptCore)
import Foundation
import WaitBoardCore

public enum ShadowRoundKind { case board, waiters }

public final class ShadowRunner {
    /// `WB_ENGINE=shadow` (environment) or `defaults write <bundle id> WBEngine shadow`. `swift` forces it off, whatever else says.
    public static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment, defaults: UserDefaults = Defaults.store) -> Bool {
        let value = (environment["WB_ENGINE"] ?? defaults.string(forKey: "WBEngine") ?? "swift").lowercased()
        return value == "shadow"
    }

    /// Rounds waiting for the JavaScript side; more than this and a round is skipped (the engine then starts over from a fresh export).
    static let maxBacklog = 2
    static let maxTapes = 50
    static let logLimit = 5 * 1024 * 1024
    static let logFiles = 3

    private struct Inputs {
        var prefs: [String: Any]
        var manifest: [String: Any]
        var waiters: [Any]
        var timeZone: String
    }

    private struct Start {
        var state: [String: Any]
        var etags: [[String: String]]
        var series: [[String: Any]]
    }

    private struct Pending {
        var round: Int
        var kind: ShadowRoundKind
        var now: Date
        var inputs: Inputs
        var start: Start?
        var swift: RoundOutputs
        var tape: [TapeEntry]
    }

    private let client: GitHubClient
    private let history: History
    private let script: URL?
    private let lock = NSLock()
    private var tape: [TapeEntry] = []
    private var inputs: Inputs?
    private var start: Start?
    private var needsStart = true
    private var backlog = 0
    private var round = 0
    private var chain: Task<Void, Never>?
    private var disabled = false
    /// The Swift reference for events: its own notified-keys memory, so it can never silence the app's real notifications.
    private let notify = NotifyEngine(store: MemoryNotified())
    private let worker: Worker
    private let lost: LostFlag

    public init(client: GitHubClient, history: History, script: URL? = EngineJS.bundledScript) {
        self.client = client
        self.history = history
        self.script = script
        let lost = LostFlag()
        self.lost = lost
        worker = Worker(script: script, onLost: { lost.set(dead: $0) })
        client.tape = { [weak self] entry in
            guard let self else { return }
            self.lock.lock(); self.tape.append(entry); self.lock.unlock()
        }
    }

    // MARK: called on the engine queue around a Swift round

    public func begin(_ kind: ShadowRoundKind, engine: Engine, now: Date) {
        lock.lock()
        tape = []
        let off = disabled
        if lost.take() { needsStart = true }
        if lost.isDead { disabled = true }
        lock.unlock()
        guard !off else { return }
        inputs = Self.captureInputs(engine, now: now)
        start = needsStart ? Self.captureStart(engine, client: client, history: history, now: now) : nil
    }

    public func end(_ kind: ShadowRoundKind, engine: Engine, now: Date) {
        lock.lock()
        let entries = tape
        tape = []
        let off = disabled
        lock.unlock()
        guard !off, let inputs else { return }
        let view = (try? JSONSerialization.jsonObject(with: WaitJSON.encoder.encode(engine.exportView(now: now))) as? [String: Any]) ?? [:]
        var events: [Any] = []
        if kind == .board {
            var open = engine.prefs
            open.notifyCIFailed = true; open.notifyCIDone = true; open.notifyRunnerQueue = true; open.notifyTrainStall = true; open.ciScope = .all
            events = notify.events(board: engine.board(now: now), now: now, prefs: open)
                .compactMap { try? JSONSerialization.jsonObject(with: WaitJSON.encoder.encode($0)) }
        }
        let swift = RoundOutputs(requests: entries.map(TapeReplay.line), view: view, events: events, nextInterval: engine.nextInterval())
        lock.lock()
        round += 1
        let n = round
        let skip = backlog >= Self.maxBacklog
        if skip { needsStart = true } else { backlog += 1 }
        let carriedStart = start
        if !skip { needsStart = false }
        lock.unlock()
        if skip {
            Task { await worker.skip() }
            return
        }
        let job = Pending(round: n, kind: kind, now: now, inputs: inputs, start: carriedStart, swift: swift, tape: entries)
        // one round at a time and in order: an actor alone would interleave rounds at every suspension
        lock.lock()
        let previous = chain
        chain = Task { [worker] in
            await previous?.value
            await worker.run(job)
            self.finished()
        }
        lock.unlock()
    }

    private func finished() { lock.lock(); backlog -= 1; lock.unlock() }

    /// Set by the worker when the JavaScript engine was lost (error): the next round starts it again from a fresh export.
    private final class LostFlag {
        private let lock = NSLock()
        private var value = false
        private(set) var dead = false
        func set(dead: Bool) { lock.lock(); value = true; if dead { self.dead = true }; lock.unlock() }
        var isDead: Bool { lock.lock(); defer { lock.unlock() }; return dead }
        func take() -> Bool { lock.lock(); defer { lock.unlock() }; let v = value; value = false; return v }
    }

    /// Returns when every round handed over so far has been compared (tests; the app never waits).
    public func waitUntilIdle() async {
        await currentChain()?.value
    }

    private func currentChain() -> Task<Void, Never>? { lock.lock(); defer { lock.unlock() }; return chain }

    // MARK: capture

    private static func json(_ v: some Encodable) -> Any? { (try? WaitJSON.encoder.encode(v)).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) } }

    /// The wire writes dates to the second, but Swift orders sessions by their exact time (which decides how targets fall into GraphQL chunks),
    /// so the shadow's copy of the manifest keeps the fraction; the engine's date codec reads it.
    private static func preciseJSON(_ v: some Encodable) -> Any? {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .custom { date, enc in
            var c = enc.singleValueContainer()
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try c.encode(f.string(from: date))
        }
        return (try? e.encode(v)).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
    }

    private static func captureInputs(_ engine: Engine, now: Date) -> Inputs {
        let load = engine.loadedSessions()
        let manifest = SessionManifest.of(load, contexts: engine.contexts(for: load.sessions), now: now)
        return Inputs(prefs: json(engine.prefs) as? [String: Any] ?? [:], manifest: preciseJSON(manifest) as? [String: Any] ?? [:],
                      waiters: json(engine.waiters) as? [Any] ?? [], timeZone: TimeZone.current.identifier)
    }

    private static func captureStart(_ engine: Engine, client: GitHubClient, history: History, now: Date) -> Start {
        let rows = history.seedRows(since: now.addingTimeInterval(-7 * 86400)).map { ["table": $0.table, "key": $0.key, "at": $0.at, "data": $0.data] as [String: Any] }
        return Start(state: json(engine.exportState(now: now)) as? [String: Any] ?? [:],
                     etags: client.exportCache().map { ["path": $0.path, "etag": $0.etag, "body": $0.body] }, series: rows)
    }

    // MARK: the JavaScript side

    private final class MemoryNotified: NotifiedStore {
        private var keys: [String: Date] = [:]
        func wasNotified(_ key: String) -> Bool { keys[key] != nil }
        func markNotified(_ key: String, at: Date) { keys[key] = at }
    }

    private actor Worker {
        private let script: URL?
        private let onLost: (Bool) -> Void
        private var js: EngineJS?
        private var stats = ShadowStats()
        private var samples: [Double] = []
        private let replay = ReplayBox()
        private var dead = false

        init(script: URL?, onLost: @escaping (Bool) -> Void) { self.script = script; self.onLost = onLost }

        func skip() { stats.skipped += 1; flush() }

        func run(_ p: Pending) async {
            if dead { return }
            if stats.startedAt == nil { stats.startedAt = Date(); stats.footprintStart = ProcessMemory.footprint() }
            let r = TapeReplay(p.tape)
            replay.set(r)
            var diffs: [ShadowDiff] = []
            var jsMs = 0.0
            do {
                if let s = p.start {
                    let fresh = try EngineJS(script: script, http: { [replay] req, done in replay.deliver(req, done) })
                    js = fresh
                    if p.round > 1 { stats.resyncs += 1 }
                    _ = try await fresh.call("create", ["githubAPI": "https://api.github.com", "mode": "holder", "nowMs": p.now.timeIntervalSince1970 * 1000,
                                                      "timeZone": p.inputs.timeZone, "series": s.series])
                    _ = try await fresh.call("importState", ["state": s.state, "etags": s.etags])
                }
                guard let js else { stats.skipped += 1; flush(); return }
                _ = try await js.call("configure", ["prefs": p.inputs.prefs, "manifest": p.inputs.manifest, "waiters": p.inputs.waiters])
                let t0 = DispatchTime.now()
                let out = try await js.call("poll", ["scope": p.kind == .board ? "board" : "waitersOnly", "nowMs": p.now.timeIntervalSince1970 * 1000])
                jsMs = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
                let got = RoundOutputs(requests: r.requested, view: out["view"] as? [String: Any] ?? [:], events: out["events"] as? [Any] ?? [],
                                       nextInterval: out["nextInterval"] as? Double ?? 0)
                diffs = ShadowComparator.compare(swift: p.swift, js: got, compareEvents: p.kind == .board)
            } catch {
                stats.jsErrors += 1
                if case EngineJSError.wedged = error { dead = true; stats.state = "wedged" }
                diffs = [ShadowDiff(output: "jsError", path: "$", swift: "", js: String(describing: error).prefix(512).description)]
                js = nil
                onLost(dead)
            }
            js?.collectGarbage()
            stats.rounds += 1
            if !diffs.isEmpty {
                stats.roundsWithDiffs += 1
                stats.diffs += diffs.count
                stats.planDiffs += diffs.filter { $0.output == "plan" }.count
                Self.append(diffs, round: p.round, at: p.now)
                Self.keepTape(p)
            }
            samples.append(jsMs); if samples.count > 500 { samples.removeFirst() }
            let sorted = samples.sorted()
            stats.jsMsP50 = sorted[sorted.count / 2]
            stats.jsMsP95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
            stats.jsMsMax = max(stats.jsMsMax, jsMs)
            stats.footprintNow = ProcessMemory.footprint()
            stats.footprintMax = max(stats.footprintMax, stats.footprintNow)
            flush()
        }

        private func flush() { stats.updatedAt = Date(); stats.save() }

        // MARK: files

        private static func append(_ diffs: [ShadowDiff], round: Int, at: Date) {
            let url = ShadowStats.diffLogURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            rotate(url)
            let lines = diffs.compactMap { d -> String? in
                struct Line: Encodable { let at: Date; let round: Int; let output: String; let path: String; let swift: String; let js: String }
                return (try? WaitJSON.encoder.encode(Line(at: at, round: round, output: d.output, path: d.path, swift: d.swift, js: d.js))).map { String(decoding: $0, as: UTF8.self) }
            }.joined(separator: "\n") + "\n"
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(lines.utf8)); try? h.close() }
            else { try? lines.write(to: url, atomically: true, encoding: .utf8) }
        }

        private static func rotate(_ url: URL) {
            let fm = FileManager.default
            guard let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size >= ShadowRunner.logLimit else { return }
            for i in stride(from: ShadowRunner.logFiles - 1, through: 1, by: -1) {
                let from = i == 1 ? url : url.appendingPathExtension("\(i - 1)")
                let to = url.appendingPathExtension("\(i)")
                try? fm.removeItem(at: to)
                try? fm.moveItem(at: from, to: to)
            }
        }

        /// The recording of a round that differed, so the difference can be reproduced without the network.
        private static func keepTape(_ p: Pending) {
            let dir = URL(fileURLWithPath: Paths.logDir).appendingPathComponent("shadow-tapes")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            struct Saved: Encodable { let round: Int; let now: Date; let tape: [TapeEntry] }
            if let data = try? WaitJSON.encoder.encode(Saved(round: p.round, now: p.now, tape: p.tape)) {
                try? data.write(to: dir.appendingPathComponent(String(format: "%06d.json", p.round)))
            }
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
            for old in files.dropLast(ShadowRunner.maxTapes) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(old)) }
        }
    }

    /// The tape of the round in flight, shared with the engine queue's http handler.
    private final class ReplayBox {
        private let lock = NSLock()
        private var current = TapeReplay([])
        func set(_ r: TapeReplay) { lock.lock(); current = r; lock.unlock() }
        func deliver(_ req: EngineJSRequest, _ done: @escaping (EngineJSOutcome) -> Void) { lock.lock(); let r = current; lock.unlock(); r.deliver(req, done) }
    }
}
#endif
