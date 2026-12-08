// The TypeScript engine in JavaScriptCore as the phone's holder (docs/engine/DESIGN.md 4, Phase 4). Foreground use only: the runtime drops the lease when the app
// leaves the foreground.
#if canImport(JavaScriptCore)
import Foundation
import WaitBoardCore
import WaitBoardEngineJS

public final class JSHolderEngine: HolderEngine {
    private let http: EngineJS.HTTPHandler
    private let script: URL?
    private var js: EngineJS?
    private var created = false
    private let lock = NSLock()

    public init(http: @escaping EngineJS.HTTPHandler, script: URL? = EngineJS.bundledScript) { self.http = http; self.script = script }

    /// GitHub over an ephemeral URLSession (no cache, no cookies, 10 s) with the token added here and nowhere else. No token: the engine sees a 401.
    /// `apiBase`: end-to-end runs only (a debug build reads `WB_GITHUB_API`): a loopback http address that replaces `https://api.github.com`.
    public static func githubHandler(token: @escaping () -> String?, apiBase: URL? = nil, session: URLSession = JSHolderEngine.ephemeralSession()) -> EngineJS.HTTPHandler {
        let base = apiBase.flatMap { b in ["127.0.0.1", "localhost", "::1"].contains(b.host ?? "") && b.scheme == "http" ? b : nil }
        return { req, done in
            guard var url = URL(string: req.url), url.scheme == "https", url.host == "api.github.com" else { done(.failure("offline")); return }
            if let base, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) { c.scheme = base.scheme; c.host = base.host; c.port = base.port; url = c.url ?? url }
            guard let token = token(), !token.isEmpty else { done(.response(EngineJSResponse(status: 401, body: "{\"message\":\"Bad credentials\"}"))); return }
            var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            r.httpMethod = req.method
            for (k, v) in req.headers { r.setValue(v, forHTTPHeaderField: k) }
            r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            if let b = req.body { r.httpBody = Data(b.utf8) }
            session.dataTask(with: r) { data, response, error in
                if let error {
                    let code = (error as? URLError)?.code
                    done(.failure(code == .timedOut ? "timeout" : code == .cancelled ? "cancelled" : (code?.rawValue ?? 0) <= -1200 && (code?.rawValue ?? 0) >= -1206 ? "tls" : "offline"))
                    return
                }
                guard let http = response as? HTTPURLResponse else { done(.failure("offline")); return }
                var headers: [String: String] = [:]
                for (k, v) in http.allHeaderFields { if let k = k as? String, let v = v as? String { headers[k.lowercased()] = v } }
                done(.response(EngineJSResponse(status: http.statusCode, headers: headers, body: String(decoding: data ?? Data(), as: UTF8.self))))
            }.resume()
        }
    }

    public static func ephemeralSession() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil; c.requestCachePolicy = .reloadIgnoringLocalCacheData; c.httpCookieStorage = nil; c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 10
        return URLSession(configuration: c)
    }

    private func json(_ v: some Encodable) -> Any? { (try? WaitJSON.encoder.encode(v)).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) } }

    private func decode<T: Decodable>(_ type: T.Type, _ any: Any?) -> T? {
        guard let any, JSONSerialization.isValidJSONObject(any), let d = try? JSONSerialization.data(withJSONObject: any) else { return nil }
        return try? WaitJSON.decoder.decode(type, from: d)
    }

    public func round(now: Date, inputs: RoundInputs, warmStart: EngineState?) async throws -> PhoneRound {
        let nowMs = now.timeIntervalSince1970 * 1000
        var engine: EngineJS? = nil; var needsCreate = false
        lock.withLock { engine = js; needsCreate = !created || warmStart != nil }
        if engine == nil || needsCreate {
            let fresh = try EngineJS(script: script, http: http)
            engine = fresh
            _ = try await fresh.call("create", ["githubAPI": "https://api.github.com", "mode": "holder", "nowMs": nowMs, "timeZone": TimeZone.current.identifier, "series": [Any]()])
            if let warmStart, let state = json(warmStart) { _ = try await fresh.call("importState", ["state": state, "etags": [Any]()]) }
            lock.withLock { js = fresh; created = true }
        }
        guard let engine else { throw EngineJSError.missingBundle }
        var configure: [String: Any] = ["prefs": json(inputs.prefs) ?? [:], "waiters": json(inputs.waiters) ?? [Any](), "demand": inputs.demand]
        if let m = inputs.manifest, let o = preciseJSON(m) { configure["manifest"] = o }
        _ = try await engine.call("configure", configure)
        let out = try await engine.call("poll", ["scope": "board", "nowMs": nowMs])
        engine.collectGarbage()
        guard let view = decode(EngineView.self, out["view"]) else { throw EngineJSError.malformed }
        let events = (out["events"] as? [Any] ?? []).compactMap { decode(NoticeEvent.self, $0) }
        return PhoneRound(view: view, events: events, nextInterval: out["nextInterval"] as? Double ?? view.nextInterval)
    }

    /// The manifest with the fraction of a second kept: the engine orders sessions by their exact time (ShadowRunner does the same).
    private func preciseJSON(_ v: some Encodable) -> Any? {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .custom { date, enc in
            var c = enc.singleValueContainer()
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try c.encode(f.string(from: date))
        }
        return (try? e.encode(v)).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
    }

    public func exportState() async -> EngineState? {
        let (engine, ok) = lock.withLock { (js, created) }
        guard ok, let engine, let out = try? await engine.call("export", [:]) else { return nil }
        return decode(EngineState.self, out["state"])
    }

    public func reset() { lock.lock(); js = nil; created = false; lock.unlock() }
}
#endif
