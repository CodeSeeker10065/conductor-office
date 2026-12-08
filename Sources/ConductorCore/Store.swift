import Foundation

/// Stages a ticket can be in. Running stages mean a worker process is alive.
public enum Stage: String, CaseIterable {
    case queued, reading, planning, coding, building, review
    case needs, ba, failed, stalled, unclear, stopped, done

    /// Worker process expected to be alive.
    public var isRunning: Bool { [.reading, .planning, .coding, .building, .review].contains(self) }
    public var isWaitingOnYou: Bool { [.needs, .failed, .stalled, .unclear].contains(self) }
}

public struct Ticket {
    public var key: String
    public var kind: String
    public var title: String?
    public var repo: String?
    public var repos: String?
    public var recipe: String?
    public var stage: Stage
    public var note: String?
    public var question: String?
    public var sessionId: String?
    public var pid: Int?
    public var prUrl: String?
    public var rounds: Int
    public var tokens: Int
    public var cost: Double
    public var priority: Int
    public var resumes: Int
    public var resumeNext: Bool
    public var unread: Bool
    /// A finished job's report filed away out of the inbox (still on disk; `cond inbox restore`).
    public var archived: Bool
    public var startedAt: Double
    public var updatedAt: Double
    public var stageSince: Double

    public var isJob: Bool { kind == "job" }

    init(row: [String: Any]) {
        func num(_ k: String) -> Double { row[k] as? Double ?? Double(row[k] as? Int ?? 0) }
        key = row["key"] as? String ?? "?"
        kind = row["kind"] as? String ?? "ticket"
        title = row["title"] as? String
        repo = row["repo"] as? String
        repos = row["repos"] as? String
        recipe = row["recipe"] as? String
        stage = Stage(rawValue: row["stage"] as? String ?? "") ?? .unclear
        note = row["note"] as? String
        question = row["question"] as? String
        sessionId = row["session_id"] as? String
        pid = row["pid"] as? Int
        prUrl = row["pr_url"] as? String
        rounds = row["rounds"] as? Int ?? 0
        tokens = row["tokens"] as? Int ?? 0
        cost = num("cost")
        priority = row["priority"] as? Int ?? 0
        resumes = row["resumes"] as? Int ?? 0
        resumeNext = (row["resume_next"] as? Int ?? 0) != 0
        unread = (row["unread"] as? Int ?? 0) != 0
        archived = (row["archived"] as? Int ?? 0) != 0
        startedAt = num("started_at")
        updatedAt = num("updated_at")
        stageSince = row["stage_since"] == nil ? startedAt : num("stage_since")
    }
}

public struct Event {
    public var id: Int
    public var ts: Double
    public var key: String
    public var kind: String
    public var text: String
}

public struct Note {
    public var id: Int
    public var ts: Double
    public var text: String
}

/// Hub settings with defaults. Stored in the settings table; `cond config` changes them.
public enum Setting: String, CaseIterable {
    case auto, concurrency, wip, pausedUntil, leanMcp, claimLabel, maxRounds, maxCost, autoJql, jobSeq

    public var defaultValue: String {
        switch self {
        case .auto: return "off"
        case .concurrency: return "2"
        case .wip: return "4"
        case .pausedUntil: return "0"
        case .leanMcp: return "on"
        case .claimLabel: return "off"
        case .maxRounds: return "6"
        case .maxCost: return "15"
        case .autoJql: return #"assignee = currentUser() AND statusCategory = "To Do" AND sprint in openSprints() AND (labels is EMPTY OR labels not in (claude-skip))"#
        case .jobSeq: return "1"
        }
    }

    public var help: String {
        switch self {
        case .auto: return "on = pick up assigned To Do tickets from Jira by itself; off = only what you queue"
        case .concurrency: return "max ticket workers at once (jobs have one extra slot)"
        case .wip: return "stop picking new tickets while this many reviewed PRs wait for your merge"
        case .pausedUntil: return "epoch seconds; dispatch paused until then (set by the usage-limit detector)"
        case .leanMcp: return "on = workers load only the Jira MCP server (cheaper); off = all your MCP servers"
        case .claimLabel: return "on = add the claude-auto label in Jira when a ticket is picked up"
        case .maxRounds: return "max worker rounds per ticket (first run + resumes) before it stops and asks you"
        case .maxCost: return "max USD per ticket before it stops and asks you"
        case .autoJql: return "JQL used by auto pickup"
        case .jobSeq: return "next JOB number"
        }
    }
}

/// All writes go through here: each change appends an event and updates the ticket row in one transaction.
public final class Store {
    public let db: DB
    public init(readOnly: Bool = false) throws {
        try Paths.ensure()
        db = try DB(readOnly: readOnly)
    }

    private var now: Double { Date().timeIntervalSince1970 }

    // MARK: settings

    public func get(_ s: Setting) -> String {
        (try? db.query("SELECT value FROM settings WHERE key = ?", [.text(s.rawValue)]).first?["value"] as? String) ?? s.defaultValue
    }
    public func getInt(_ s: Setting) -> Int { Int(get(s)) ?? Int(s.defaultValue) ?? 0 }
    public func getDouble(_ s: Setting) -> Double { Double(get(s)) ?? Double(s.defaultValue) ?? 0 }
    public func set(_ s: Setting, _ value: String) throws {
        try db.run("INSERT INTO settings(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                   [.text(s.rawValue), .text(value)])
    }
    public func nextJobKey() throws -> String {
        let n = getInt(.jobSeq)
        try set(.jobSeq, String(n + 1))
        return "JOB-\(n)"
    }

    // MARK: tickets

    public func ticket(_ key: String) throws -> Ticket? {
        try db.query("SELECT * FROM tickets WHERE key = ?", [.text(key)]).first.map(Ticket.init)
    }

    public func tickets() throws -> [Ticket] {
        try db.query("SELECT * FROM tickets ORDER BY started_at").map(Ticket.init)
    }

    public func events(key: String? = nil, limit: Int = 50) throws -> [Event] {
        let rows = try key.map {
            try db.query("SELECT * FROM events WHERE key = ? ORDER BY id DESC LIMIT ?", [.text($0), .int(Int64(limit))])
        } ?? db.query("SELECT * FROM events ORDER BY id DESC LIMIT ?", [.int(Int64(limit))])
        return rows.map {
            Event(id: $0["id"] as? Int ?? 0, ts: $0["ts"] as? Double ?? 0, key: $0["key"] as? String ?? "",
                  kind: $0["kind"] as? String ?? "", text: $0["text"] as? String ?? "")
        }.reversed()
    }

    public func append(_ key: String, _ kind: String, _ text: String) throws {
        try db.run("INSERT INTO events(ts, key, kind, text) VALUES(?,?,?,?)",
                   [.real(now), .text(key), .text(kind), .text(text)])
    }

    /// Create or reset a ticket row in the queued stage.
    public func enqueue(key: String, title: String?, repo: String?, repos: String? = nil, kind: String = "ticket",
                        recipe: String? = nil, priority: Int = 0, event: String = "Queued") throws {
        try db.transaction {
            try db.run("""
            INSERT INTO tickets(key, kind, title, repo, repos, recipe, priority, stage, note, started_at, updated_at, stage_since)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(key) DO UPDATE SET stage=excluded.stage, note=excluded.note, question=NULL, pid=NULL,
              resume_next=0, resumes=0, rounds=0, archived=0, priority=excluded.priority, updated_at=excluded.updated_at,
              stage_since=excluded.stage_since, started_at=excluded.started_at,
              title=COALESCE(excluded.title, tickets.title), repo=COALESCE(excluded.repo, tickets.repo),
              repos=COALESCE(excluded.repos, tickets.repos)
            """, [.text(key), .text(kind), .text(title), .text(repo), .text(repos), .text(recipe), .int(Int64(priority)),
                  .text(Stage.queued.rawValue), .text("Waiting for a free slot"), .real(now), .real(now), .real(now)])
            try append(key, "info", event)
        }
    }

    /// Change stage (and optionally note/question) and log it.
    public func setStage(_ key: String, _ stage: Stage, note: String? = nil, question: String? = nil,
                         event: (kind: String, text: String)? = nil) throws {
        try db.transaction {
            try db.run("""
            UPDATE tickets SET stage_since = CASE WHEN stage != ? THEN ? ELSE COALESCE(stage_since, ?) END,
              stage=?, note=COALESCE(?, note), question=?, updated_at=?,
              archived = CASE WHEN ? IN ('done','failed','stalled','stopped') THEN archived ELSE 0 END WHERE key=?
            """, [.text(stage.rawValue), .real(now), .real(now), .text(stage.rawValue), .text(note), .text(question),
                  .real(now), .text(stage.rawValue), .text(key)])
            if let event { try append(key, event.kind, event.text) }
        }
    }

    public func setNote(_ key: String, _ note: String) throws {
        try db.run("UPDATE tickets SET note=?, updated_at=? WHERE key=?", [.text(note), .real(now), .text(key)])
    }

    public func setField(_ key: String, _ column: String, _ value: DB.Value) throws {
        precondition(["title", "repo", "repos", "session_id", "pid", "pr_url", "priority", "resume_next", "unread", "resumes"].contains(column))
        try db.run("UPDATE tickets SET \(column)=?, updated_at=? WHERE key=?", [value, .real(now), .text(key)])
    }

    public func addUsage(_ key: String, tokens: Int, cost: Double) throws {
        try db.run("UPDATE tickets SET tokens=tokens+?, cost=cost+?, rounds=rounds+1, updated_at=? WHERE key=?",
                   [.int(Int64(tokens)), .real(cost), .real(now), .text(key)])
    }

    /// Inbox bookkeeping for finished jobs: read/unread and archive. Leaves updated_at alone so the
    /// inbox keeps its order (it sorts by when the job finished). Returns how many jobs changed.
    @discardableResult
    public func setInbox(_ keys: [String], unread: Bool? = nil, archived: Bool? = nil) throws -> Int {
        var n = 0
        for k in keys {
            if let unread { n += try db.run("UPDATE tickets SET unread=? WHERE key=? AND kind='job'", [.int(unread ? 1 : 0), .text(k)]) }
            if let archived { n += try db.run("UPDATE tickets SET archived=?, unread=CASE WHEN ?=1 THEN 0 ELSE unread END WHERE key=? AND kind='job'",
                                              [.int(archived ? 1 : 0), .int(archived ? 1 : 0), .text(k)]) }
        }
        return n
    }

    /// Clear a finished, failed or stopped worker off its desk in the office: archived the same way
    /// `cond inbox archive` files a job away (the row, report and PR link all stay). Re-running the ticket un-archives it.
    @discardableResult
    public func dismiss(_ key: String) throws -> Bool {
        let n = try db.run("UPDATE tickets SET archived=1, unread=0 WHERE key=? AND stage IN ('done','failed','stalled','stopped')", [.text(key)])
        if n > 0 { try append(key, "info", "Dismissed by you") }
        return n > 0
    }

    public func delete(_ key: String) throws {
        try db.run("DELETE FROM tickets WHERE key = ?", [.text(key)])
    }

    // MARK: notes

    public func addNote(_ text: String) throws {
        try db.run("INSERT INTO notes(ts, text) VALUES(?, ?)", [.real(now), .text(text)])
    }
    public func notes() throws -> [Note] {
        try db.query("SELECT * FROM notes WHERE done = 0 ORDER BY id").map {
            Note(id: $0["id"] as? Int ?? 0, ts: $0["ts"] as? Double ?? 0, text: $0["text"] as? String ?? "")
        }
    }
    public func doneNote(_ id: Int) throws -> Bool {
        try db.run("UPDATE notes SET done = 1 WHERE id = ?", [.int(Int64(id))]) > 0
    }
}
