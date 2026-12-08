// The Swift side of the JavaScriptCore bridge (docs/engine/DESIGN.md 4): one VM on one serial queue, ports as a handful of native
// functions that take and return JSON strings and integers, and calls that settle through a continuation. Nothing here touches the
// network: the host decides how a request is answered (shadow mode replays a recording).
#if canImport(JavaScriptCore)
import Foundation
import JavaScriptCore

public enum EngineJSError: Error, Equatable {
    case missingBundle
    case script(name: String, message: String, stack: String)
    /// A call did not settle within its time limit; the engine is not used again.
    case wedged
    case malformed
}

/// What a script asked the host to fetch.
public struct EngineJSRequest: Codable, Equatable {
    public let method: String
    public let url: String
    public let headers: [String: String]
    public let body: String?
}

public struct EngineJSResponse: Codable, Equatable {
    public var status: Int
    public var headers: [String: String]
    public var body: String
    public init(status: Int, headers: [String: String] = [:], body: String = "") { self.status = status; self.headers = headers; self.body = body }
}

public enum EngineJSOutcome {
    case response(EngineJSResponse)
    /// `offline`, `timeout`, `tls` or `cancelled`: the script sees the port reject.
    case failure(String)
}

public final class EngineJS {
    /// The committed bundle and the glue shipped next to it.
    /// Inside the app the resource bundle sits in Contents/Resources (scripts/build-app.sh copies it there); SwiftPM's own accessor only looks
    /// next to the app and then at the build directory, so the app's location is tried first.
    public static var bundledScript: URL? {
        if let dir = Bundle.main.resourceURL?.appendingPathComponent("WaitBoard_WaitBoardEngineJS.bundle"),
           let url = Bundle(url: dir)?.url(forResource: "waitboard-engine", withExtension: "js") { return url }
        return Bundle.module.url(forResource: "waitboard-engine", withExtension: "js")
    }

    public typealias HTTPHandler = (EngineJSRequest, @escaping (EngineJSOutcome) -> Void) -> Void

    private let queue = DispatchQueue(label: "waitboard.engine.js")
    private let vm = JSVirtualMachine()!
    private let context: JSContext
    private let http: HTTPHandler
    private let log: (String, String, String) -> Void
    private let lock = NSLock()
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var nextCall = 0
    private var wedgedFlag = false
    private var lastException: EngineJSError?

    public var isWedged: Bool { lock.lock(); defer { lock.unlock() }; return wedgedFlag }

    public init(script: URL? = EngineJS.bundledScript, http: @escaping HTTPHandler, log: @escaping (String, String, String) -> Void = { _, _, _ in }) throws {
        guard let script, let source = try? String(contentsOf: script, encoding: .utf8) else { throw EngineJSError.missingBundle }
        self.http = http
        self.log = log
        context = JSContext(virtualMachine: vm)!
        var failure: EngineJSError?
        queue.sync {
            context.exceptionHandler = { [weak self] _, exception in
                self?.lastException = EngineJS.error(of: exception)
            }
            installHost()
            context.evaluateScript(source, withSourceURL: script)
            context.evaluateScript("WaitBoardEngine.installHost(__wbHost, globalThis)")
            failure = lastException
        }
        if let failure { throw failure }
    }

    private static func error(of v: JSValue?) -> EngineJSError {
        .script(name: v?.forProperty("name")?.toString() ?? "Error", message: v?.forProperty("message")?.toString() ?? v?.toString() ?? "", stack: v?.forProperty("stack")?.toString() ?? "")
    }

    // MARK: native side of the ports

    private func installHost() {
        let host = JSValue(newObjectIn: context)!
        let httpSend: @convention(block) (Int32, String) -> Void = { [weak self] id, json in
            guard let self, let data = json.data(using: .utf8), let req = try? JSONDecoder().decode(EngineJSRequest.self, from: data) else { return }
            self.http(req) { outcome in
                // back onto the engine queue: a settled fetch advances the engine inside this very call (microtasks drain on return)
                self.queue.async {
                    switch outcome {
                    case .response(let r):
                        let text = (try? JSONEncoder().encode(r)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                        self.context.objectForKeyedSubscript("__wbResolve").call(withArguments: [Int(id), text])
                    case .failure(let kind):
                        self.context.objectForKeyedSubscript("__wbReject").call(withArguments: [Int(id), "{\"kind\":\"\(kind)\"}"])
                    }
                }
            }
        }
        let logBlock: @convention(block) (String, String, String) -> Void = { [weak self] level, event, fields in self?.log(level, event, fields) }
        let zoneOffset: @convention(block) (String, Double) -> Int32 = { zone, atMs in
            guard let tz = TimeZone(identifier: zone) else { return -100_000 }
            return Int32(tz.secondsFromGMT(for: Date(timeIntervalSince1970: atMs / 1000)) / 60)
        }
        let done: @convention(block) (Int32, Bool, String) -> Void = { [weak self] id, ok, json in self?.settle(Int(id), ok: ok, json: json) }
        host.setObject(httpSend, forKeyedSubscript: "httpSend" as NSString)
        host.setObject(logBlock, forKeyedSubscript: "log" as NSString)
        host.setObject(zoneOffset, forKeyedSubscript: "zoneOffset" as NSString)
        host.setObject(done, forKeyedSubscript: "done" as NSString)
        context.setObject(host, forKeyedSubscript: "__wbHost" as NSString)
    }

    private func settle(_ id: Int, ok: Bool, json: String) {
        lock.lock(); let c = pending.removeValue(forKey: id); lock.unlock()
        guard let c else { return }
        let object = (json.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }) as? [String: Any] ?? [:]
        if ok { c.resume(returning: object) }
        else { c.resume(throwing: EngineJSError.script(name: object["name"] as? String ?? "Error", message: object["message"] as? String ?? json, stack: object["stack"] as? String ?? "")) }
    }

    /// Asks JavaScriptCore to collect now. A round allocates a few MB of short-lived objects (parsed bodies, rows) and the collector would
    /// otherwise let them pile up between its own schedule; one pass after each round keeps the process footprint on a plateau.
    public func collectGarbage() {
        queue.async { JSGarbageCollect(self.context.jsGlobalContextRef) }
    }

    // MARK: calls

    /// Runs one engine method and waits for its Promise. A call that has not settled after `timeout` seconds marks the engine wedged:
    /// JavaScriptCore offers no public way to stop running script, so the VM is simply never used again.
    public func call(_ method: String, _ args: [String: Any] = [:], timeout: TimeInterval = 60) async throws -> [String: Any] {
        if isWedged { throw EngineJSError.wedged }
        guard let data = try? JSONSerialization.data(withJSONObject: args), let text = String(data: data, encoding: .utf8) else { throw EngineJSError.malformed }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<[String: Any], Error>) in
            lock.lock(); nextCall += 1; let id = nextCall; pending[id] = c; lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stuck = self.pending.removeValue(forKey: id)
                if stuck != nil { self.wedgedFlag = true }
                self.lock.unlock()
                stuck?.resume(throwing: EngineJSError.wedged)
            }
            queue.async {
                self.lastException = nil
                self.context.objectForKeyedSubscript("__wbCall").call(withArguments: [id, method, text])
                if let e = self.lastException {
                    self.lock.lock(); let c = self.pending.removeValue(forKey: id); self.lock.unlock()
                    c?.resume(throwing: e)
                }
            }
        }
    }
}

/// Resident memory of this process in bytes (`phys_footprint`, what Activity Monitor shows as Memory).
public enum ProcessMemory {
    public static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return r == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}
#endif
