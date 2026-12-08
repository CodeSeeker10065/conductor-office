import Foundation
import CryptoKit

/// First-run setup, shared by `cond setup` and the office's Setup window. It checks each thing a worker
/// needs and fixes what it can itself (Jira connection, workspace values, repo map, installed prompts).
/// Logins that belong to other tools (Claude Code, gh, glab, the workers' Jira MCP) are never handled
/// here: the check names the tool's own login command, and the caller runs it in a terminal.
public enum Setup {
    public struct Item {
        public let id: String       // claude · git · jira · workersJira · repos · skills · hub
        public let title: String
        public let ok: Bool
        public let detail: String
        /// Shell command that fixes it (a login, an install), run by the user in Terminal. nil: fixed in the UI.
        public let fix: String?
        public var json: [String: Any] { ["id": id, "title": title, "ok": ok, "detail": detail, "fix": fix ?? ""] }
    }

    public static let order = ["claude", "git", "jira", "workersJira", "repos", "skills", "hub"]
    public static let tokenPage = "https://id.atlassian.com/manage-profile/security/api-tokens"
    static let hubLabel = "com.conductoroffice.hub"

    // MARK: running other tools

    /// Environment for child tools: the shell environment build-app.sh saved, plus the usual bin folders
    /// (an app opened from Finder has a bare PATH).
    public static var toolEnv: [String: String] {
        var env = ProcessInfo.processInfo.environment
        if let d = try? Data(contentsOf: Paths.root.appendingPathComponent("env.json")),
           let saved = try? JSONSerialization.jsonObject(with: d) as? [String: String] { env.merge(saved) { _, new in new } }
        let extra = ["\(Paths.home.path)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        return env
    }

    /// Run a tool; nil when it isn't installed. Output is stdout + stderr.
    static func run(_ args: [String], timeout: TimeInterval = 20) -> (status: Int32, out: String)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        p.environment = toolEnv
        p.currentDirectoryURL = Paths.home
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let done = DispatchSemaphore(value: 0)
        var data = Data()
        DispatchQueue.global().async { data = pipe.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return (124, "timed out") }
        p.waitUntilExit()
        if p.terminationStatus == 127 { return nil }   // env: command not found
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // MARK: checks

    /// Every check, run in parallel. `skip` leaves some out (the workers' Jira check starts Claude Code, ~5–10 s).
    public static func check(skip: Set<String> = []) -> [Item] {
        let ids = order.filter { !skip.contains($0) }
        var out = [String: Item]()
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: ids.count) { i in
            let item = checkOne(ids[i])
            lock.lock(); out[ids[i]] = item; lock.unlock()
        }
        return ids.compactMap { out[$0] }
    }

    public static func checkOne(_ id: String) -> Item {
        switch id {
        case "claude": return checkClaude()
        case "git": return checkGitHosts()
        case "jira": return checkJira()
        case "workersJira": return checkWorkersJira()
        case "repos": return checkRepos()
        case "skills": return checkSkills()
        default: return checkHub()
        }
    }

    static func checkClaude() -> Item {
        let title = "Claude Code"
        guard let r = run(["claude", "auth", "status"]) else {
            return Item(id: "claude", title: title, ok: false,
                        detail: "Not installed. Install it from claude.com/claude-code, then check again.", fix: nil)
        }
        let obj = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any]
        let ok = obj?["loggedIn"] as? Bool ?? false
        let who = obj?["email"] as? String ?? ""
        return Item(id: "claude", title: title, ok: ok,
                    detail: ok ? (who.isEmpty ? "Logged in" : "Logged in as \(who)") : "Not logged in",
                    fix: ok ? nil : "claude auth login")
    }

    /// Which of the user's skills workers run for each role; a chosen skill that's gone is a problem.
    static func checkSkills() -> Item {
        let list = Skills.available()
        var parts: [String] = [], missing: [String] = []
        for r in SkillRole.allCases {
            let n = Skills.chosen(r)
            if Skills.find(n, in: list) != nil { parts.append("\(r.title) /\(n)") }
            else if r.optional && n == r.defaultName { parts.append("\(r.title): none") }
            else { missing.append("/\(n) (\(r.title))") }
        }
        let ok = missing.isEmpty
        return Item(id: "skills", title: "Skills", ok: ok,
                    detail: ok ? parts.joined(separator: " · ") + ". Choose any skill of yours for each."
                               : "Not installed: \(missing.joined(separator: ", ")). Choose one of your skills instead.",
                    fix: nil)
    }

    static func checkGitHosts() -> Item {
        let gh = run(["gh", "auth", "status"]), gl = run(["glab", "auth", "status"])
        func state(_ r: (status: Int32, out: String)?) -> String { r == nil ? "not installed" : r!.status == 0 ? "logged in" : "not logged in" }
        let ok = gh?.status == 0 || gl?.status == 0
        var fix: String?
        if !ok { fix = gh != nil ? "gh auth login --web" : gl != nil ? "glab auth login" : "brew install gh && gh auth login --web" }
        return Item(id: "git", title: "GitHub / GitLab", ok: ok,
                    detail: "GitHub (gh): \(state(gh)) · GitLab (glab): \(state(gl))" + (ok ? "" : ". Workers open PRs with these, so log in to the one your repos use."),
                    fix: fix)
    }

    static func checkJira() -> Item {
        guard let cfg = JiraConfig.load() else {
            return Item(id: "jira", title: "Jira", ok: false, detail: "Not connected yet: your site, email and an API token.", fix: nil)
        }
        let host = URL(string: cfg.site)?.host ?? cfg.site
        do {
            let me = try Jira.myself(cfg)
            return Item(id: "jira", title: "Jira", ok: true, detail: "\(me["displayName"] as? String ?? cfg.email) on \(host)", fix: nil)
        } catch {
            return Item(id: "jira", title: "Jira", ok: false, detail: "Can't sign in to \(host): \(String(describing: error).prefix(140))", fix: nil)
        }
    }

    /// The workers reach Jira through the Atlassian MCP server with their own (one-time) login. Start a headless
    /// Claude Code with only that server and read its startup event, which reports the server's status; it is
    /// stopped right there, before it does any work.
    static func checkWorkersJira() -> Item {
        let title = "Workers' Jira login"
        ensureWorkersMcp()
        let login = "cd \(shellQuote(Paths.root.path)) && claude --strict-mcp-config --mcp-config \(shellQuote(Paths.workersMcp.path))"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["claude", "-p", "ok", "--strict-mcp-config", "--mcp-config", Paths.workersMcp.path,
                       "--output-format", "stream-json", "--verbose", "--tools", ""]
        p.environment = toolEnv
        p.currentDirectoryURL = Paths.root
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch {
            return Item(id: "workersJira", title: title, ok: false, detail: "Needs Claude Code first.", fix: nil)
        }
        let done = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var buf = Data(), status: String?
        pipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            lock.lock(); defer { lock.unlock() }
            if chunk.isEmpty { h.readabilityHandler = nil; done.signal(); return }
            buf.append(chunk)
            while let nl = buf.firstIndex(of: 10) {
                let line = buf[buf.startIndex..<nl]; buf.removeSubrange(buf.startIndex...nl)
                guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], obj["subtype"] as? String == "init" else { continue }
                let servers = obj["mcp_servers"] as? [[String: Any]] ?? []
                status = servers.first { $0["name"] as? String == "jira" }?["status"] as? String ?? "missing"
                h.readabilityHandler = nil; done.signal(); return
            }
        }
        _ = done.wait(timeout: .now() + 45)
        if p.isRunning { p.terminate() }
        lock.lock(); let s = status; lock.unlock()
        switch s {
        case "connected"?:
            return Item(id: "workersJira", title: title, ok: true, detail: "Connected", fix: nil)
        case nil:
            return Item(id: "workersJira", title: title, ok: false, detail: "Claude Code didn't start in time. Check again.", fix: nil)
        default:
            return Item(id: "workersJira", title: title, ok: false,
                        detail: "One-time login (status: \(s!)). In the Terminal that opens, type /mcp, choose jira, then Authenticate. Quit it when the browser says you're done.",
                        fix: login)
        }
    }

    static func checkRepos() -> Item {
        let map = repoMap()
        let missing = map.values.flatMap { $0 }.compactMap { $0["path"] as? String }
            .filter { !FileManager.default.fileExists(atPath: Paths.expandTilde($0)) }
        if map.isEmpty {
            return Item(id: "repos", title: "Your repos", ok: false, detail: "No repos yet. Find them so workers know where each Jira project's code lives.", fix: nil)
        }
        let keys = map.keys.sorted()
        let names = keys.prefix(6).joined(separator: ", ") + (keys.count > 6 ? " +\(keys.count - 6)" : "")
        let total = map.values.reduce(0) { $0 + $1.count }
        // Red only when no mapped folder exists at all; a stale entry for an old project is a warning.
        let ok = missing.count < total
        var detail = "\(keys.count) Jira project\(keys.count == 1 ? "" : "s"): \(names)"
        if !missing.isEmpty { detail += (ok ? " · " : "") + "Folder\(missing.count == 1 ? "" : "s") not found: \(missing.prefix(3).joined(separator: ", "))" + (ok ? " (workers on those projects will fail)" : "") }
        return Item(id: "repos", title: "Your repos", ok: ok, detail: detail, fix: nil)
    }

    static func checkHub() -> Item {
        let ok = Paths.daemonAlive
        let plist = Paths.home.appendingPathComponent("Library/LaunchAgents/\(hubLabel).plist")
        let fix = FileManager.default.fileExists(atPath: plist.path)
            ? "launchctl kickstart -k gui/$(id -u)/\(hubLabel)"
            : sourceRoot.map { "cd \(shellQuote($0)) && ./scripts/build-app.sh" }
        return Item(id: "hub", title: "Hub", ok: ok,
                    detail: ok ? "Running: it starts workers and picks up queued tickets" : "Not running. Nothing gets picked up until it is.",
                    fix: ok ? nil : fix)
    }

    // MARK: Jira

    /// Check the credentials, save them (~/.conductor/jira.json, readable only by you), and fill the Jira site
    /// and cloudId into the workspace. Returns your Jira display name.
    @discardableResult
    public static func connectJira(site: String, email: String, token: String) throws -> String {
        var cfg = JiraConfig(baseURL: site.trimmingCharacters(in: .whitespacesAndNewlines),
                             email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                             token: token.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !cfg.baseURL.isEmpty, !cfg.email.isEmpty, !cfg.token.isEmpty else {
            throw DBError(description: "Fill in the site, your email and the API token.")
        }
        cfg.baseURL = cfg.site
        if URL(string: cfg.site)?.host?.contains(".") != true { cfg.baseURL = "https://\(site.trimmingCharacters(in: .whitespaces)).atlassian.net" }
        let me: [String: Any]
        do { me = try Jira.myself(cfg) } catch {
            let s = String(describing: error)
            if s.contains(" 401") || s.contains(" 403") { throw DBError(description: "Jira didn't accept that email and token.") }
            throw DBError(description: "Couldn't reach \(cfg.site): \(s.prefix(120))")
        }
        try cfg.save()
        var ws = ["jiraSite": URL(string: cfg.site)?.host ?? ""]
        if let id = cloudId(cfg.site) { ws["jiraCloudId"] = id }
        try updateWorkspace(ws)
        _ = try? render()
        return me["displayName"] as? String ?? cfg.email
    }

    /// Jira Cloud's site id, from the site's public tenant_info endpoint.
    static func cloudId(_ site: String) -> String? {
        guard let url = URL(string: site + "/_edge/tenant_info") else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var id: String?
        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 15)) { data, _, _ in
            id = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["cloudId"] as? String
            sem.signal()
        }.resume()
        sem.wait()
        return id
    }

    // MARK: workspace + installed prompts

    /// The Conductor checkout this build came from (written by build-app.sh).
    public static var sourceRoot: String? {
        (try? String(contentsOf: Paths.root.appendingPathComponent("source-root"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var workspaceFile: URL { Paths.root.appendingPathComponent("workspace.json") }

    /// ~/.conductor/workspace.json, else the checkout's config/workspace.json (an install that predates the first).
    public static func workspace() -> [String: Any] {
        let files = [workspaceFile] + (sourceRoot.map { [URL(fileURLWithPath: $0).appendingPathComponent("config/workspace.json")] } ?? [])
        for f in files {
            if let d = try? Data(contentsOf: f), let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { return obj }
        }
        return [:]
    }

    /// Merge values into ~/.conductor/workspace.json, and into the checkout's config/workspace.json
    /// (which build-app.sh copies over it) so a rebuild keeps them.
    public static func updateWorkspace(_ changes: [String: String]) throws {
        try Paths.ensure()
        var ws = workspace()
        for k in ["jiraSite", "jiraCloudId", "githubOwner", "awsProfile"] where ws[k] == nil { ws[k] = "" }
        for (k, v) in changes { ws[k] = v }
        let data = try JSONSerialization.data(withJSONObject: ws, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: workspaceFile, options: .atomic)
        if let root = sourceRoot {
            let cfgDir = URL(fileURLWithPath: root).appendingPathComponent("config")
            if FileManager.default.fileExists(atPath: cfgDir.path) {
                try? data.write(to: cfgDir.appendingPathComponent("workspace.json"), options: .atomic)
            }
        }
    }

    static func ensureWorkersMcp() {
        guard !FileManager.default.fileExists(atPath: Paths.workersMcp.path) else { return }
        try? Paths.ensure()
        try? #"{"mcpServers":{"jira":{"type":"http","url":"https://mcp.atlassian.com/v2/mcp"}}}"#
            .write(to: Paths.workersMcp, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Paths.workersMcp.path)
    }

    static var installedFile: URL { Paths.root.appendingPathComponent("installed-skills.json") }

    static func sha(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }

    /// Fill the workspace values into the checkout's prompts (config/*.md → ~/.conductor) and its skills and
    /// agents (→ ~/.claude). A skill or agent you already have is kept, unless Conductor installed it and you
    /// haven't changed it since (then it's refreshed); `overwrite` replaces them all. Returns one line per item.
    @discardableResult
    public static func render(overwrite: Bool = false) throws -> [String] {
        guard let root = sourceRoot.map({ URL(fileURLWithPath: $0) }) else {
            throw DBError(description: "Don't know where the Conductor checkout is. Run ./scripts/build-app.sh once.")
        }
        let ws = workspace()
        func v(_ k: String) -> String { ws[k] as? String ?? "" }
        let vals = ["JIRA_SITE": v("jiraSite"), "JIRA_CLOUD_ID": v("jiraCloudId"), "GITHUB_OWNER": v("githubOwner")]
        func fill(_ s: String, _ d: [String: String]? = nil) -> String {
            (d ?? vals).reduce(s) { $0.replacingOccurrences(of: "{{\($1.key)}}", with: $1.value) }
        }
        let fm = FileManager.default
        try Paths.ensure()

        var promptVals = vals
        promptVals["CLAUDE_MEMORY_INDEX"] = "~/.claude/projects/" + Paths.home.path.replacingOccurrences(of: "/", with: "-") + "/memory/MEMORY.md"
        for f in ["unattended.md", "conductor.md"] {
            if let s = try? String(contentsOf: root.appendingPathComponent("config/\(f)"), encoding: .utf8) {
                // Write only on change: the office tells old chats their prompt changed by comparing mtimes.
                let dst = Paths.root.appendingPathComponent(f), text = fill(s, promptVals)
                if (try? String(contentsOf: dst, encoding: .utf8)) != text { try text.write(to: dst, atomically: true, encoding: .utf8) }
            }
        }

        var installed = ((try? Data(contentsOf: installedFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]) ?? [:]
        let claude = Paths.home.appendingPathComponent(".claude")
        var lines: [String] = []

        /// Install one unit (a skill folder or an agent file): files maps target path → rendered text.
        func install(_ label: String, _ target: URL, _ files: [(URL, String)]) {
            if fm.fileExists(atPath: target.path) && !overwrite {
                // Ours and untouched? Every file we wrote must still have the content we wrote.
                let ours = files.allSatisfy { dst, _ in
                    guard let rec = installed[dst.path], let cur = try? String(contentsOf: dst, encoding: .utf8) else { return false }
                    return sha(cur) == rec
                }
                if !ours { lines.append("  \(label): kept yours"); return }
            }
            for (dst, text) in files {
                try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? text.write(to: dst, atomically: true, encoding: .utf8)
                installed[dst.path] = sha(text)
            }
            lines.append("  \(label): installed")
        }

        let skills = root.appendingPathComponent("skills")
        for dir in ((try? fm.contentsOfDirectory(at: skills, includingPropertiesForKeys: [.isDirectoryKey])) ?? []).sorted(by: { $0.path < $1.path }) {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let target = claude.appendingPathComponent("skills/\(dir.lastPathComponent)")
            var files: [(URL, String)] = []
            if let e = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) {
                for case let f as URL in e where (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    guard let s = try? String(contentsOf: f, encoding: .utf8) else { continue }
                    let rel = f.path.dropFirst(dir.path.count + 1)
                    files.append((target.appendingPathComponent(String(rel)), fill(s)))
                }
            }
            install("skill \(dir.lastPathComponent)", target, files)
        }
        let agents = root.appendingPathComponent("agents")
        for f in ((try? fm.contentsOfDirectory(at: agents, includingPropertiesForKeys: nil)) ?? []).sorted(by: { $0.path < $1.path })
        where f.pathExtension == "md" {
            guard let s = try? String(contentsOf: f, encoding: .utf8) else { continue }
            let target = claude.appendingPathComponent("agents/\(f.lastPathComponent)")
            install("agent \(f.deletingPathExtension().lastPathComponent)", target, [(target, fill(s))])
        }
        if let d = try? JSONSerialization.data(withJSONObject: installed, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: installedFile, options: .atomic)
        }
        return lines
    }

    // MARK: repos

    static var ownRepoMap: URL { Paths.root.appendingPathComponent("repo-map.json") }

    public static func repoMap() -> [String: [[String: Any]]] {
        guard let url = Paths.repoMap, let d = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return obj.compactMapValues { $0 as? [[String: Any]] }
    }

    /// Folders a developer usually keeps checkouts in.
    static var scanRoots: [URL] {
        ["Documents", "Developer", "Projects", "projects", "code", "Code", "src", "work", "Work", "repos", "git", "GitHub",
         "StudioProjects", "AndroidStudioProjects", "IdeaProjects", "Desktop"]
            .map { Paths.home.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func findRepos() -> [URL] {
        let skip: Set<String> = ["node_modules", ".build", "build", "Pods", "DerivedData", "vendor", "dist", "Library", ".venv", "venv", "target"]
        var found: [URL] = [], seen = Set<String>()
        for root in scanRoots {
            guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in e {
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                if e.level > 3 || skip.contains(url.lastPathComponent) { e.skipDescendants(); continue }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path, isDirectory: &isDir) {
                    // A .git file is a linked worktree (often a worker's); only the main checkout counts.
                    if !isDir.boolValue { e.skipDescendants(); continue }
                    let real = url.resolvingSymlinksInPath().path
                    if seen.insert(real).inserted { found.append(url) }
                    e.skipDescendants()
                }
            }
        }
        return found
    }

    public struct RepoInfo {
        public let path: String, desc: String, targetBranch: String, remote: String
        public let keys: [String: Int]   // Jira project key → how often it shows up in branches and commits
    }

    static let keyPattern = try! NSRegularExpression(pattern: #"\b([A-Z][A-Z0-9]{1,9})-\d+\b"#)

    /// What a checkout is (for its description), its likely PR target branch, its remote, and the Jira project
    /// keys in its branch names and recent commit messages. nil: not a git repo.
    public static func inspect(_ path: String) -> RepoInfo? {
        let p = Paths.expandTilde(path)
        guard let refs = run(["git", "-C", p, "for-each-ref", "--format=%(refname:short)", "refs/heads", "refs/remotes"]), refs.status == 0 else { return nil }
        let log = run(["git", "-C", p, "log", "--all", "-n", "300", "--format=%s"])?.out ?? ""
        let text = refs.out + "\n" + log
        var keys: [String: Int] = [:]
        for m in keyPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let r = Range(m.range(at: 1), in: text) { keys[String(text[r]), default: 0] += 1 }
        }
        let branches = Set(refs.out.split(separator: "\n").map(String.init))
        var target = ""
        for b in ["develop", "dev", "development"] where branches.contains("origin/\(b)") { target = b; break }
        if target.isEmpty, let head = run(["git", "-C", p, "symbolic-ref", "--short", "refs/remotes/origin/HEAD"]), head.status == 0 {
            target = head.out.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "origin/", with: "")
        }
        if target.isEmpty { target = branches.contains("main") ? "main" : branches.contains("master") ? "master" : "" }
        let remote = run(["git", "-C", p, "remote", "get-url", "origin"])?.out.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fm = FileManager.default
        func has(_ f: String) -> Bool { fm.fileExists(atPath: p + "/" + f) }
        let kind = has("pubspec.yaml") ? "Flutter app" : has("Package.swift") ? "Swift package" : has("ios") && has("android") ? "mobile app"
            : has("build.gradle") || has("build.gradle.kts") ? "Android / Gradle project" : has("pom.xml") ? "Java (Maven) service"
            : has("package.json") ? "JavaScript / TypeScript project" : has("go.mod") ? "Go service" : has("pyproject.toml") || has("requirements.txt") ? "Python project" : "repo"
        let name = URL(fileURLWithPath: p).lastPathComponent
        let short = p.hasPrefix(Paths.home.path) ? "~" + p.dropFirst(Paths.home.path.count) : p
        return RepoInfo(path: short, desc: "\(name) (\(kind))", targetBranch: target, remote: remote, keys: keys)
    }

    /// Repo map suggestions: each checkout under your usual folders whose branches or commits name a Jira
    /// project's tickets. With Jira connected, only real project keys count, and `unmatched` lists the projects
    /// of your open tickets that no checkout matched (pick their folder by hand).
    public static func scanRepos() -> (suggestions: [[String: Any]], unmatched: [String]) {
        var projects: Set<String>? = nil, mine: [String] = []
        if let cfg = JiraConfig.load() {
            projects = try? Jira.projectKeys(cfg)
            mine = ((try? Jira.search(cfg)) ?? []).compactMap { ($0["key"] as? String)?.split(separator: "-").first.map(String.init) }
        }
        let repos = findRepos()
        var infos = [RepoInfo?](repeating: nil, count: repos.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: repos.count) { i in
            let info = inspect(repos[i].path)
            lock.lock(); infos[i] = info; lock.unlock()
        }
        let mapped = repoMap()
        func isMapped(_ key: String, _ path: String) -> Bool {
            (mapped[key] ?? []).contains { Paths.expandTilde($0["path"] as? String ?? "") == Paths.expandTilde(path) }
        }
        let mappedPaths = Set(mapped.values.flatMap { $0 }.compactMap { ($0["path"] as? String).map(Paths.expandTilde) })
        // Several clones of one remote (ticket-numbered copies): keep one, the mapped one or the shortest name.
        var byRemote: [String: RepoInfo] = [:], loose: [RepoInfo] = []
        func better(_ a: RepoInfo, _ b: RepoInfo) -> Bool {
            let am = mappedPaths.contains(Paths.expandTilde(a.path)), bm = mappedPaths.contains(Paths.expandTilde(b.path))
            if am != bm { return am }
            return (a.path.count, a.path) < (b.path.count, b.path)
        }
        for info in infos.compactMap({ $0 }) {
            let r = info.remote.lowercased().replacingOccurrences(of: #"\.git$"#, with: "", options: .regularExpression)
            if r.isEmpty { loose.append(info); continue }
            if let cur = byRemote[r], better(cur, info) { continue }
            byRemote[r] = info
        }
        var out: [[String: Any]] = [], covered = Set(mapped.keys)
        for info in Array(byRemote.values) + loose {
            let known = info.keys.filter { projects?.contains($0.key) ?? true }
            guard let top = known.values.max() else { continue }
            for (key, n) in known where n >= (projects == nil ? 3 : 2) {
                // A few stray mentions of another project (a shared fix, a cherry-pick) aren't a mapping.
                let primary = n == top
                if !primary && (n < 3 || Double(n) < Double(top) * 0.15) { continue }
                covered.insert(key)
                out.append(["project": key, "path": info.path, "desc": info.desc, "targetBranch": info.targetBranch,
                            "hits": n, "primary": primary, "mapped": isMapped(key, info.path)])
            }
        }
        out.sort { ($0["project"] as! String, -($0["hits"] as! Int)) < ($1["project"] as! String, -($1["hits"] as! Int)) }
        var unmatched: [String] = []
        for k in mine where !covered.contains(k) && !unmatched.contains(k) { unmatched.append(k) }
        return (out, unmatched)
    }

    /// Add entries (project, path, desc, targetBranch) to ~/.conductor/repo-map.json; a path already listed
    /// under that project is updated. Fills in the GitHub owner from the repos' remotes if it's still unset.
    public static func saveRepos(_ entries: [[String: String]]) throws {
        try Paths.ensure()
        var map = repoMap()
        for e in entries {
            guard let key = e["project"]?.uppercased(), !key.isEmpty, let path = e["path"], !path.isEmpty else { continue }
            var list = map[key] ?? []
            var entry: [String: Any] = ["path": path]
            if let d = e["desc"], !d.isEmpty { entry["desc"] = d }
            if let t = e["targetBranch"], !t.isEmpty { entry["targetBranch"] = t }
            if let i = list.firstIndex(where: { Paths.expandTilde($0["path"] as? String ?? "") == Paths.expandTilde(path) }) {
                list[i].merge(entry) { _, new in new }
            } else { list.append(entry) }
            map[key] = list
        }
        let data = try JSONSerialization.data(withJSONObject: map, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: ownRepoMap, options: .atomic)

        let owner = workspace()["githubOwner"] as? String ?? ""
        if owner.isEmpty || owner == "your-github-org" {
            var counts: [String: Int] = [:]
            for path in map.values.flatMap({ $0 }).compactMap({ $0["path"] as? String }) {
                let r = run(["git", "-C", Paths.expandTilde(path), "remote", "get-url", "origin"])?.out ?? ""
                if let m = r.range(of: #"github\.com[:/]([^/]+)/"#, options: .regularExpression) {
                    let o = r[m].replacingOccurrences(of: #"github\.com[:/]"#, with: "", options: .regularExpression).dropLast()
                    counts[String(o), default: 0] += 1
                }
            }
            if let top = counts.max(by: { $0.value < $1.value })?.key {
                try updateWorkspace(["githubOwner": top])
                _ = try? render()
            }
        }
    }
}
