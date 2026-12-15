// `waitboard ack [--all | <failure-key>...]`: mark failed CI rows as seen, as opening the panel does.
// The CLI never edits the app's memory: it writes a request file under ack-requests/ and the app applies it. No network.
import Foundation
import WaitBoardCore

/// A directory of small JSON request files from the CLI to the app: written atomically, consumed (and deleted) by the app, dropped once expired.
public struct CLIRequestQueue<T: Codable> {
    public struct Item: Codable { public var id: String; public var createdAt: Date; public var expiresAt: Date; public var payload: T }
    public let directory: String
    /// A request is a few hundred bytes; anything bigger is not ours and is dropped unread.
    public static var maxFileBytes: Int { 64 * 1024 }
    public init(directory: String) { self.directory = directory }

    @discardableResult
    public func enqueue(_ payload: T, now: Date = Date(), ttl: TimeInterval = 3600) throws -> String {
        let id = UUID().uuidString.lowercased()
        let item = Item(id: id, createdAt: now, expiresAt: now.addingTimeInterval(ttl), payload: payload)
        try WaitJSON.writeAtomically(try WaitJSON.encoder.encode(item), to: directory + "/" + id + ".json", privateToOwner: true)
        return id
    }

    /// Everything still alive, oldest first; the files are removed. Unreadable files are left a minute (they may be mid-write), then dropped.
    public func drain(now: Date = Date()) -> [T] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        var out: [Item] = []
        for n in names where n.hasSuffix(".json") {
            let p = directory + "/" + n
            if let size = (try? FileManager.default.attributesOfItem(atPath: p))?[.size] as? Int, size > Self.maxFileBytes {
                FileHandle.standardError.write(Data("waitboard: dropped an oversized request file (\(size) bytes): \(n)\n".utf8))
                try? FileManager.default.removeItem(atPath: p)
                continue
            }
            guard let data = FileManager.default.contents(atPath: p), let item = try? WaitJSON.decoder.decode(Item.self, from: data) else {
                if let m = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date, now.timeIntervalSince(m) > 60 { try? FileManager.default.removeItem(atPath: p) }
                continue
            }
            try? FileManager.default.removeItem(atPath: p)
            if item.expiresAt > now { out.append(item) }
        }
        return out.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }.map(\.payload)
    }
}

public struct AckRequest: Codable, Equatable {
    public var keys: [String]
    public init(keys: [String]) { self.keys = keys }
}

public extension WaitFiles {
    static var ackDir: String { supportDir + "/ack-requests" }
    static var watchDir: String { supportDir + "/watch-requests" }
    static var noticeDir: String { supportDir + "/notice-requests" }
}

public enum AckCLI {
    public static let usageText = "usage: waitboard ack --all | waitboard ack <failure-key>..."

    /// The failure keys the app should treat as seen, from every request file waiting.
    public static func pendingKeys(directory: String = WaitFiles.ackDir, now: Date = Date()) -> Set<String> {
        Set(CLIRequestQueue<AckRequest>(directory: directory).drain(now: now).flatMap(\.keys))
    }

    public static func main(_ args: [String], summaryPath: String = BoardSummary.path, directory: String = WaitFiles.ackDir, now: Date = Date(),
                            notify: () -> Void = { postWakeup() }) -> Int32 {
        var all = false
        var keys: [String] = []
        for a in args {
            switch a {
            case "--all": all = true
            case "--help", "-h": print(usageText); return 0
            default:
                if a.hasPrefix("--") { WaitCLI.stderr("waitboard: unknown option \(a)\n" + usageText); return WaitExit.usage }
                keys.append(a)
            }
        }
        guard all != !keys.isEmpty else { WaitCLI.stderr(usageText); return WaitExit.usage }
        guard let summary = BoardSummary.read(path: summaryPath) else {
            WaitCLI.stderr("waitboard: no board summary; start the WaitBoard app first")
            return 1
        }
        let known = Set(summary.failures.map(\.key))
        let wanted = all ? summary.failures.filter { !$0.seen }.map(\.key) : keys
        let unknown = wanted.filter { !known.contains($0) }
        guard unknown.isEmpty else {
            WaitCLI.stderr("waitboard: no such failure: \(unknown.joined(separator: ", "))")
            return 1
        }
        guard !wanted.isEmpty else { print("no unseen failure"); return 0 }
        do { try CLIRequestQueue<AckRequest>(directory: directory).enqueue(AckRequest(keys: wanted), now: now) }
        catch { WaitCLI.stderr("waitboard: cannot write the request: \(error.localizedDescription)"); return 1 }
        notify()
        print("acknowledged \(wanted.count) failure\(wanted.count == 1 ? "" : "s")")
        return 0
    }

    /// Tells the running app to look at its request files at once (it also looks every few seconds).
    public static func postWakeup() {
        #if canImport(Darwin)
        DistributedNotificationCenter.default().postNotificationName(WaitFiles.notificationName, object: nil, userInfo: nil, deliverImmediately: true)
        #endif
    }
}
