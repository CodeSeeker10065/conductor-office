import Foundation

/// One parsed item from `claude -p --output-format stream-json --verbose`.
public enum StreamItem {
    case session(String)
    case text(String)
    case toolUse(id: String, name: String, input: [String: Any])
    case toolResult(id: String, text: String, isError: Bool)
    case result(text: String, sessionId: String?, cost: Double, tokens: Int, isError: Bool)
}

public enum StreamParser {
    public static func parse(_ line: String) -> [StreamItem] {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return [] }
        switch type {
        case "system":
            if obj["subtype"] as? String == "init", let sid = obj["session_id"] as? String { return [.session(sid)] }
        case "assistant":
            let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            return content.compactMap { c in
                switch c["type"] as? String {
                case "text": return (c["text"] as? String).map { .text($0) }
                case "tool_use":
                    return .toolUse(id: c["id"] as? String ?? "", name: c["name"] as? String ?? "?",
                                    input: c["input"] as? [String: Any] ?? [:])
                default: return nil
                }
            }
        case "user":
            let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            return content.compactMap { c in
                guard c["type"] as? String == "tool_result" else { return nil }
                var text = ""
                if let s = c["content"] as? String { text = s }
                else if let arr = c["content"] as? [[String: Any]] {
                    text = arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
                }
                return .toolResult(id: c["tool_use_id"] as? String ?? "", text: text,
                                   isError: c["is_error"] as? Bool ?? false)
            }
        case "result":
            let usage = obj["usage"] as? [String: Any] ?? [:]
            let tokens = ["input_tokens", "output_tokens", "cache_creation_input_tokens"]
                .reduce(0) { $0 + (usage[$1] as? Int ?? 0) }
            return [.result(text: obj["result"] as? String ?? "", sessionId: obj["session_id"] as? String,
                            cost: obj["total_cost_usd"] as? Double ?? 0, tokens: tokens,
                            isError: obj["is_error"] as? Bool ?? false)]
        default: break
        }
        return []
    }

    /// Short human description of a tool call, used by the live feed and stage notes.
    public static func describe(name: String, input: [String: Any]) -> String {
        func s(_ k: String) -> String { input[k] as? String ?? "" }
        switch name {
        case "Bash": return "$ " + oneLine(s("command"), 140)
        case "Read", "Edit", "Write", "MultiEdit", "NotebookEdit":
            return "\(name) \(shortPath(s("file_path")))"
        case "Grep": return "Grep \(oneLine(s("pattern"), 60))"
        case "Glob": return "Glob \(oneLine(s("pattern"), 60))"
        case "Skill": return "Skill /\(s("skill")) \(s("args"))"
        case "Agent", "Task":
            return "Agent [\(s("subagent_type").isEmpty ? "general" : s("subagent_type"))] \(oneLine(s("description"), 80))"
        case "TodoWrite": return "Updated the todo list"
        default:
            if name.hasPrefix("mcp__") {
                let parts = name.split(separator: "_", omittingEmptySubsequences: true)
                return "MCP \(parts.dropFirst().joined(separator: " "))"
            }
            return name
        }
    }

    public static func oneLine(_ s: String, _ max: Int) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ⏎ ")
        return flat.count > max ? String(flat.prefix(max)) + "…" : flat
    }

    public static func shortPath(_ p: String) -> String {
        let parts = p.split(separator: "/")
        return parts.count > 3 ? "…/" + parts.suffix(3).joined(separator: "/") : p
    }
}

/// Final line contract from the unattended overlay: `AUTO-RESULT: KEY | status | detail`.
public struct AutoResult {
    public enum Status: String { case prOpened = "pr-opened", awaitingBa = "awaiting-ba", blocked, failed, report }
    public var status: Status
    public var detail: String

    public static func find(in text: String) -> AutoResult? {
        for line in text.split(separator: "\n").reversed() {
            let l = line.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            guard l.hasPrefix("AUTO-RESULT:") else { continue }
            let parts = l.dropFirst("AUTO-RESULT:".count).split(separator: "|", maxSplits: 2)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2, let st = Status(rawValue: parts[1]) else { continue }
            return AutoResult(status: st, detail: parts.count > 2 ? parts[2] : "")
        }
        return nil
    }
}

public enum Patterns {
    public static let prURL = try! NSRegularExpression(
        pattern: #"https://(github\.com/[^\s"'<>)]+/pull/\d+|[^\s"'<>)]*gitlab[^\s"'<>)]*/-/merge_requests/\d+)"#)
    public static let jiraSummary = try! NSRegularExpression(pattern: #""summary"\s*:\s*"((?:[^"\\]|\\.)*)""#)
    public static let build = try! NSRegularExpression(pattern:
        #"(gradlew?\b|mvnw?\b|\bmvn\b|flutter (build|analyze|test)|dart (analyze|test)|\b(npm|yarn|pnpm) (run )?(build|test|lint)|xcodebuild|swift build|pod install|php artisan test|phpunit|go build|cargo build|tsc\b)"#)

    public static func first(_ re: NSRegularExpression, in s: String, group: Int = 0) -> String? {
        guard let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range(at: group), in: s) else { return nil }
        return String(s[r])
    }
}
