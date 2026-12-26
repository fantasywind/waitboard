// `waitboard watch add|remove owner/name` and `waitboard notify-session <session-id> <message>`: requests the app applies. No network.
// Both write a request file (the app owns its preferences and its notifications); the app picks it up within seconds.
import Foundation
import WaitBoardCore

public struct WatchRequest: Codable, Equatable {
    public enum Op: String, Codable { case add, remove }
    public var op: Op
    public var repo: String
    public init(op: Op, repo: String) { self.op = op; self.repo = repo }
}

public struct SessionNotice: Codable, Equatable {
    public var session: String
    public var title: String
    public var message: String
    public init(session: String, title: String, message: String) { self.session = session; self.title = title; self.message = message }
}

public enum WatchCLI {
    public static let usageText = "usage: waitboard watch add owner/name\n       waitboard watch remove owner/name"

    /// owner/name with GitHub's own characters only. The CLI checks it before writing and the app checks it again before applying.
    public static func validRepo(_ s: String) -> String? {
        guard let r = RepoRef(slug: s), s.count <= 140 else { return nil }
        let ok = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
        for part in [r.owner, r.name] {
            guard !part.isEmpty, part != ".", part != "..", part.unicodeScalars.allSatisfy({ ok.contains($0) }) else { return nil }
        }
        return r.slug
    }

    /// Requests waiting, with every repo string re-validated; the ones that fail are dropped.
    public static func pending(directory: String = WaitFiles.watchDir, now: Date = Date()) -> [WatchRequest] {
        CLIRequestQueue<WatchRequest>(directory: directory).drain(now: now).compactMap { r in
            validRepo(r.repo).map { WatchRequest(op: r.op, repo: $0) }
        }
    }

    /// The preference change the requests ask for, whoever applies them.
    public static func apply(_ requests: [WatchRequest], to prefs: inout Prefs) {
        for w in requests {
            let key = w.repo.lowercased()
            prefs.extraRepos.removeAll { $0.lowercased() == key }
            prefs.removedRepos.removeAll { $0.lowercased() == key }
            if w.op == .add { prefs.extraRepos.append(w.repo) } else { prefs.removedRepos.append(w.repo) }
        }
    }

    public static func main(_ args: [String], directory: String = WaitFiles.watchDir, now: Date = Date(), notify: () -> Void = { AckCLI.postWakeup() }) -> Int32 {
        if args.contains("--help") || args.contains("-h") { print(usageText); return 0 }
        guard args.count == 2, let op = WatchRequest.Op(rawValue: args[0]) else { WaitCLI.stderr(usageText); return WaitExit.usage }
        guard let repo = validRepo(args[1]).flatMap(RepoRef.init(slug:)) else { WaitCLI.stderr("waitboard: \(args[1]) is not owner/name\n" + usageText); return WaitExit.usage }
        do { try CLIRequestQueue<WatchRequest>(directory: directory).enqueue(WatchRequest(op: op, repo: repo.slug), now: now) }
        catch { WaitCLI.stderr("waitboard: cannot write the request: \(error.localizedDescription)"); return 1 }
        notify()
        print("\(op == .add ? "watching" : "no longer watching") \(repo.slug)")
        return 0
    }
}

public enum NotifySessionCLI {
    public static let usageText = "usage: waitboard notify-session <session-id> <message> [--title text]"

    public static func pending(directory: String = WaitFiles.noticeDir, now: Date = Date()) -> [SessionNotice] {
        CLIRequestQueue<SessionNotice>(directory: directory).drain(now: now)
    }

    public static func main(_ args: [String], directory: String = WaitFiles.noticeDir, now: Date = Date(), notify: () -> Void = { AckCLI.postWakeup() }) -> Int32 {
        var title = "Claude Code"
        var positional: [String] = []
        var rest = args[...]
        while let a = rest.popFirst() {
            switch a {
            case "--title": guard let v = rest.popFirst() else { WaitCLI.stderr("waitboard: --title needs a text\n" + usageText); return WaitExit.usage }; title = v
            case "--help", "-h": print(usageText); return 0
            default: positional.append(a)
            }
        }
        guard positional.count >= 2 else { WaitCLI.stderr(usageText); return WaitExit.usage }
        let notice = SessionNotice(session: positional[0], title: title, message: positional.dropFirst().joined(separator: " "))
        do { try CLIRequestQueue<SessionNotice>(directory: directory).enqueue(notice, now: now, ttl: 600) }
        catch { WaitCLI.stderr("waitboard: cannot write the request: \(error.localizedDescription)"); return 1 }
        notify()
        print("notice sent for session \(notice.session)")
        return 0
    }
}
