// Claude Code hooks (`waitboard hook pre|post`): turn a plain `gh run watch` / `gh pr checks --watch` into `waitboard wait`, and nudge when a shell
// loop polls GitHub. The parser is deliberately small: anything it is not sure about is left alone.
import Foundation

public enum HookMode: String, CaseIterable {
    case off, guide, wrap

    public static var current: HookMode {
        if let e = ProcessInfo.processInfo.environment["WAITBOARD_HOOK_MODE"], let m = HookMode(rawValue: e) { return m }
        let text = (try? String(contentsOfFile: WaitFiles.hookModePath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return HookMode(rawValue: text) ?? .wrap
    }

    public static func save(_ m: HookMode) throws {
        try WaitJSON.writeAtomically(Data((m.rawValue + "\n").utf8), to: WaitFiles.hookModePath)
    }
}

public enum HookRewriter {
    enum Token: Equatable { case word(String), pipe, dup }

    /// Split a command line into words, pipes and `2>&1`. Returns nil for anything else a shell would act on
    /// (substitution, expansion, other redirections, `;`, `&`, `||`, newlines, comments, globs).
    static func tokenize(_ s: String) -> [Token]? {
        var out: [Token] = []
        var word = ""
        var inWord = false
        let chars = Array(s)
        var i = 0
        func flush() { if inWord { out.append(.word(word)); word = ""; inWord = false } }
        while i < chars.count {
            let c = chars[i]
            switch c {
            case " ", "\t": flush()
            case "\n", "\r", ";", "&", "(", ")", "`", "{", "}", "<", "#", "!", "~", "*", "?", "[", "]", "\\": return nil
            case "$": return nil
            case "|":
                flush()
                if i + 1 < chars.count, chars[i + 1] == "|" { return nil }
                out.append(.pipe)
            case ">":
                guard inWord, word == "2", i + 2 < chars.count, chars[i + 1] == "&", chars[i + 2] == "1" else { return nil }
                if i + 3 < chars.count, chars[i + 3] != " " { return nil }
                word = ""; inWord = false
                out.append(.dup)
                i += 2
            case "'":
                guard let end = chars[(i + 1)...].firstIndex(of: "'") else { return nil }
                word += String(chars[(i + 1)..<end]); inWord = true
                i = end
            case "\"":
                var j = i + 1
                var buf = ""
                while j < chars.count, chars[j] != "\"" {
                    if chars[j] == "$" || chars[j] == "`" || chars[j] == "\\" || chars[j] == "!" { return nil }
                    buf.append(chars[j]); j += 1
                }
                guard j < chars.count else { return nil }
                word += buf; inWord = true
                i = j
            default:
                word.append(c); inWord = true
            }
            i += 1
        }
        flush()
        return out
    }

    static func isRepo(_ s: String) -> Bool {
        let p = s.split(separator: "/", omittingEmptySubsequences: false)
        let ok: (Substring) -> Bool = { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." } }
        return p.count == 2 && p.allSatisfy(ok)
    }

    static func isCount(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy(\.isNumber) }

    /// `tail -5`, `tail -n 5`, `tail -n5`, `head -20`: the only things allowed after the pipe.
    static func isPager(_ words: [String]) -> Bool {
        guard let cmd = words.first, cmd == "tail" || cmd == "head" else { return false }
        let a = Array(words.dropFirst())
        switch a.count {
        case 1: return (a[0].hasPrefix("-n") && isCount(String(a[0].dropFirst(2)))) || (a[0].hasPrefix("-") && isCount(String(a[0].dropFirst())))
        case 2: return a[0] == "-n" && isCount(a[1])
        default: return false
        }
    }

    static func quote(_ s: String) -> String {
        s.allSatisfy { $0.isLetter || $0.isNumber || "/_-.:=@%+,".contains($0) } ? s : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The `waitboard wait ...` command for a `gh run watch` / `gh pr checks --watch` command, or nil to leave it alone.
    public static func rewrite(command: String, binary: String = "waitboard") -> String? {
        guard let tokens = tokenize(command.trimmingCharacters(in: .whitespaces)), !tokens.isEmpty else { return nil }
        // split on pipes: the first part is the gh command, the rest may only be tail/head
        var parts: [[Token]] = [[]]
        for t in tokens { if t == .pipe { parts.append([]) } else { parts[parts.count - 1].append(t) } }
        var head: [String] = []
        var dups = 0
        for t in parts[0] { if case .word(let w) = t { head.append(w) } else { dups += 1 } }
        guard dups <= 1 else { return nil }
        var tails: [[String]] = []
        for p in parts.dropFirst() {
            let words = p.compactMap { t -> String? in if case .word(let w) = t { return w } else { return nil } }
            guard words.count == p.count, isPager(words) else { return nil }
            tails.append(words)
        }
        guard head.count >= 3, head[0] == "gh" else { return nil }

        var repo: String?
        var positional: [String] = []
        var watch = false
        var i = 3
        func next() -> String? { i += 1; return i < head.count ? head[i] : nil }
        let isRun = head[1] == "run" && head[2] == "watch"
        let isChecks = head[1] == "pr" && head[2] == "checks"
        guard isRun || isChecks else { return nil }
        while i < head.count {
            let a = head[i]
            switch a {
            case "--repo", "-R": guard let v = next(), isRepo(v) else { return nil }; repo = v
            case "-i", "--interval": guard let v = next(), isCount(v) else { return nil }
            case "--exit-status", "--compact": if !isRun { return nil }
            case "--fail-fast": if !isChecks { return nil }
            case "--watch", "-w": if !isChecks { return nil }; watch = true
            default:
                if a.hasPrefix("--repo=") { let v = String(a.dropFirst(7)); guard isRepo(v) else { return nil }; repo = v }
                else if a.hasPrefix("--interval=") { guard isCount(String(a.dropFirst(11))) else { return nil } }
                else if a.hasPrefix("-i"), isCount(String(a.dropFirst(2))) {}
                else if a.hasPrefix("-") { return nil }
                else { positional.append(a) }
            }
            i += 1
        }
        guard positional.count == 1, isCount(positional[0]) else { return nil }
        if isChecks && !watch { return nil }
        var cmd = isRun ? [quote(binary), "wait", positional[0]] : [quote(binary), "wait", "pr", positional[0]]
        if let repo { cmd += ["--repo", repo] }
        var line = cmd.joined(separator: " ")
        if dups == 1 { line += " 2>&1" }
        for t in tails { line += " | " + t.joined(separator: " ") }
        return line
    }

    /// A shell loop (or sleep) around a GitHub status request: what burns the shared API quota.
    public static func isPollingLoop(_ command: String) -> Bool {
        let c = command.lowercased()
        let asks = ["gh run view", "gh run list", "gh pr checks", "gh pr view", "gh api"].contains { c.contains($0) } && (!c.contains("gh api") || c.contains("actions/runs") || c.contains("check-runs") || c.contains("/commits/"))
        guard asks, !c.contains("waitboard wait") else { return false }
        let looped = c.range(of: #"(^|[\s;&|(])(until|while|for)\s"#, options: .regularExpression) != nil || c.range(of: #"(^|[\s;&|(])sleep\s"#, options: .regularExpression) != nil
        return looped
    }

    public static let nudge = "That command polls GitHub from a shell loop and spends the account's shared API quota. Next time wait with `waitboard wait <run-id> [--repo owner/name]` (or `waitboard wait pr <number>`, `waitboard wait --sha <sha>`): it reads WaitBoard's local state instead of calling the API."

    // MARK: hook entry points

    static func parse(_ input: Data) -> (command: String, toolInput: [String: Any])? {
        guard let obj = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
              (obj["tool_name"] as? String).map({ $0 == "Bash" }) ?? true,
              let ti = obj["tool_input"] as? [String: Any], let cmd = ti["command"] as? String else { return nil }
        return (cmd, ti)
    }

    /// JSON for stdout of a PreToolUse hook, or nil to print nothing.
    public static func pre(input: Data, mode: HookMode, binary: String = "waitboard") -> String? {
        guard mode == .wrap, let (cmd, ti) = parse(input), let new = rewrite(command: cmd, binary: binary) else { return nil }
        var updated = ti
        updated["command"] = new
        let out: [String: Any] = ["hookSpecificOutput": [
            "hookEventName": "PreToolUse", "permissionDecision": "allow",
            "permissionDecisionReason": "rewritten to waitboard wait (reads WaitBoard's state instead of polling the GitHub API)", "updatedInput": updated]]
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.withoutEscapingSlashes, .sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// JSON for stdout of a PostToolUse hook, or nil.
    public static func post(input: Data, mode: HookMode) -> String? {
        guard mode != .off, let (cmd, _) = parse(input), isPollingLoop(cmd) else { return nil }
        let out: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PostToolUse", "additionalContext": nudge]]
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.withoutEscapingSlashes, .sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
