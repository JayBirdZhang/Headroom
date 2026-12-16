import Foundation
import SQLite3

/// The database's layout (version 3) and the move from earlier versions (version 1 kept days,
/// Providers, models and ids as text and a message's stats as JSON; version 2 added the table set
/// before Grok).
///
/// Days are numbers (`DayKey.dayNumber`), Providers are `ProviderID.code`, models and counters are ids
/// in `str_dict`, message ids are `CompactID`s, and `data` and `state` are `MessageData` and a compact
/// `ClaudeLogParser.Session`.
enum HistorySchema {
    private static let version: Int64 = 3

    private static let tables = """
    CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID;
    CREATE TABLE str_dict (id INTEGER PRIMARY KEY, kind INTEGER NOT NULL, val TEXT NOT NULL, UNIQUE (kind, val));
    CREATE TABLE daily_usage (
        day INTEGER NOT NULL,
        provider INTEGER NOT NULL,
        model INTEGER NOT NULL,
        input INTEGER NOT NULL DEFAULT 0,
        output INTEGER NOT NULL DEFAULT 0,
        cache_write INTEGER NOT NULL DEFAULT 0,
        cache_write_1h INTEGER NOT NULL DEFAULT 0,
        cache_read INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, provider, model)
    ) WITHOUT ROWID;
    CREATE TABLE daily_long_context (
        day INTEGER NOT NULL,
        provider INTEGER NOT NULL,
        model INTEGER NOT NULL,
        band INTEGER NOT NULL,
        input INTEGER NOT NULL DEFAULT 0,
        output INTEGER NOT NULL DEFAULT 0,
        cache_write INTEGER NOT NULL DEFAULT 0,
        cache_write_1h INTEGER NOT NULL DEFAULT 0,
        cache_read INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, provider, model, band)
    ) WITHOUT ROWID;
    CREATE TABLE daily_stat (
        day INTEGER NOT NULL,
        provider INTEGER NOT NULL,
        model INTEGER NOT NULL,
        key INTEGER NOT NULL,
        value INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, provider, model, key)
    ) WITHOUT ROWID;
    CREATE TABLE file_cursor (
        dir INTEGER NOT NULL,
        name TEXT NOT NULL,
        inode INTEGER NOT NULL,
        size INTEGER NOT NULL,
        mtime INTEGER NOT NULL,
        offset INTEGER NOT NULL,
        state BLOB,
        PRIMARY KEY (dir, name)
    ) WITHOUT ROWID;
    CREATE TABLE claude_message (id BLOB PRIMARY KEY, day INTEGER NOT NULL, data BLOB NOT NULL) WITHOUT ROWID;
    CREATE TABLE claude_advisor (
        message_id BLOB NOT NULL,
        position INTEGER NOT NULL,
        day INTEGER NOT NULL,
        model INTEGER NOT NULL,
        input INTEGER NOT NULL,
        output INTEGER NOT NULL,
        cache_write INTEGER NOT NULL,
        cache_write_1h INTEGER NOT NULL,
        cache_read INTEGER NOT NULL,
        PRIMARY KEY (message_id, position)
    ) WITHOUT ROWID;
    CREATE TABLE claude_event (id BLOB PRIMARY KEY, day INTEGER NOT NULL) WITHOUT ROWID;

    """ + UsageStore.antigravityHistorySchema + "\n" + UsageStore.grokHistorySchema

    /// Makes or updates the tables. Takes no write lock when they're already current.
    static func prepare(_ db: SQLiteDB, names: StringTable) throws {
        guard try userVersion(db) < version else { return }
        var migrated = false
        do {
            try db.transaction {
                // Another process may have got here first.
                let current = try userVersion(db)
                guard current < version else { return }
                if current == 2 {
                    try db.exec(UsageStore.grokHistorySchema)
                } else if try current == 1 || hasTable("daily_usage", db) {
                    try migrate(db, names: names)
                    migrated = true
                } else {
                    try db.exec(tables)
                }
                try db.exec("PRAGMA user_version = \(version)")
            }
        } catch {
            names.forget()
            throw error
        }
        if migrated { compact(db) }
    }

    /// Rebuilds the file without its empty pages and lets it shrink from then on. Only saves space, so
    /// a database too busy for it is left for `UsageStore`'s daily prune to try again.
    static func compact(_ db: SQLiteDB) {
        try? db.exec("PRAGMA auto_vacuum = INCREMENTAL; VACUUM")
        // The file itself shrinks when the log is folded in, which a reader elsewhere can put off.
        try? db.exec("PRAGMA busy_timeout = 0; PRAGMA wal_checkpoint(TRUNCATE)")
        try? db.exec("PRAGMA busy_timeout = \(SQLiteDB.busyTimeout)")
    }

    static func canShrink(_ db: SQLiteDB) throws -> Bool {
        try db.queryOne("PRAGMA auto_vacuum") { SQLiteDB.columnInt($0, 0) } != 0
    }

    private static func userVersion(_ db: SQLiteDB) throws -> Int64 {
        try db.queryOne("PRAGMA user_version") { SQLiteDB.columnInt($0, 0) } ?? 0
    }

    private static func hasTable(_ name: String, _ db: SQLiteDB) throws -> Bool {
        try db.queryOne("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", bind: { SQLiteDB.bindText($0, 1, name) }) { _ in true } ?? false
    }

    // MARK: Version 1

    /// Every version 1 table that changed. `meta`, `antigravity_cursor` and `antigravity_response` are
    /// the same in both.
    private static let version1Tables = """
    CREATE TABLE IF NOT EXISTS daily_usage (
        day TEXT NOT NULL,
        provider TEXT NOT NULL,
        model TEXT NOT NULL,
        input INTEGER NOT NULL DEFAULT 0,
        output INTEGER NOT NULL DEFAULT 0,
        cache_write INTEGER NOT NULL DEFAULT 0,
        cache_write_1h INTEGER NOT NULL DEFAULT 0,
        cache_read INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, provider, model)
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS daily_long_context (
        day TEXT NOT NULL,
        provider TEXT NOT NULL,
        model TEXT NOT NULL,
        band INTEGER NOT NULL,
        input INTEGER NOT NULL DEFAULT 0,
        output INTEGER NOT NULL DEFAULT 0,
        cache_write INTEGER NOT NULL DEFAULT 0,
        cache_write_1h INTEGER NOT NULL DEFAULT 0,
        cache_read INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, provider, model, band)
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS file_cursor (
        path TEXT PRIMARY KEY,
        inode INTEGER NOT NULL,
        size INTEGER NOT NULL,
        mtime INTEGER NOT NULL,
        offset INTEGER NOT NULL,
        state BLOB
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS claude_message (
        id TEXT PRIMARY KEY,
        day TEXT NOT NULL,
        model TEXT NOT NULL,
        input INTEGER NOT NULL,
        output INTEGER NOT NULL,
        cache_write INTEGER NOT NULL,
        cache_write_1h INTEGER NOT NULL,
        cache_read INTEGER NOT NULL,
        stats TEXT
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS claude_advisor (
        id TEXT PRIMARY KEY,
        message_id TEXT NOT NULL,
        position INTEGER NOT NULL,
        day TEXT NOT NULL,
        model TEXT NOT NULL,
        input INTEGER NOT NULL,
        output INTEGER NOT NULL,
        cache_write INTEGER NOT NULL,
        cache_write_1h INTEGER NOT NULL,
        cache_read INTEGER NOT NULL
    ) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS claude_advisor_message ON claude_advisor (message_id);
    CREATE TABLE IF NOT EXISTS daily_stat (
        day TEXT NOT NULL,
        provider TEXT NOT NULL,
        model TEXT NOT NULL,
        key TEXT NOT NULL,
        value INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, provider, model, key)
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS claude_event (
        id TEXT PRIMARY KEY,
        day TEXT NOT NULL
    ) WITHOUT ROWID;
    """

    /// Inside a transaction, so a database is either wholly version 1 or wholly version 2. Rows are
    /// skipped only if their day isn't a date or their Provider is unknown. No version wrote such
    /// rows, or showed them.
    private static func migrate(_ db: SQLiteDB, names: StringTable) throws {
        // Fills in whatever a database from before version numbers lacks.
        try db.exec(version1Tables)
        let moved = ["daily_usage", "daily_long_context", "daily_stat", "file_cursor", "claude_message", "claude_advisor", "claude_event"]
        for table in moved { try db.exec("ALTER TABLE \(table) RENAME TO \(table)_v1") }
        try db.exec(tables)

        /// Reads `from` and writes each row's converted values to `to`, whose statement `row` binds.
        func copy(_ from: String, _ to: String, _ row: (_ old: OpaquePointer, _ new: OpaquePointer) throws -> Bool) throws {
            let insert = try db.prepare(to)
            defer { sqlite3_reset(insert); sqlite3_clear_bindings(insert) }
            try db.query(from) { old in
                if try row(old, insert) { try db.stepPrepared(insert) }
            }
        }
        func number(_ old: OpaquePointer, _ column: Int32) -> Int64? { DayKey.dayNumber(for: SQLiteDB.columnText(old, column)) }
        func copyInts(_ old: OpaquePointer, _ columns: ClosedRange<Int32>, _ new: OpaquePointer, at first: Int32) {
            for column in columns { SQLiteDB.bindInt(new, first + column - columns.lowerBound, SQLiteDB.columnInt(old, column)) }
        }
        func bindKey(_ old: OpaquePointer, _ new: OpaquePointer) throws -> Bool {
            guard let day = number(old, 0), let provider = SQLiteDB.columnProvider(old, 1) else { return false }
            SQLiteDB.bindInt(new, 1, day)
            SQLiteDB.bindInt(new, 2, provider.code)
            SQLiteDB.bindInt(new, 3, try names.intern(SQLiteDB.columnText(old, 2), .model))
            return true
        }

        try copy(
            "SELECT day, provider, model, input, output, cache_write, cache_write_1h, cache_read FROM daily_usage_v1",
            "INSERT INTO daily_usage VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
        ) { old, new in
            copyInts(old, 3...7, new, at: 4)
            return try bindKey(old, new)
        }
        try copy(
            "SELECT day, provider, model, band, input, output, cache_write, cache_write_1h, cache_read FROM daily_long_context_v1",
            "INSERT INTO daily_long_context VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
        ) { old, new in
            copyInts(old, 3...8, new, at: 4)
            return try bindKey(old, new)
        }
        // Numbered in name order, most rows are read back in the order `stats` returns them.
        var keys: [String] = []
        try db.query("SELECT DISTINCT key FROM daily_stat_v1 ORDER BY key") { keys.append(SQLiteDB.columnText($0, 0)) }
        for key in keys { _ = try names.intern(key, .statKey) }
        try copy(
            "SELECT day, provider, model, key, value FROM daily_stat_v1",
            "INSERT INTO daily_stat VALUES (?, ?, ?, ?, ?)"
        ) { old, new in
            SQLiteDB.bindInt(new, 4, try names.intern(SQLiteDB.columnText(old, 3), .statKey))
            SQLiteDB.bindInt(new, 5, SQLiteDB.columnInt(old, 4))
            return try bindKey(old, new)
        }
        try copy(
            "SELECT path, inode, size, mtime, offset, state FROM file_cursor_v1",
            "INSERT INTO file_cursor VALUES (?, ?, ?, ?, ?, ?, ?)"
        ) { old, new in
            let path = LogPath(SQLiteDB.columnText(old, 0))
            SQLiteDB.bindInt(new, 1, try names.intern(path.directory, .directory))
            SQLiteDB.bindText(new, 2, path.name)
            copyInts(old, 1...4, new, at: 3)
            // A state that can't be read was already ignored, so it's dropped.
            let session = SQLiteDB.columnRawBytes(old, 5) { ClaudeLogParser.Session.decodeJSON($0) } ?? nil
            if let state = try session?.encodeCompact(modelID: { try names.intern($0, .model) }) {
                SQLiteDB.bindBlob(new, 7, state)
            } else {
                SQLiteDB.bindNull(new, 7)
            }
            return true
        }
        try copy(
            "SELECT id, day, model, input, output, cache_write, cache_write_1h, cache_read, stats FROM claude_message_v1",
            "INSERT INTO claude_message VALUES (?, ?, ?)"
        ) { old, new in
            guard let day = number(old, 1) else { return false }
            let tokens = TokenCounts(
                input: SQLiteDB.columnInt(old, 3), output: SQLiteDB.columnInt(old, 4),
                cacheWrite: SQLiteDB.columnInt(old, 5), cacheWrite1h: SQLiteDB.columnInt(old, 6),
                cacheRead: SQLiteDB.columnInt(old, 7))
            let stats = SQLiteDB.columnRawBytes(old, 8) { MessageStats.decode(from: $0) } ?? nil
            SQLiteDB.bindBlob(new, 1, CompactID(SQLiteDB.columnText(old, 0)).bytes)
            SQLiteDB.bindInt(new, 2, day)
            SQLiteDB.bindBlob(new, 3, try MessageData.encode(
                day: day, model: try names.intern(SQLiteDB.columnText(old, 2), .model), tokens: tokens, stats: stats
            ) { try names.intern($0, .tool) })
            return true
        }
        try copy(
            "SELECT message_id, position, day, model, input, output, cache_write, cache_write_1h, cache_read FROM claude_advisor_v1",
            "INSERT INTO claude_advisor VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
        ) { old, new in
            guard let day = number(old, 2) else { return false }
            SQLiteDB.bindBlob(new, 1, CompactID(SQLiteDB.columnText(old, 0)).bytes)
            SQLiteDB.bindInt(new, 2, SQLiteDB.columnInt(old, 1))
            SQLiteDB.bindInt(new, 3, day)
            SQLiteDB.bindInt(new, 4, try names.intern(SQLiteDB.columnText(old, 3), .model))
            copyInts(old, 4...8, new, at: 5)
            return true
        }
        try copy("SELECT id, day FROM claude_event_v1", "INSERT INTO claude_event VALUES (?, ?)") { old, new in
            guard let day = number(old, 1) else { return false }
            SQLiteDB.bindBlob(new, 1, CompactID(SQLiteDB.columnText(old, 0)).bytes)
            SQLiteDB.bindInt(new, 2, day)
            return true
        }

        db.finalizeStatements()
        for table in moved { try db.exec("DROP TABLE \(table)_v1") }
    }
}

/// A log's path, split so that a folder's name is stored once. `directory` keeps its final slash, so
/// the two joined are always the path again.
struct LogPath {
    var directory: String
    var name: String

    init(_ path: String) {
        let utf8 = path.utf8
        let start = utf8.lastIndex(of: 0x2F).map { utf8.index(after: $0) } ?? utf8.startIndex
        directory = String(path[..<start])
        name = String(path[start...])
    }
}

extension ProviderID {
    /// How the database writes a Provider. Never renumber these.
    var code: Int64 {
        switch self {
        case .claude: 0
        case .antigravity: 1
        case .gemini: 2
        case .codex: 3
        case .cursor: 4
        case .copilot: 5
        case .grok: 6
        }
    }

    init?(code: Int64) {
        switch code {
        case 0: self = .claude
        case 1: self = .antigravity
        case 2: self = .gemini
        case 3: self = .codex
        case 4: self = .cursor
        case 5: self = .copilot
        case 6: self = .grok
        default: return nil
        }
    }
}
