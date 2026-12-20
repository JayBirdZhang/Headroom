import Foundation

extension UsageStore {
    /// `stamp` is the database's and its WAL's size and mtime at the last read, `next` the first
    /// generation that wasn't finished then. Response keys are kept for good.
    static let antigravityHistorySchema = """
    CREATE TABLE IF NOT EXISTS antigravity_cursor (
        path TEXT PRIMARY KEY, inode INTEGER NOT NULL, stamp TEXT NOT NULL, next INTEGER NOT NULL
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS antigravity_response (key TEXT PRIMARY KEY) WITHOUT ROWID;
    """

    private struct AntigravityCursor {
        var inode: Int64
        var stamp: String
        var next: Int64
    }

    /// Checks only the changed conversations when called from the log watcher. agy writes to a
    /// conversation's WAL, so a change there counts as a change to its database.
    @discardableResult
    public func ingestAntigravity(
        roots: [URL] = AntigravityHistory.conversationsRoots(), only: Set<String>? = nil,
        progress: (@Sendable (IngestProgress) -> Void)? = nil
    ) throws -> IngestResult {
        let candidates = only.map(Array.init) ?? roots.flatMap { root in
            ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).map { root.path + "/" + $0 }
        }
        var knownCursors: [String: AntigravityCursor] = [:]
        if only == nil {
            try db.query("SELECT path, inode, stamp, next FROM antigravity_cursor") { stmt in
                knownCursors[SQLiteDB.columnText(stmt, 0)] = AntigravityCursor(
                    inode: SQLiteDB.columnInt(stmt, 1),
                    stamp: SQLiteDB.columnText(stmt, 2),
                    next: SQLiteDB.columnInt(stmt, 3))
            }
        }

        var changed: [(path: String, inode: Int64, stamp: String, next: Int64)] = []
        for path in Set(candidates.compactMap { AntigravityHistory.database(of: $0, under: roots) }).inOrder(<) {
            guard let stamp = Self.stamp(path) else { continue }
            let signature = "\(stamp.size):\(stamp.mtime)" + (Self.stamp(path + "-wal").map { "/\($0.size):\($0.mtime)" } ?? "")
            let cursor: AntigravityCursor?
            if only == nil {
                cursor = knownCursors[path]
            } else {
                cursor = try db.queryOne(
                    "SELECT inode, stamp, next FROM antigravity_cursor WHERE path = ?",
                    bind: { SQLiteDB.bindText($0, 1, path) }
                ) { stmt in
                    AntigravityCursor(
                        inode: SQLiteDB.columnInt(stmt, 0),
                        stamp: SQLiteDB.columnText(stmt, 1),
                        next: SQLiteDB.columnInt(stmt, 2))
                }
            }
            let sameFile = cursor?.inode == stamp.inode
            if sameFile, cursor?.stamp == signature { continue }
            changed.append((path, stamp.inode, signature, sameFile ? cursor?.next ?? 0 : 0))
        }

        var result = IngestResult(filesScanned: 0, bytesRead: 0, recordsAdded: 0)
        guard !changed.isEmpty else { return result }
        let batchSize = 50
        var index = 0
        while index < changed.count {
            let batch = changed[index..<min(index + batchSize, changed.count)]
            var readings: [(file: (path: String, inode: Int64, stamp: String, next: Int64), reading: AntigravityHistory.Reading)] = []
            readings.reserveCapacity(batch.count)
            for file in batch {
                // A database that can't be read now keeps its cursor and is tried on its next change.
                if let reading = AntigravityHistory.read(database: URL(fileURLWithPath: file.path), from: file.next) {
                    readings.append((file, reading))
                }
            }
            if !readings.isEmpty {
                try write {
                    var tokenBatch = TokenBatch()
                    var statBatch = StatBatch()
                    // In key order, so each page is visited once. Of two copies the first still counts.
                    let rows = readings.flatMap(\.reading.rows).enumerated().sorted {
                        $0.element.key == $1.element.key ? $0.offset < $1.offset : $0.element.key.utf8.lexicographicallyPrecedes($1.element.key.utf8)
                    }
                    try db.withPrepared("INSERT OR IGNORE INTO antigravity_response (key) VALUES (?)") { stmt in
                        for (_, row) in rows {
                            SQLiteDB.bindText(stmt, 1, row.key)
                            try db.stepPrepared(stmt)
                            guard db.changes > 0 else { continue }
                            let (day, localHour) = DayKey.dayAndHour(for: row.record.timestamp)
                            tokenBatch.addTokens(day: day, provider: .antigravity, model: row.record.model, row.record.tokens)
                            statBatch.add(
                                day: day, provider: .antigravity, model: row.record.model,
                                key: StatKey.hourTokens(localHour), value: row.record.tokens.total)
                            result.recordsAdded += 1
                        }
                    }
                    try db.withPrepared("INSERT OR REPLACE INTO antigravity_cursor (path, inode, stamp, next) VALUES (?, ?, ?, ?)") { stmt in
                        for (file, reading) in readings {
                            SQLiteDB.bindText(stmt, 1, file.path)
                            SQLiteDB.bindInt(stmt, 2, file.inode)
                            SQLiteDB.bindText(stmt, 3, file.stamp)
                            SQLiteDB.bindInt(stmt, 4, reading.next)
                            try db.stepPrepared(stmt)
                            result.filesScanned += 1
                        }
                    }
                    try flush(tokenBatch)
                    try write(statBatch)
                }
            }
            index += batch.count
            progress?(IngestProgress(filesDone: index, filesTotal: changed.count))
        }
        return result
    }
}
