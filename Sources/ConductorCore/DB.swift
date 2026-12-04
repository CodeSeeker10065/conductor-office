import Foundation
import SQLite3

public struct DBError: Error, CustomStringConvertible {
    public let description: String
    public init(description: String) { self.description = description }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Minimal SQLite wrapper. WAL mode so the CLI, supervisors and the office app can share one file.
public final class DB {
    private var handle: OpaquePointer?

    public init(path: String = Paths.db.path, readOnly: Bool = false) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        if sqlite3_open_v2(path, &handle, flags | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            throw DBError(description: "cannot open \(path): \(String(cString: sqlite3_errmsg(handle)))")
        }
        sqlite3_busy_timeout(handle, 5000)
        if !readOnly {
            try exec("PRAGMA journal_mode=WAL;")
            try migrate()
        }
    }

    deinit { sqlite3_close(handle) }

    private func migrate() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS events(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ts REAL NOT NULL,
          key TEXT NOT NULL,
          kind TEXT NOT NULL,
          text TEXT NOT NULL,
          data TEXT
        );
        CREATE INDEX IF NOT EXISTS events_key ON events(key, id);
        CREATE TABLE IF NOT EXISTS tickets(
          key TEXT PRIMARY KEY,
          title TEXT,
          repo TEXT,
          stage TEXT NOT NULL,
          note TEXT,
          question TEXT,
          session_id TEXT,
          pid INTEGER,
          pr_url TEXT,
          rounds INTEGER NOT NULL DEFAULT 0,
          tokens INTEGER NOT NULL DEFAULT 0,
          cost REAL NOT NULL DEFAULT 0,
          started_at REAL NOT NULL,
          updated_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS notes(id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, text TEXT NOT NULL, done INTEGER NOT NULL DEFAULT 0);
        """)
        // Columns added after the first release; ignore "duplicate column" on databases that have them.
        let added = [
            "kind TEXT NOT NULL DEFAULT 'ticket'", "priority INTEGER NOT NULL DEFAULT 0",
            "resumes INTEGER NOT NULL DEFAULT 0", "resume_next INTEGER NOT NULL DEFAULT 0",
            "recipe TEXT", "unread INTEGER NOT NULL DEFAULT 0", "stage_since REAL", "repos TEXT",
            "archived INTEGER NOT NULL DEFAULT 0",
        ]
        for col in added { try? exec("ALTER TABLE tickets ADD COLUMN \(col);") }
    }

    public func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw DBError(description: msg)
        }
    }

    public enum Value { case text(String?), int(Int64?), real(Double?) }

    @discardableResult
    public func run(_ sql: String, _ args: [Value] = []) throws -> Int {
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw DBError(description: String(cString: sqlite3_errmsg(handle)))
        }
        return Int(sqlite3_changes(handle))
    }

    public func query(_ sql: String, _ args: [Value] = []) throws -> [[String: Any]] {
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        var rows: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String: Any] = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: row[name] = Int(sqlite3_column_int64(stmt, i))
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(stmt, i)
                case SQLITE_TEXT: row[name] = String(cString: sqlite3_column_text(stmt, i))
                default: break
                }
            }
            rows.append(row)
        }
        return rows
    }

    public func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE;")
        do { try body(); try exec("COMMIT;") } catch { try? exec("ROLLBACK;"); throw error }
    }

    private func prepare(_ sql: String, _ args: [Value]) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DBError(description: "\(String(cString: sqlite3_errmsg(handle))) in: \(sql)")
        }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case .text(let s): if let s { sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, idx) }
            case .int(let n): if let n { sqlite3_bind_int64(stmt, idx, n) } else { sqlite3_bind_null(stmt, idx) }
            case .real(let d): if let d { sqlite3_bind_double(stmt, idx, d) } else { sqlite3_bind_null(stmt, idx) }
            }
        }
        return stmt
    }
}
