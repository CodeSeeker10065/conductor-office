import Foundation

/// App releases: the GitHub / GitLab Releases of every repo in the repo map whose tag follows the team's
/// format — vX.Y.Z+BUILD, optionally -web and/or -stag (vX.Y.Z+N, vX.Y.Z+N-stag, vX.Y.Z+N-web,
/// vX.Y.Z+N-web-stag). The release body is the note; the Jira keys in it are the tickets it shipped,
/// with titles looked up in Jira. Read-only. Answers "which release has PROJ-123?" for the office's
/// Releases shelf and `cond releases`. Cached in ~/.conductor/releases.json.
public enum Releases {
    public static let cache = Paths.root.appendingPathComponent("releases.json")
    /// Older than this, the shelf refetches when opened (and `cond releases` before answering).
    public static let maxAge: Double = 30 * 60
    /// Newest releases read per repo (100 per API page).
    static let maxPerRepo = 300

    public static let tagPattern = #"^v(\d+\.\d+\.\d+)\+(\d+)(-web)?(-stag)?$"#
    static let tagRegex = try! NSRegularExpression(pattern: tagPattern)
    static let keyRegex = try! NSRegularExpression(pattern: #"\b([A-Z][A-Z0-9]{1,9})-(\d{1,6})\b"#)

    /// Parse a tag in the team's format: (version, build, web, stag), or nil for any other tag.
    public static func parseTag(_ tag: String) -> (version: String, build: Int, web: Bool, stag: Bool)? {
        guard let m = tagRegex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else { return nil }
        func g(_ i: Int) -> String? { Range(m.range(at: i), in: tag).map { String(tag[$0]) } }
        return (g(1) ?? "", Int(g(2) ?? "") ?? 0, g(3) != nil, g(4) != nil)
    }

    public static func load() -> [String: Any]? {
        guard let data = try? Data(contentsOf: cache),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["repos"] != nil else { return nil }   // older Jira-fix-version caches are ignored
        return obj
    }

    public static func age(_ r: [String: Any]?) -> Double {
        guard let t = r?["fetchedAt"] as? Double else { return .infinity }
        return Date().timeIntervalSince1970 - t
    }

    // MARK: repos (from the repo map's local clones → their origin)

    struct Repo { let host: String, path: String, name: String, web: String, jira: [String], github: Bool }

    static func tool(_ name: String) -> String? {
        ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Run a CLI and return stdout (nil on failure or after `timeout` seconds).
    static func run(_ exe: String, _ args: [String], env extra: [String: String] = [:], timeout: Double = 40) -> Data? {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        env.merge(extra) { _, n in n }
        p.environment = env
        p.currentDirectoryURL = Paths.root
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        var data = Data()
        let reader = DispatchQueue(label: "releases.read")
        let done = DispatchSemaphore(value: 0)
        reader.async { data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return nil }
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
    }

    static func repos() -> [Repo] {
        guard let url = Paths.repoMap, let data = try? Data(contentsOf: url),
              let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var byPath: [String: (path: String, jira: [String])] = [:]
        for (key, val) in map where !key.hasPrefix("_") {
            for entry in val as? [[String: Any]] ?? [] {
                guard let p = entry["path"] as? String else { continue }
                let full = Paths.expandTilde(p)
                byPath[full, default: (full, [])].jira.append(key)
            }
        }
        guard let git = ["/usr/bin/git", "/opt/homebrew/bin/git"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return [] }
        var seen: [String: Int] = [:], out: [Repo] = []
        for (_, r) in byPath.sorted(by: { $0.key < $1.key }) {
            guard FileManager.default.fileExists(atPath: r.path + "/.git"),
                  let d = run(git, ["-C", r.path, "remote", "get-url", "origin"], timeout: 5),
                  let remote = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            // git@host:group/name.git  or  https://host/group/name(.git)
            var host = "", path = ""
            if remote.hasPrefix("git@"), let colon = remote.firstIndex(of: ":") {
                host = String(remote[remote.index(remote.startIndex, offsetBy: 4)..<colon]); path = String(remote[remote.index(after: colon)...])
            } else if let u = URL(string: remote), let h = u.host {
                host = h; path = String(u.path.dropFirst())
            }
            if path.hasSuffix(".git") { path.removeLast(4) }
            guard !host.isEmpty, !path.isEmpty else { continue }
            let id = host + "/" + path
            if let i = seen[id] { out[i] = Repo(host: host, path: path, name: out[i].name, web: out[i].web,
                                                jira: Array(Set(out[i].jira + r.jira)).sorted(), github: out[i].github); continue }
            seen[id] = out.count
            out.append(Repo(host: host, path: path, name: String(path.split(separator: "/").last ?? ""),
                            web: "https://\(host)/\(path)", jira: r.jira.sorted(), github: host.contains("github")))
        }
        return out
    }

    // MARK: fetch

    static func fetchReleases(_ repo: Repo) -> (releases: [[String: Any]], error: String?) {
        var raw: [[String: Any]] = []
        var page = 1
        while raw.count < maxPerRepo {
            let data: Data?
            if repo.github {
                guard let gh = tool("gh") else { return ([], "gh isn't installed") }
                data = run(gh, ["api", "repos/\(repo.path)/releases?per_page=100&page=\(page)"])
            } else {
                guard let glab = tool("glab") else { return ([], "glab isn't installed") }
                let enc = repo.path.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? repo.path
                data = run(glab, ["api", "projects/\(enc)/releases?per_page=100&page=\(page)"],
                           env: repo.host == "gitlab.com" ? [:] : ["GITLAB_HOST": repo.host])
            }
            guard let data, let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return (raw.isEmpty ? [] : parse(raw, repo), raw.isEmpty ? "couldn't read releases" : nil)
            }
            raw += list
            if list.count < 100 { break }
            page += 1
        }
        return (parse(raw, repo), nil)
    }

    static func parse(_ raw: [[String: Any]], _ repo: Repo) -> [[String: Any]] {
        raw.compactMap { r -> [String: Any]? in
            let tag = r["tag_name"] as? String ?? ""
            guard let t = parseTag(tag) else { return nil }
            let body = (repo.github ? r["body"] : r["description"]) as? String ?? ""
            let date = (repo.github ? (r["published_at"] as? String ?? r["created_at"] as? String)
                                    : (r["released_at"] as? String ?? r["created_at"] as? String)) ?? ""
            let url = repo.github ? (r["html_url"] as? String ?? "")
                                  : ((r["_links"] as? [String: Any])?["self"] as? String ?? "\(repo.web)/-/releases/\(tag)")
            var keys: [String] = []
            for m in keyRegex.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                if let rg = Range(m.range, in: body) { let k = String(body[rg]); if !keys.contains(k) { keys.append(k) } }
            }
            return ["tag": tag, "version": t.version, "build": t.build, "web": t.web, "stag": t.stag,
                    "date": date, "url": url, "body": String(body.prefix(20000)), "keys": keys]
        }
        .sorted { ($0["date"] as! String) > ($1["date"] as! String) }
    }

    /// Titles for the ticket keys found in release notes (best effort; skipped without Jira).
    static func tickets(_ cfg: JiraConfig, _ keys: Set<String>) -> [String: [String: Any]] {
        // Only keys of real projects: commit text also has things like UTF-8 or SHA-256.
        var projects = Set<String>()
        var start = 0
        while let obj = try? JSONSerialization.jsonObject(with: Jira.request(cfg, "GET", "/rest/api/3/project/search?maxResults=100&startAt=\(start)")) as? [String: Any] {
            let vals = obj["values"] as? [[String: Any]] ?? []
            for p in vals { if let k = p["key"] as? String { projects.insert(k) } }
            start += vals.count
            if vals.isEmpty || (obj["isLast"] as? Bool ?? true) { break }
        }
        let wanted = keys.filter { k in projects.isEmpty || projects.contains(String(k.split(separator: "-").first ?? "")) }.sorted()
        var out: [String: [String: Any]] = [:]
        func fetch(_ batch: [String]) {
            guard !batch.isEmpty else { return }
            let body: [String: Any] = ["jql": "key in (\(batch.joined(separator: ",")))", "maxResults": 100,
                                       "fields": ["summary", "status", "issuetype", "assignee"]]
            guard let data = try? Jira.request(cfg, "POST", "/rest/api/3/search/jql", body: body),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                // A key that doesn't exist (or isn't visible) fails the whole query: split and retry.
                if batch.count > 1 { fetch(Array(batch[..<(batch.count / 2)])); fetch(Array(batch[(batch.count / 2)...])) }
                return
            }
            for i in obj["issues"] as? [[String: Any]] ?? [] {
                let f = i["fields"] as? [String: Any] ?? [:]
                let st = f["status"] as? [String: Any] ?? [:]
                out[i["key"] as? String ?? ""] = [
                    "summary": f["summary"] as? String ?? "",
                    "status": st["name"] as? String ?? "",
                    "cat": (st["statusCategory"] as? [String: Any])?["key"] as? String ?? "new",
                    "type": (f["issuetype"] as? [String: Any])?["name"] as? String ?? "",
                    "assignee": (f["assignee"] as? [String: Any])?["displayName"] as? String ?? "",
                ]
            }
        }
        stride(from: 0, to: wanted.count, by: 80).forEach { fetch(Array(wanted[$0..<min($0 + 80, wanted.count)])) }
        return out
    }

    /// Fetch everything and write the cache: one call per repo page, plus Jira titles.
    @discardableResult
    public static func refresh(_ cfg: JiraConfig?) throws -> [String: Any] {
        let list = repos()
        guard !list.isEmpty else { throw DBError(description: "no repos: the repo map is missing or none of its clones exist") }
        var results = [(releases: [[String: Any]], error: String?)](repeating: ([], nil), count: list.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: list.count) { i in
            let r = fetchReleases(list[i])
            lock.lock(); results[i] = r; lock.unlock()
        }
        var repos: [[String: Any]] = [], skipped: [[String: Any]] = [], keys = Set<String>()
        for (i, repo) in list.enumerated() {
            let (rel, err) = results[i]
            if let err { skipped.append(["name": repo.name, "reason": err]); continue }
            guard !rel.isEmpty else { continue }
            rel.forEach { ($0["keys"] as? [String] ?? []).forEach { keys.insert($0) } }
            repos.append(["id": repo.host + "/" + repo.path, "name": repo.name, "host": repo.host, "url": repo.web,
                          "jira": repo.jira, "releases": rel])
        }
        repos.sort { (($0["releases"] as! [[String: Any]]).first?["date"] as? String ?? "") > (($1["releases"] as! [[String: Any]]).first?["date"] as? String ?? "") }
        let tix = cfg.map { tickets($0, keys) } ?? [:]
        let result: [String: Any] = ["status": "ok", "fetchedAt": Date().timeIntervalSince1970, "site": cfg?.site ?? "",
                                     "repos": repos, "tickets": tix, "skipped": skipped, "format": "vX.Y.Z+N[-web][-stag]"]
        try Paths.ensure()
        try JSONSerialization.data(withJSONObject: result).write(to: cache, options: .atomic)
        return result
    }

    // MARK: plain-text views (cond releases)

    public struct Release {
        public let repo: String, tag: String, date: String, body: String, url: String, keys: [String], web: Bool, stag: Bool
        public var flavor: String { (web ? "web" : "app") + (stag ? " · staging" : " · production") }
        public var day: String { String(date.prefix(10)) }
    }

    public static func releases(_ r: [String: Any]) -> [Release] {
        (r["repos"] as? [[String: Any]] ?? []).flatMap { repo in
            (repo["releases"] as? [[String: Any]] ?? []).map { x in
                Release(repo: repo["name"] as? String ?? "", tag: x["tag"] as? String ?? "", date: x["date"] as? String ?? "",
                        body: x["body"] as? String ?? "", url: x["url"] as? String ?? "", keys: x["keys"] as? [String] ?? [],
                        web: x["web"] as? Bool ?? false, stag: x["stag"] as? Bool ?? false)
            }
        }
    }

    public static func label(_ x: Release) -> String { "\(x.repo) \(x.tag) (\(x.flavor), \(x.day))" }

    /// A release's note: its body (comment markers stripped), then its tickets with Jira titles.
    public static func note(_ r: [String: Any], _ x: Release) -> String {
        let tix = r["tickets"] as? [String: [String: Any]] ?? [:]
        var out = label(x) + "\n" + x.url + "\n"
        let body = x.body.replacingOccurrences(of: #"<!--.*?-->\n?"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { out += "\n" + body + "\n" }
        if !x.keys.isEmpty {
            out += "\nTickets (\(x.keys.count)):\n"
            for k in x.keys {
                let t = tix[k]
                out += "  \(k)  \(t?["summary"] as? String ?? "")\(t.map { "  [\($0["status"] as? String ?? "")]" } ?? "")\n"
            }
        }
        return out
    }
}
