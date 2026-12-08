import Foundation

/// The jobs workers do with a skill. Each user picks which of their own skills does each one (Setup → Skills,
/// or `cond skills`); left unset, the skill bundled in this repo's skills/ is used.
public enum SkillRole: String, CaseIterable {
    case dev, review, investigate, logs

    /// Key in ~/.conductor/workspace.json.
    public var key: String { rawValue + "Skill" }
    public var defaultName: String {
        switch self {
        case .dev: return "dev"
        case .review: return "pr-review"
        case .investigate: return "investigate"
        case .logs: return "search-aws-logs"
        }
    }
    public var title: String {
        switch self {
        case .dev: return "Ticket work"
        case .review: return "PR review"
        case .investigate: return "Investigate"
        case .logs: return "Log search"
        }
    }
    /// What the skill is given, so a user knows what theirs must accept.
    public var help: String {
        switch self {
        case .dev: return "Runs as `/<skill> KEY` on a Jira ticket: branch, change, build check, commit, PR."
        case .review: return "Runs as `/<skill> <PR link> [KEY] [--dry-run] [--jira]` and posts one review comment."
        case .investigate: return "Runs as `/<skill> <question>`, read-only, and ends with a findings report."
        case .logs: return "Optional. Used for log-search jobs; its own scripts are allowed to run."
        }
    }
    /// A role whose skill may be missing without anything being broken.
    public var optional: Bool { self == .logs }
}

public struct SkillInfo {
    /// What follows the slash: `name`, or `plugin:name` for a plugin's skill.
    public let name: String
    public let dir: URL
    public let description: String
    /// "yours" (~/.claude/skills) or "plugin <name>".
    public let source: String
    public var json: [String: Any] { ["name": name, "desc": description, "source": source] }
}

public enum Skills {
    static var claude: URL { Paths.home.appendingPathComponent(".claude") }

    /// Every skill Claude Code loads for this user: ~/.claude/skills, then the skills of enabled plugins.
    public static func available() -> [SkillInfo] {
        var out = scan(claude.appendingPathComponent("skills"), prefix: nil, source: "yours")
        let fm = FileManager.default
        guard let d = try? Data(contentsOf: claude.appendingPathComponent("plugins/installed_plugins.json")),
              let plugins = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["plugins"] as? [String: Any] else { return out }
        let settings = (try? Data(contentsOf: claude.appendingPathComponent("settings.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let enabled = settings?["enabledPlugins"] as? [String: Bool] ?? [:]
        for (id, v) in plugins.sorted(by: { $0.key < $1.key }) where enabled[id] != false {
            let plugin = String(id.split(separator: "@").first ?? Substring(id))
            guard let path = (v as? [[String: Any]])?.last?["installPath"] as? String else { continue }
            let dir = URL(fileURLWithPath: path).appendingPathComponent("skills")
            if fm.fileExists(atPath: dir.path) { out += scan(dir, prefix: plugin, source: "plugin \(plugin)") }
        }
        return out
    }

    /// Skill folders under `root` (each holding a SKILL.md); the name comes from its front matter, else the folder.
    static func scan(_ root: URL, prefix: String?, source: String) -> [SkillInfo] {
        let fm = FileManager.default
        let dirs = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
        return dirs.compactMap { dir in
            let md = dir.appendingPathComponent("SKILL.md")
            guard let text = try? String(contentsOf: md, encoding: .utf8) else { return nil }
            let fmatter = frontMatter(text)
            let base = fmatter["name"].flatMap { $0.isEmpty ? nil : $0 } ?? dir.lastPathComponent
            return SkillInfo(name: prefix.map { "\($0):\(base)" } ?? base, dir: dir,
                             description: String((fmatter["description"] ?? "").prefix(160)), source: source)
        }
    }

    /// `key: value` pairs of the leading `---` block (folded `>` / `|` values joined onto one line).
    static func frontMatter(_ text: String) -> [String: String] {
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }
        var out: [String: String] = [:], current: String?
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            if let c = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t") {
                let k = String(line[..<c]).trimmingCharacters(in: .whitespaces)
                var v = String(line[line.index(after: c)...]).trimmingCharacters(in: .whitespaces)
                if [">", "|", ">-", "|-"].contains(v) { v = "" }
                if v.count >= 2, let f = v.first, f == v.last, f == "\"" || f == "'" { v = String(v.dropFirst().dropLast()) }
                out[k] = v; current = k
            } else if let k = current {
                let t = line.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { out[k] = (out[k]!.isEmpty ? "" : out[k]! + " ") + t }
            }
        }
        return out
    }

    public static func find(_ name: String, in list: [SkillInfo]? = nil) -> SkillInfo? {
        let n = name.hasPrefix("/") ? String(name.dropFirst()) : name
        return (list ?? available()).first { $0.name == n }
    }

    /// The skill name chosen for a role (without the slash).
    public static func chosen(_ role: SkillRole) -> String {
        Workspace.string(role.key) ?? role.defaultName
    }

    /// `/name`, ready to start a prompt with.
    public static func slash(_ role: SkillRole) -> String { "/" + chosen(role) }

    /// Choose `name` for `role`; empty or "default" goes back to the bundled skill. The skill must exist.
    public static func set(_ role: SkillRole, _ name: String) throws {
        var n = name.trimmingCharacters(in: .whitespaces)
        if n.hasPrefix("/") { n.removeFirst() }
        if n.isEmpty || n == "default" || n == role.defaultName { try Setup.updateWorkspace([role.key: ""]); return }
        guard find(n) != nil else {
            throw DBError(description: "No skill named \(n). Your skills are in ~/.claude/skills (plugin skills are plugin:name); `cond skills --list` shows them.")
        }
        try Setup.updateWorkspace([role.key: n])
    }

    /// Bash allow rules for the scripts inside a role's skill folder (log search runs its own query script).
    public static func scriptAllows(_ role: SkillRole) -> [String] {
        guard let s = find(chosen(role)) else { return [] }
        let fm = FileManager.default
        var out: [String] = []
        guard let e = fm.enumerator(at: s.dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return [] }
        for case let f as URL in e where (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            guard fm.isExecutableFile(atPath: f.path), f.lastPathComponent != "SKILL.md" else { continue }
            out.append("Bash(\(f.path):*)")
            if f.path.hasPrefix(Paths.home.path) { out.append("Bash(~\(f.path.dropFirst(Paths.home.path.count)):*)") }
        }
        return out
    }
}
