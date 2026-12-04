import Foundation

/// "Someone is working on the hub itself": edits to Conductor's source or config, `cond config`, or a rebuild.
/// The office shows it as a technician who carries a ladder in and fixes things around the floor.
/// State is one small JSON file (no SQLite) so the edit hook stays cheap.
public enum Maintenance {
    public static let file = Paths.root.appendingPathComponent("maintenance.json")
    /// Where `scripts/build-app.sh` last ran from (the Conductor checkout).
    public static let sourceFile = Paths.root.appendingPathComponent("source-root")
    /// The technician leaves this long after the last change.
    public static let linger: Double = 180
    /// A manual `cond maint on` session ends by itself after this long without changes.
    public static let manualIdle: Double = 1800

    public static var sourceRoot: String {
        let saved = (try? String(contentsOf: sourceFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (saved?.isEmpty == false ? saved! : Paths.home.appendingPathComponent("Documents/Conductor").path)
    }

    static func load() -> [String: Any] {
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    static func save(_ d: [String: Any]) {
        try? FileManager.default.createDirectory(at: Paths.root, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: d) { try? data.write(to: file, options: .atomic) }
    }

    static func isActive(_ d: [String: Any], now: Double) -> Bool {
        let last = d["last"] as? Double ?? 0
        if let off = d["off"] as? Double, off >= last { return false }
        if d["manual"] as? Bool == true { return now - last < manualIdle }
        return now - last < linger
    }

    /// Which part of the office a change belongs to. The page maps these names to places on the floor.
    public static func spot(for name: String) -> String {
        let n = name.lowercased()
        // First match wins, so the broad "config" (a `cond config` change) comes last.
        let table: [(String, [String])] = [
            ("desk", ["supervisor", "workers.swift", "stream.swift", "unattended"]),
            ("express", ["recipes", "job"]),
            ("shipped", ["snapshot", "jira.swift", "prstates"]),
            ("glass", ["chat.swift", "conductor.md", "conductoroffice"]),
            ("board", ["plan.md", "readme", "repo-map", "cond/main.swift"]),
            ("rack", ["daemon", "db.swift", "store.swift", "paths.swift", "package.swift", "build-app", "env.json",
                      "launchd", "maintenance", "workers.mcp", "config"]),
        ]
        for (spot, keys) in table where keys.contains(where: { n.contains($0) }) { return spot }
        return "any" // office.html and everything else: wander around and fix bits here and there
    }

    /// Record a change. Starts a visit when none is going on, and returns true in that case.
    @discardableResult
    public static func touch(_ path: String, what: String? = nil, manual: Bool? = nil) -> Bool {
        let now = Date().timeIntervalSince1970
        var d = load()
        let wasActive = isActive(d, now: now)
        if !wasActive { d = ["since": now, "changes": 0] }
        let short = shortName(path)
        d["last"] = now
        d["file"] = short
        d["spot"] = spot(for: short)
        d["what"] = what ?? "Editing \(short)"
        d["changes"] = (d["changes"] as? Int ?? 0) + 1
        if let manual { d["manual"] = manual }
        d["off"] = nil
        save(d)
        return !wasActive
    }

    /// End the visit now (the technician packs up and leaves).
    public static func stop() {
        var d = load()
        d["off"] = Date().timeIntervalSince1970
        d["manual"] = false
        save(d)
    }

    /// The current visit for the office snapshot, or nil when nobody is working on the hub.
    public static func current(now: Double = Date().timeIntervalSince1970) -> [String: Any]? {
        let d = load()
        guard isActive(d, now: now) else { return nil }
        var out = d
        out["active"] = true
        let last = d["last"] as? Double ?? now
        out["leavesAt"] = (d["manual"] as? Bool == true) ? last + manualIdle : last + linger
        return out
    }

    static func shortName(_ path: String) -> String {
        guard path.contains("/") else { return path }
        let root = sourceRoot + "/"
        if path.hasPrefix(root) {
            let rel = String(path.dropFirst(root.count))
            let parts = rel.split(separator: "/")
            return parts.count > 2 ? parts.suffix(2).joined(separator: "/") : rel
        }
        return (path as NSString).lastPathComponent
    }

    /// Is this edited file part of the hub (its source tree or its config in ~/.conductor)?
    public static func isHubFile(_ path: String) -> Bool {
        let p = (path as NSString).standardizingPath
        let root = sourceRoot + "/"
        if p.hasPrefix(root) {
            let rel = p.dropFirst(root.count)
            return !rel.hasPrefix(".build/") && !rel.hasPrefix(".git/") && !rel.hasPrefix(".swiftpm/")
        }
        let cfg = Paths.root.path + "/"
        if p.hasPrefix(cfg) {
            let name = String(p.dropFirst(cfg.count))
            return ["repo-map.json", "unattended.md", "conductor.md", "workers.mcp.json"].contains(name)
        }
        return false
    }
}
