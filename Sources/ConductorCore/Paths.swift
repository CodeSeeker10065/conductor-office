import Foundation

/// Every file the hub owns lives under ~/.conductor.
public enum Paths {
    public static let home = FileManager.default.homeDirectoryForCurrentUser
    public static let root = home.appendingPathComponent(".conductor")
    public static let db = root.appendingPathComponent("conductor.db")
    public static let overlay = root.appendingPathComponent("unattended.md")
    public static let workers = root.appendingPathComponent("workers")
    public static let worktrees = root.appendingPathComponent("worktrees")

    /// Repo map: ~/.conductor/repo-map.json, falling back to the old auto-dev one.
    public static var repoMap: URL? {
        let own = root.appendingPathComponent("repo-map.json")
        if FileManager.default.fileExists(atPath: own.path) { return own }
        let old = home.appendingPathComponent(".claude/auto-dev/repo-map.json")
        return FileManager.default.fileExists(atPath: old.path) ? old : nil
    }

    public static let workersMcp = root.appendingPathComponent("workers.mcp.json")
    public static let calendarCache = root.appendingPathComponent("calendar.json")
    public static let prStatesCache = root.appendingPathComponent("prstates.json")
    /// Free-form notebook written in the office (plain text / markdown).
    public static let notebook = root.appendingPathComponent("notebook.md")
    public static let daemonPid = root.appendingPathComponent("daemon.pid")
    public static let daemonLog = root.appendingPathComponent("daemon.log")
    public static let conductorDir = root.appendingPathComponent("conductor")

    public static func workerDir(_ key: String) -> URL { workers.appendingPathComponent(key) }
    public static func jobInput(_ key: String) -> URL { workerDir(key).appendingPathComponent("input.md") }
    public static func report(_ key: String) -> URL { workerDir(key).appendingPathComponent("report.md") }
    /// A short plain-language version of report.md (written once, by `ReportSummary`).
    public static func reportSummary(_ key: String) -> URL { workerDir(key).appendingPathComponent("summary.md") }
    /// The conductor chat (session id) that started this job, so "Discuss in chat" goes back to it.
    public static func originThread(_ key: String) -> URL { workerDir(key).appendingPathComponent("origin-thread") }

    /// Is the hub daemon alive? (pid file + signal 0)
    public static var daemonAlive: Bool {
        guard let s = try? String(contentsOf: daemonPid, encoding: .utf8),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return kill(pid, 0) == 0
    }
    public static func stream(_ key: String) -> URL { workerDir(key).appendingPathComponent("stream.jsonl") }
    public static func context(_ key: String) -> URL { workerDir(key).appendingPathComponent("context.md") }
    public static func supervisorLog(_ key: String) -> URL { workerDir(key).appendingPathComponent("supervisor.log") }
    public static func worktree(_ key: String) -> URL { worktrees.appendingPathComponent(key) }

    public static func ensure() throws {
        for d in [root, workers, worktrees] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    public static func expandTilde(_ p: String) -> String {
        p.hasPrefix("~") ? home.path + p.dropFirst() : p
    }
}

/// Per-user workspace settings: ~/.conductor/workspace.json, installed by build-app.sh from
/// config/workspace.json (copy config/workspace.example.json to start). Keeps team-specific
/// names (Jira site, GitHub owner, AWS profile) out of the code.
public enum Workspace {
    static var values: [String: Any] {
        guard let data = try? Data(contentsOf: Paths.root.appendingPathComponent("workspace.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }
    static func string(_ key: String) -> String? {
        guard let v = values[key] as? String, !v.isEmpty else { return nil }
        return v
    }
    /// AWS profile the log-search job may pass as AWS_PROFILE=… (nil: plain `aws logs` only).
    public static var awsProfile: String? { string("awsProfile") }
}
