import Foundation

/// Jira credentials: the shell's JIRA_BASE_URL / JIRA_EMAIL / JIRA_API_TOKEN, or ~/.conductor/jira.json
/// (written by `cond setup`, mode 600) for apps started outside a shell.
public struct JiraConfig: Codable {
    public var baseURL: String
    public var email: String
    public var token: String

    static let file = Paths.root.appendingPathComponent("jira.json")

    public static func fromEnv() -> JiraConfig? {
        let e = ProcessInfo.processInfo.environment
        guard let b = e["JIRA_BASE_URL"], let m = e["JIRA_EMAIL"], let t = e["JIRA_API_TOKEN"],
              !b.isEmpty, !m.isEmpty, !t.isEmpty else { return nil }
        return JiraConfig(baseURL: b, email: m, token: t)
    }

    /// The saved connection (from Setup or `cond setup`), else JIRA_* in the environment. The file wins so a
    /// connection changed in Setup isn't shadowed by old JIRA_* values in the hub's saved environment.
    public static func load() -> JiraConfig? {
        if let data = try? Data(contentsOf: file), let cfg = try? JSONDecoder().decode(JiraConfig.self, from: data) { return cfg }
        return fromEnv()
    }

    public func save() throws {
        try Paths.ensure()
        try JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file.path)
    }

    public var site: String {
        var b = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !b.hasPrefix("http") { b = "https://" + b }
        while b.hasSuffix("/") { b.removeLast() }
        return b
    }
}

/// Jira REST calls. Everything here reads, except `addLabel` (used only when the claimLabel setting is on).
public enum Jira {
    public static let defaultJQL = "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC"

    static func request(_ cfg: JiraConfig, _ method: String, _ path: String, body: Any? = nil) throws -> Data {
        guard let url = URL(string: cfg.site + path) else { throw DBError(description: "bad Jira URL") }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = method
        let auth = Data("\(cfg.email):\(cfg.token)".utf8).base64EncodedString()
        req.setValue("Basic \(auth)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let sem = DispatchSemaphore(value: 0)
        var result: Result<Data, Error> = .failure(DBError(description: "no response"))
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err { result = .failure(err) }
            else if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                let b = data.map { String(decoding: $0.prefix(300), as: UTF8.self) } ?? ""
                result = .failure(DBError(description: "Jira returned \(http.statusCode): \(b)"))
            } else { result = .success(data ?? Data()) }
            sem.signal()
        }.resume()
        sem.wait()
        return try result.get()
    }

    public static func myAccountId(_ cfg: JiraConfig) throws -> String {
        try myself(cfg)["accountId"] as? String ?? ""
    }

    /// The signed-in user (accountId, displayName, emailAddress …); throws on bad credentials.
    public static func myself(_ cfg: JiraConfig) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: request(cfg, "GET", "/rest/api/3/myself")) as? [String: Any] ?? [:]
    }

    /// Keys of every project you can see.
    public static func projectKeys(_ cfg: JiraConfig) throws -> Set<String> {
        let list = try JSONSerialization.jsonObject(with: request(cfg, "GET", "/rest/api/3/project")) as? [[String: Any]] ?? []
        return Set(list.compactMap { $0["key"] as? String })
    }

    /// Newest comments first: (authorAccountId, created epoch).
    public static func latestComments(_ cfg: JiraConfig, key: String, max: Int = 5) throws -> [(author: String, created: Double)] {
        let data = try request(cfg, "GET", "/rest/api/3/issue/\(key)/comment?orderBy=-created&maxResults=\(max)")
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return (obj["comments"] as? [[String: Any]] ?? []).map { c in
            let author = (c["author"] as? [String: Any])?["accountId"] as? String ?? ""
            let s = (c["created"] as? String ?? "").replacingOccurrences(of: #"([+-]\d{2})(\d{2})$"#, with: "$1:$2", options: .regularExpression)
            return (author, f.date(from: s)?.timeIntervalSince1970 ?? 0)
        }
    }

    public static func addLabel(_ cfg: JiraConfig, key: String, label: String) throws {
        _ = try request(cfg, "PUT", "/rest/api/3/issue/\(key)", body: ["update": ["labels": [["add": label]]]])
    }

    /// Plain text from an Atlassian Document Format value (Jira Cloud descriptions/comments).
    public static func adfText(_ node: Any?) -> String {
        var out = ""
        func walk(_ n: Any?, _ depth: Int) {
            guard let n = n as? [String: Any] else { return }
            let type = n["type"] as? String ?? ""
            switch type {
            case "text": out += n["text"] as? String ?? ""
            case "hardBreak": out += "\n"
            case "mention", "emoji": out += ((n["attrs"] as? [String: Any])?["text"] as? String) ?? ""
            case "inlineCard", "blockCard": out += ((n["attrs"] as? [String: Any])?["url"] as? String) ?? ""
            case "listItem": out += String(repeating: "  ", count: max(0, depth - 1)) + "• "
            default: break
            }
            let kids = n["content"] as? [Any] ?? []
            let nested = (type == "bulletList" || type == "orderedList") ? depth + 1 : depth
            for k in kids { walk(k, nested) }
            if ["paragraph", "heading", "listItem", "codeBlock", "blockquote", "rule", "tableRow"].contains(type), !out.hasSuffix("\n") { out += "\n" }
            if type == "tableCell" || type == "tableHeader" { out += " | " }
        }
        if let s = node as? String { return s }
        walk(node, 0)
        return out.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func search(_ cfg: JiraConfig, jql: String = defaultJQL, max: Int = 50) throws -> [[String: Any]] {
        let data = try request(cfg, "POST", "/rest/api/3/search/jql", body: [
            "jql": jql, "maxResults": max,
            "fields": ["summary", "status", "priority", "issuetype", "project", "updated", "duedate", "labels", "description", "reporter"],
        ])
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let issues = obj["issues"] as? [[String: Any]] ?? []
        return issues.map { i in
            let f = i["fields"] as? [String: Any] ?? [:]
            let status = f["status"] as? [String: Any] ?? [:]
            let cat = (status["statusCategory"] as? [String: Any])?["key"] as? String ?? "new"
            let key = i["key"] as? String ?? "?"
            return [
                "key": key,
                "summary": f["summary"] as? String ?? "",
                "status": status["name"] as? String ?? "",
                "category": cat,
                "priority": (f["priority"] as? [String: Any])?["name"] as? String ?? "",
                "type": (f["issuetype"] as? [String: Any])?["name"] as? String ?? "",
                "updated": f["updated"] as? String ?? "",
                "due": f["duedate"] as? String ?? "",
                "labels": f["labels"] as? [String] ?? [],
                "reporter": (f["reporter"] as? [String: Any])?["displayName"] as? String ?? "",
                "description": String(adfText(f["description"]).prefix(4000)),
                "url": cfg.site + "/browse/" + key,
            ]
        }
    }
}
