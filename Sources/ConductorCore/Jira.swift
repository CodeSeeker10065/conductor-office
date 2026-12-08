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

/// Jira REST calls. Everything here reads, except `addLabel` (used only when the claimLabel setting is on) and the
/// ticket-creation calls behind `cond new` (create, move to To Do, link), which run only when the user asked for a ticket.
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
    // MARK: - Creating a ticket (`cond new`)

    /// Creates an issue assigned to the signed-in user; returns its key. `description` is light Markdown.
    public static func createIssue(_ cfg: JiraConfig, project: String, type: String, summary: String,
                                   description: String, priority: String?, labels: [String] = []) throws -> String {
        var fields: [String: Any] = [
            "project": ["key": project], "issuetype": ["name": type], "summary": summary,
            "description": markdownToADF(description), "assignee": ["accountId": try myAccountId(cfg)],
        ]
        if let priority, !priority.isEmpty { fields["priority"] = ["name": priority] }
        if !labels.isEmpty { fields["labels"] = labels }
        let data = try request(cfg, "POST", "/rest/api/3/issue", body: ["fields": fields])
        guard let key = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["key"] as? String else {
            throw DBError(description: "Jira created the issue but returned no key")
        }
        return key
    }

    /// Moves the issue to the first status named `status` (case-insensitive) it can reach; returns false when no
    /// transition leads there (e.g. it is already in that status).
    @discardableResult
    public static func transition(_ cfg: JiraConfig, key: String, to status: String) throws -> Bool {
        let data = try request(cfg, "GET", "/rest/api/3/issue/\(key)/transitions")
        let list = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["transitions"] as? [[String: Any]] ?? []
        let want = status.lowercased()
        guard let t = list.first(where: { (($0["to"] as? [String: Any])?["name"] as? String)?.lowercased() == want })
                ?? list.first(where: { ($0["name"] as? String)?.lowercased() == want }),
              let id = t["id"] as? String else { return false }
        _ = try request(cfg, "POST", "/rest/api/3/issue/\(key)/transitions", body: ["transition": ["id": id]])
        return true
    }

    /// A native "Relates" link between two issues (related tickets never go in the description body).
    public static func link(_ cfg: JiraConfig, _ key: String, relatesTo other: String) throws {
        _ = try request(cfg, "POST", "/rest/api/3/issueLink", body: [
            "type": ["name": "Relates"], "inwardIssue": ["key": key], "outwardIssue": ["key": other],
        ])
    }

    /// Light Markdown to ADF: `#` headings, `-`/`*` bullets, `1.` numbered lists, `|` tables (first row = header),
    /// ``` code blocks, paragraphs, and inline **bold** / `code`. Enough for the org ticket templates.
    public static func markdownToADF(_ md: String) -> [String: Any] {
        func inline(_ text: String) -> [[String: Any]] {
            var out: [[String: Any]] = []
            let rx = try! NSRegularExpression(pattern: #"\*\*(.+?)\*\*|`([^`]+)`"#)
            let ns = text as NSString
            var pos = 0
            for m in rx.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if m.range.location > pos { out.append(["type": "text", "text": ns.substring(with: NSRange(location: pos, length: m.range.location - pos))]) }
                if m.range(at: 1).location != NSNotFound {
                    out.append(["type": "text", "text": ns.substring(with: m.range(at: 1)), "marks": [["type": "strong"]]])
                } else {
                    out.append(["type": "text", "text": ns.substring(with: m.range(at: 2)), "marks": [["type": "code"]]])
                }
                pos = m.range.location + m.range.length
            }
            if pos < ns.length { out.append(["type": "text", "text": ns.substring(from: pos)]) }
            return out
        }
        func para(_ t: String) -> [String: Any] { ["type": "paragraph", "content": inline(t)] }

        var blocks: [[String: Any]] = []
        var paraLines: [String] = []
        var list: (type: String, items: [[String: Any]])?
        var code: [String]?
        var table: [[String]] = []
        func flushTable() {
            guard !table.isEmpty else { return }
            let rows = table.enumerated().map { i, cells -> [String: Any] in
                ["type": "tableRow", "content": cells.map { ["type": i == 0 ? "tableHeader" : "tableCell", "content": [para($0)]] }]
            }
            blocks.append(["type": "table", "content": rows]); table = []
        }
        func flushPara() { if !paraLines.isEmpty { blocks.append(para(paraLines.joined(separator: " "))); paraLines = [] } }
        func flushList() { if let l = list { blocks.append(["type": l.type, "content": l.items]); list = nil } }

        for raw in md.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if code != nil {
                if line.hasPrefix("```") { blocks.append(["type": "codeBlock", "content": [["type": "text", "text": code!.joined(separator: "\n")]]]); code = nil }
                else { code!.append(raw) }
                continue
            }
            if line.hasPrefix("|") {
                flushPara(); flushList()
                var cells = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                cells.removeFirst(); if cells.last == "" { cells.removeLast() }
                if cells.allSatisfy({ $0.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil }) { continue }
                if let w = table.first?.count { cells = Array((cells + Array(repeating: "", count: max(0, w - cells.count))).prefix(w)) }
                table.append(cells); continue
            }
            flushTable()
            if line.hasPrefix("```") { flushPara(); flushList(); code = []; continue }
            if line.isEmpty { flushPara(); flushList(); continue }
            if let h = line.range(of: #"^#{1,6} "#, options: .regularExpression) {
                flushPara(); flushList()
                let level = line[h].filter { $0 == "#" }.count
                blocks.append(["type": "heading", "attrs": ["level": level], "content": inline(String(line[h.upperBound...]))])
                continue
            }
            var itemType: String?, text = ""
            if let b = line.range(of: #"^[-*] "#, options: .regularExpression) { itemType = "bulletList"; text = String(line[b.upperBound...]) }
            else if let n = line.range(of: #"^\d+[.)] "#, options: .regularExpression) { itemType = "orderedList"; text = String(line[n.upperBound...]) }
            if let itemType {
                flushPara()
                if list?.type != itemType { flushList(); list = (itemType, []) }
                list!.items.append(["type": "listItem", "content": [para(text)]])
                continue
            }
            flushList(); paraLines.append(line)
        }
        if let code { blocks.append(["type": "codeBlock", "content": [["type": "text", "text": code.joined(separator: "\n")]]]) }
        flushTable(); flushPara(); flushList()
        return ["type": "doc", "version": 1, "content": blocks.isEmpty ? [para(" ")] : blocks]
    }
}
