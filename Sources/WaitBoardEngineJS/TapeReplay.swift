// Answers the JavaScript engine from what the Swift client saw in the same round, so shadow mode adds no GitHub traffic
// (docs/engine/DESIGN.md 7.2).
#if canImport(JavaScriptCore)
import Foundation
import WaitBoardCore

public final class TapeReplay {
    private let lock = NSLock()
    private var entries: [String: [TapeEntry]] = [:]
    private var asked: [String] = []
    private var strangers: [String] = []
    /// Recorded sequence numbers not yet delivered, ascending, and the answers waiting for their turn (see `deliver`).
    private var order: [Int] = []
    private var held: [Int: (EngineJSOutcome, (EngineJSOutcome) -> Void)] = [:]
    private var progress = 0
    /// How long an answer waits for an earlier one that the JavaScript engine has not asked for before the gate opens.
    static let gateTimeout: TimeInterval = 0.25

    public static func key(_ e: TapeEntry) -> String { e.method + " " + e.path + (e.query.map { "\n" + $0 } ?? "") }

    /// The plan line of a recorded request: its key plus `[if-none-match]` when the Swift client sent an ETag.
    public static func line(_ e: TapeEntry) -> String { key(e) + (e.ifNoneMatch != nil ? " [if-none-match]" : "") }

    public init(_ tape: [TapeEntry]) {
        for e in tape { entries[Self.key(e), default: []].append(e) }
        order = tape.compactMap(\.seq).sorted()
    }

    /// The path of an absolute URL, as written (no decoding).
    private static func rawPath(_ url: String) -> String {
        guard let r = url.range(of: "://"), let slash = url[r.upperBound...].firstIndex(of: "/") else { return url }
        return String(url[slash...])
    }

    public func answer(_ req: EngineJSRequest) -> EngineJSOutcome { pick(req).outcome }

    /// Answers like `answer`, but a recorded answer is handed over only after every answer the Swift client took in before it. Concurrent
    /// requests finish in any order and the engines remember the quota of the last answer, so replaying in completion order is what makes
    /// both end with the same value. If an earlier answer is never asked for (the engines disagree on the plan), the gate opens after
    /// `gateTimeout` and the plan difference is reported anyway.
    public func deliver(_ req: EngineJSRequest, _ done: @escaping (EngineJSOutcome) -> Void) {
        let picked = pick(req)
        lock.lock()
        guard let seq = picked.seq else { lock.unlock(); done(picked.outcome); return }
        held[seq] = (picked.outcome, done)
        drain()
        let mark = progress
        let waiting = !held.isEmpty
        lock.unlock()
        if waiting {
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.gateTimeout) { [weak self] in self?.openGate(ifStillAt: mark) }
        }
    }

    /// Calls `done` for every answer whose turn has come. Caller holds the lock; `done` only enqueues, so calling it here keeps the order.
    private func drain() {
        while let next = order.first, let h = held.removeValue(forKey: next) {
            order.removeFirst(); progress += 1
            h.1(h.0)
        }
    }

    private func openGate(ifStillAt mark: Int) {
        lock.lock(); defer { lock.unlock() }
        guard progress == mark, !held.isEmpty else { return }
        for seq in held.keys.sorted() {
            if let h = held.removeValue(forKey: seq) { order.removeAll { $0 == seq }; progress += 1; h.1(h.0) }
        }
        drain()
    }

    private func pick(_ req: EngineJSRequest) -> (outcome: EngineJSOutcome, seq: Int?) {
        var key = req.method + " " + Self.rawPath(req.url)
        if req.method == "POST", let body = req.body, let data = body.data(using: .utf8),
           let q = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["query"] as? String {
            key = req.method + " /graphql\n" + q
        }
        let sent = req.headers.first { $0.key.lowercased() == "if-none-match" }?.value
        lock.lock(); defer { lock.unlock() }
        asked.append(key + (sent != nil ? " [if-none-match]" : ""))
        guard var list = entries[key], !list.isEmpty else {
            strangers.append(key)
            return (.failure("offline"), nil)
        }
        let e = list.removeFirst()
        entries[key] = list
        if let f = e.failure { return (.failure(f == "notLoggedIn" ? "cancelled" : "offline"), nil) }
        if e.status == 304 {
            // the recorded answer was "not modified": the same ETag gets 304, any other copy gets the body it stands for
            if let sent, sent == e.ifNoneMatch { return (.response(EngineJSResponse(status: 304, headers: e.headers, body: "")), e.seq) }
            return (.response(EngineJSResponse(status: 200, headers: e.headers, body: e.body)), e.seq)
        }
        return (.response(EngineJSResponse(status: e.status, headers: e.headers, body: e.body)), e.seq)
    }

    /// Plan lines of what the JavaScript engine asked for.
    public var requested: [String] { lock.lock(); defer { lock.unlock() }; return asked }
    /// Requests that were not on the tape (answered `offline`).
    public var unexpected: [String] { lock.lock(); defer { lock.unlock() }; return strangers }
}
#endif
