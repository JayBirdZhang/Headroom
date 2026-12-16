import Foundation
import SQLite3

/// Tiny wrapper over the system SQLite. Not thread-safe; owned by one actor.
final class SQLiteDB {
    private var db: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    static let busyTimeout: Int32 = 5000

    /// `incrementalVacuum` makes a new database able to give freed pages back to the disk. SQLite only
    /// takes it before anything is written, and switching to WAL writes the first page.
    init(path: String, incrementalVacuum: Bool = false) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            throw ProviderError.unexpected("Cannot open database at \(path)")
        }
        // The app, its history import child and the CLI share the file; wait out each other's writes.
        sqlite3_busy_timeout(db, Self.busyTimeout)
        // Connection-local pragmas take no disk write lock. Only switch journal_mode when not already WAL
        // so read-only opens don't acquire an unnecessary write lock.
        try exec("PRAGMA synchronous=NORMAL; PRAGMA cache_size=-2000;")
        let mode = try queryOne("PRAGMA journal_mode") { stmt in
            SQLiteDB.columnText(stmt, 0)
        }
        if mode?.lowercased() != "wal" {
            if incrementalVacuum, try queryOne("PRAGMA page_count", decode: { SQLiteDB.columnInt($0, 0) }) == 0 {
                try exec("PRAGMA auto_vacuum=INCREMENTAL")
            }
            try exec("PRAGMA journal_mode=WAL;")
        }
    }

    deinit {
        finalizeStatements()
        sqlite3_close_v2(db)
    }

    /// Lets go of every cached statement. None may be in use.
    func finalizeStatements() {
        for stmt in statements.values { sqlite3_finalize(stmt) }
        statements = [:]
    }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let message = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw ProviderError.unexpected("SQLite: \(message)")
        }
    }

    enum Value {
        case int(Int64)
        case text(String)
        case null
    }

    /// Runs a (cached) statement; returns rows as arrays of column values.
    @discardableResult
    func run(_ sql: String, _ params: [Value] = []) throws -> [[Value]] {
        let stmt = try prepare(sql)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        Self.bind(params, to: stmt)
        guard let rows = Self.collect(stmt) else {
            throw ProviderError.unexpected("SQLite: \(String(cString: sqlite3_errmsg(db)))")
        }
        return rows
    }

    /// A query on a handle this wrapper doesn't own (`CredentialDatabase`). nil if it fails.
    static func rows(_ handle: OpaquePointer, _ sql: String, _ params: [Value] = []) -> [[Value]]? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bind(params, to: stmt)
        return collect(stmt)
    }

    /// The first column of the first row as bytes, for a handle this wrapper doesn't own.
    static func blob(_ handle: OpaquePointer, _ sql: String, _ params: [Value] = []) -> [UInt8]? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bind(params, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, 0))
        guard count > 0, let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
        return Array(UnsafeRawBufferPointer(start: bytes, count: count))
    }

    static func hasTable(_ name: String, in handle: OpaquePointer) -> Bool {
        rows(handle, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [.text(name)])?.isEmpty == false
    }

    private static func bind(_ params: [Value], to stmt: OpaquePointer) {
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p {
            case let .int(v): sqlite3_bind_int64(stmt, idx, v)
            case let .text(s): sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
    }

    private static func collect(_ stmt: OpaquePointer) -> [[Value]]? {
        var rows: [[Value]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return rows }
            guard rc == SQLITE_ROW else { return nil }
            let n = sqlite3_column_count(stmt)
            var row: [Value] = []
            row.reserveCapacity(Int(n))
            for c in 0..<n {
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_INTEGER: row.append(.int(sqlite3_column_int64(stmt, c)))
                case SQLITE_NULL: row.append(.null)
                default: row.append(.text(String(cString: sqlite3_column_text(stmt, c))))
                }
            }
            rows.append(row)
        }
    }

    var changes: Int { Int(sqlite3_changes(db)) }
    var lastInsertedID: Int64 { sqlite3_last_insert_rowid(db) }

    /// Several reads that see the database at one moment, whatever other processes write meanwhile.
    func read<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN")
        do {
            let result = try body()
            try exec("COMMIT")
            return result
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try exec("COMMIT")
            return result
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    /// Runs a cached statement with direct binding, expecting no result rows.
    func execute(_ sql: String, bind: (OpaquePointer) -> Void = { _ in }) throws {
        let stmt = try prepare(sql)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        bind(stmt)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw ProviderError.unexpected("SQLite: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    /// Streams rows from a cached statement without boxing columns into `[Value]`.
    func query(_ sql: String, bind: (OpaquePointer) -> Void = { _ in }, row: (OpaquePointer) throws -> Void) throws {
        let stmt = try prepare(sql)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        bind(stmt)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return }
            guard rc == SQLITE_ROW else {
                throw ProviderError.unexpected("SQLite: \(String(cString: sqlite3_errmsg(db)))")
            }
            try row(stmt)
        }
    }

    /// Runs a cached statement and decodes the first row, or returns nil if no rows matched.
    func queryOne<T>(_ sql: String, bind: (OpaquePointer) -> Void = { _ in }, decode: (OpaquePointer) throws -> T) throws -> T? {
        let stmt = try prepare(sql)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        bind(stmt)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            throw ProviderError.unexpected("SQLite: \(String(cString: sqlite3_errmsg(db)))")
        }
        return try decode(stmt)
    }

    /// Borrows a cached statement for repeated stepping in a tight loop without per-row dictionary lookups.
    func withPrepared<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        let stmt = try prepare(sql)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        return try body(stmt)
    }

    /// Steps a prepared statement once and resets it for reuse.
    func stepPrepared(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        let ok = rc == SQLITE_DONE || rc == SQLITE_ROW
        sqlite3_reset(stmt)
        if !ok {
            throw ProviderError.unexpected("SQLite: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    @inline(__always)
    static func bindInt(_ stmt: OpaquePointer, _ idx: Int32, _ value: Int64) {
        sqlite3_bind_int64(stmt, idx, value)
    }

    @inline(__always)
    static func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        var s = value
        _ = s.withUTF8 { buf in
            if let base = buf.baseAddress {
                sqlite3_bind_text(stmt, idx, UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self), Int32(buf.count), SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_text(stmt, idx, "", 0, SQLITE_TRANSIENT)
            }
        }
    }

    @inline(__always)
    static func bindBlob(_ stmt: OpaquePointer, _ idx: Int32, _ bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { buf in
            // SQLite reads a null pointer as NULL rather than as no bytes.
            if let base = buf.baseAddress {
                sqlite3_bind_blob(stmt, idx, base, Int32(buf.count), SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_zeroblob(stmt, idx, 0)
            }
        }
    }

    @inline(__always)
    static func bindNull(_ stmt: OpaquePointer, _ idx: Int32) {
        sqlite3_bind_null(stmt, idx)
    }

    @inline(__always)
    static func columnInt(_ stmt: OpaquePointer, _ col: Int32) -> Int64 {
        sqlite3_column_int64(stmt, col)
    }

    @inline(__always)
    static func columnText(_ stmt: OpaquePointer, _ col: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, col) else { return "" }
        let len = Int(sqlite3_column_bytes(stmt, col))
        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    @inline(__always)
    static func columnOptionalText(_ stmt: OpaquePointer, _ col: Int32) -> String? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, col)
        else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, col))
        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    @inline(__always)
    static func columnRawBytes<T>(_ stmt: OpaquePointer, _ col: Int32, _ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL else { return nil }
        let ptr = sqlite3_column_blob(stmt, col)
        let len = Int(sqlite3_column_bytes(stmt, col))
        guard len > 0, let ptr else {
            return try body(UnsafeRawBufferPointer(start: nil, count: 0))
        }
        return try body(UnsafeRawBufferPointer(start: ptr, count: len))
    }

    @inline(__always)
    static func columnProvider(_ stmt: OpaquePointer, _ col: Int32) -> ProviderID? {
        guard let ptr = sqlite3_column_text(stmt, col) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, col))
        switch len {
        case 4:
            return memcmp(ptr, "grok", 4) == 0 ? .grok : nil
        case 5:
            return memcmp(ptr, "codex", 5) == 0 ? .codex : nil
        case 6:
            if memcmp(ptr, "claude", 6) == 0 { return .claude }
            if memcmp(ptr, "gemini", 6) == 0 { return .gemini }
            return memcmp(ptr, "cursor", 6) == 0 ? .cursor : nil
        case 7:
            return memcmp(ptr, "copilot", 7) == 0 ? .copilot : nil
        case 11:
            return memcmp(ptr, "antigravity", 11) == 0 ? .antigravity : nil
        default:
            return nil
        }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        if let cached = statements[sql] { return cached }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ProviderError.unexpected("SQLite prepare: \(String(cString: sqlite3_errmsg(db)))")
        }
        statements[sql] = stmt
        return stmt
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

extension SQLiteDB.Value {
    var int: Int64 { optionalInt ?? 0 }

    var optionalInt: Int64? {
        if case let .int(v) = self { return v }
        return nil
    }

    var text: String? {
        if case let .text(s) = self { return s }
        return nil
    }
}
