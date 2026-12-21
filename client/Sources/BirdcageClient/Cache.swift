import CSQLite
import Foundation

final class Cache {
    private let db: OpaquePointer

    init(url: URL, server: String) throws {
        guard url.isFileURL else { throw BirdcageError.database("Expected a file URL") }
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard status == SQLITE_OK, let handle else {
            let error = Self.failure(handle)
            sqlite3_close(handle)
            throw error
        }
        db = handle
        sqlite3_busy_timeout(db, 5_000)
        try execute("PRAGMA foreign_keys = ON")
        try transaction {
            try execute("""
                CREATE TABLE IF NOT EXISTS sync_state (
                    id INTEGER PRIMARY KEY CHECK (id = 1), server TEXT NOT NULL, cursor INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS sessions (
                    id TEXT PRIMARY KEY, kind TEXT NOT NULL, manual_title TEXT,
                    auto_title TEXT NOT NULL DEFAULT '', deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS messages (
                    event_id INTEGER PRIMARY KEY, session_id TEXT NOT NULL REFERENCES sessions(id),
                    kind TEXT NOT NULL, content TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS session_messages ON messages(session_id, event_id);
                """)
            try run("INSERT INTO sync_state VALUES (1, ?1, 0) ON CONFLICT(id) DO NOTHING", [.text(server)])
            guard try query("SELECT server FROM sync_state", [], { Self.text($0) }).first == server else {
                throw BirdcageError.serverMismatch
            }
        }
    }

    deinit { sqlite3_close(db) }

    func cursor() throws -> Int64 {
        guard let cursor = try query("SELECT cursor FROM sync_state", [], { sqlite3_column_int64($0, 0) }).first else {
            throw BirdcageError.database("Missing sync state")
        }
        return cursor
    }

    func apply(_ page: Page, after: Int64) throws {
        guard page.cursor >= after, !page.has_more || page.cursor > after else { throw BirdcageError.invalidPage }
        try transaction {
            // The actor prevents reentry; this also catches stale pages from other handles/processes.
            guard try cursor() == after else { throw BirdcageError.staleCursor }
            var last = after
            for change in page.changes {
                guard change.event_id > last, change.event_id <= page.cursor, !change.session_id.isEmpty else {
                    throw BirdcageError.invalidPage
                }
                try apply(change)
                last = change.event_id
            }
            try run("UPDATE sync_state SET cursor = ?1", [.integer(page.cursor)])
        }
    }

    func sessions() throws -> [Session] {
        try query("""
            SELECT id, kind, coalesce(manual_title, auto_title) FROM sessions WHERE deleted = 0
            ORDER BY kind, id
            """, []) { Session(id: Self.text($0), kind: Self.text($0, 1), title: Self.text($0, 2)) }
    }

    func messages(sessionID: String) throws -> [Message] {
        try query("""
            SELECT event_id, messages.kind, content FROM messages JOIN sessions ON sessions.id = session_id
            WHERE session_id = ?1 AND deleted = 0 ORDER BY event_id
            """, [.text(sessionID)]) {
                Message(eventID: sqlite3_column_int64($0, 0), kind: Self.text($0, 1), content: Self.text($0, 2))
            }
    }

    private func apply(_ change: Page.Change) throws {
        let id = Value.text(change.session_id)
        let value = Value.text(change.value)
        let title = change.value.isEmpty ? Value.null : value
        let kind = Value.text(change.kind.rawValue)
        switch change.kind {
        case .router, .worker:
            try run("INSERT INTO sessions (id, kind, manual_title) VALUES (?1, ?2, ?3)", [id, kind, title])
        case .title:
            try run("UPDATE sessions SET auto_title = ?2 WHERE id = ?1", [id, value])
        case .rename:
            try run("UPDATE sessions SET manual_title = ?2 WHERE id = ?1", [id, title])
        case .delete:
            try run("UPDATE sessions SET deleted = 1 WHERE id = ?1", [id])
        case .user, .assistant, .instruction:
            try run("INSERT INTO messages VALUES (?1, ?2, ?3, ?4)", [.integer(change.event_id), id, kind, value])
        }
        guard sqlite3_changes(db) == 1 else { throw BirdcageError.invalidPage }
    }

    private enum Value {
        case text(String), integer(Int64), null
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Self.failure(db) }
    }

    private func run(_ sql: String, _ values: [Value]) throws {
        try statement(sql, values) {
            guard sqlite3_step($0) == SQLITE_DONE else { throw Self.failure(db) }
        }
    }

    private func query<T>(_ sql: String, _ values: [Value], _ row: (OpaquePointer) -> T) throws -> [T] {
        try statement(sql, values) {
            var rows: [T] = []
            while true {
                switch sqlite3_step($0) {
                case SQLITE_ROW: rows.append(row($0))
                case SQLITE_DONE: return rows
                default: throw Self.failure(db)
                }
            }
        }
    }

    private func statement<T>(_ sql: String, _ values: [Value], _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw Self.failure(db) }
        defer { sqlite3_finalize(stmt) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status = switch value {
            case .text(let text): text.withCString {
                sqlite3_bind_text64(stmt, index, $0, UInt64(text.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self), UInt8(SQLITE_UTF8))
            }
            case .integer(let number): sqlite3_bind_int64(stmt, index, number)
            case .null: sqlite3_bind_null(stmt, index)
            }
            guard status == SQLITE_OK else { throw Self.failure(db) }
        }
        return try body(stmt)
    }

    private static func text(_ stmt: OpaquePointer, _ column: Int32 = 0) -> String {
        guard let bytes = sqlite3_column_text(stmt, column) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(stmt, column))), as: UTF8.self)
    }

    private static func failure(_ db: OpaquePointer?) -> BirdcageError {
        .database(db.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open database")
    }
}
