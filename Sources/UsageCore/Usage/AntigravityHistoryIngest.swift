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
        var changed: [(path: String, inode: Int64, stamp: String, next: Int64)] = []
        for path in Set(candidates.compactMap { AntigravityHistory.database(of: $0, under: roots) }).sorted() {
            guard let stamp = Self.stamp(path) else { continue }
            let signature = "\(stamp.size):\(stamp.mtime)" + (Self.stamp(path + "-wal").map { "/\($0.size):\($0.mtime)" } ?? "")
            let cursor = try db.run("SELECT inode, stamp, next FROM antigravity_cursor WHERE path = ?", [.text(path)]).first
            let sameFile = cursor?[0].int == stamp.inode
            if sameFile, cursor?[1].text == signature { continue }
            changed.append((path, stamp.inode, signature, sameFile ? cursor?[2].int ?? 0 : 0))
        }

        var result = IngestResult(filesScanned: 0, bytesRead: 0, recordsAdded: 0)
        for (index, file) in changed.enumerated() {
            // A database that can't be read now keeps its cursor and is tried on its next change.
            if let reading = AntigravityHistory.read(database: URL(fileURLWithPath: file.path), from: file.next) {
                try db.transaction {
                    var hours = StatBatch()
                    for row in reading.rows {
                        try db.run("INSERT OR IGNORE INTO antigravity_response (key) VALUES (?)", [.text(row.key)])
                        guard db.changes > 0 else { continue }
                        let (day, localHour) = DayKey.dayAndHour(for: row.record.timestamp)
                        try addTokens(day: day, provider: .antigravity,
                                      model: row.record.model, row.record.tokens)
                        let hour = StatKey.hourTokens(localHour)
                        hours.add(StatEvent(timestamp: row.record.timestamp, values: [hour: row.record.tokens.total]),
                                  provider: .antigravity, model: row.record.model)
                        result.recordsAdded += 1
                    }
                    try write(hours)
                    try db.run("INSERT OR REPLACE INTO antigravity_cursor (path, inode, stamp, next) VALUES (?, ?, ?, ?)",
                               [.text(file.path), .int(file.inode), .text(file.stamp), .int(reading.next)])
                }
                result.filesScanned += 1
            }
            progress?(IngestProgress(filesDone: index + 1, filesTotal: changed.count))
        }
        return result
    }
}
