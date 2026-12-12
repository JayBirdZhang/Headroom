import Foundation
import os
import SQLite3

/// A row of the daily aggregate (ADR 0003).
public struct DailyUsage: Sendable, Hashable {
    public var day: String  // yyyy-MM-dd, local calendar day
    public var provider: ProviderID
    public var model: String
    public var tokens: TokenCounts
    /// The part of `tokens` from long requests, by Context Band, for Long-context Prices.
    public var long: [Int64: TokenCounts]

    public init(day: String, provider: ProviderID, model: String, tokens: TokenCounts, long: [Int64: TokenCounts] = [:]) {
        self.day = day
        self.provider = provider
        self.model = model
        self.tokens = tokens
        self.long = long
    }
}

/// Requests are filed by how far their context goes past these sizes, so Long-context Prices can
/// be applied at display time whatever tiers models.dev lists then. Each request is in one band:
/// the largest size its context exceeds. A tier at a size between two bands is applied from the
/// next band up.
public enum ContextBand {
    public static let sizes: [Int64] = [100_000, 200_000, 272_000, 400_000, 1_000_000]

    public static func of(_ tokens: TokenCounts) -> Int64? {
        sizes.last { tokens.context > $0 }
    }
}

/// A row of the activity counters (ADR 0006).
public struct DailyStat: Sendable, Hashable {
    public var day: String
    public var provider: ProviderID
    public var model: String
    public var key: String
    public var value: Int64

    public init(day: String, provider: ProviderID, model: String, key: String, value: Int64) {
        self.day = day
        self.provider = provider
        self.model = model
        self.key = key
        self.value = value
    }
}

/// Persistent store of daily token totals plus per-file read cursors, so history survives CLIs
/// deleting their logs and each ingest only reads appended bytes.
public actor UsageStore {
    let db: SQLiteDB
    private static let schemaVersion: Int64 = 1

    public init(path: URL = Paths.appSupport.appendingPathComponent("usage.sqlite")) throws {
        let db = try SQLiteDB(path: path.path)
        let version = try db.queryOne("PRAGMA user_version") { SQLiteDB.columnInt($0, 0) } ?? 0
        if version < Self.schemaVersion {
            try db.transaction {
                let current = try db.queryOne("PRAGMA user_version") { SQLiteDB.columnInt($0, 0) } ?? 0
                if current < Self.schemaVersion {
                    try db.exec(Self.schema + Self.antigravityHistorySchema + "PRAGMA user_version = \(Self.schemaVersion);")
                }
            }
        }
        self.db = db
    }

    private static let schema = """
    CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID;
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

    // MARK: Ingestion

    public struct IngestProgress: Sendable {
        public var filesDone: Int
        public var filesTotal: Int
    }

    public struct IngestResult: Sendable {
        public var filesScanned: Int
        public var bytesRead: Int64
        public var recordsAdded: Int
    }

    public static var claudeRoots: [URL] { Paths.claudeLogRoots() }
    public static var antigravityRoots: [URL] { AntigravityHistory.conversationsRoots() }
    public static var logRoots: [URL] { claudeRoots + antigravityRoots }

    /// Ingests every source. With `only`, just those log paths are checked instead of walking every root.
    @discardableResult
    public func ingestAll(
        only: Set<String>? = nil,
        progress: (@Sendable (IngestProgress) -> Void)? = nil) throws -> IngestResult
    {
        try ingestAll(only: only, claudeRoots: Self.claudeRoots, antigravityRoots: Self.antigravityRoots, progress: progress)
    }

    @discardableResult
    func ingestAll(
        only: Set<String>?, claudeRoots: [URL], antigravityRoots: [URL],
        progress: (@Sendable (IngestProgress) -> Void)? = nil
    ) throws -> IngestResult {
        var total = try ingestAntigravity(roots: antigravityRoots, only: only, progress: progress)
        let claude = try ingestClaude(roots: claudeRoots, only: only, progress: progress)
        total.filesScanned += claude.filesScanned
        total.bytesRead += claude.bytesRead
        total.recordsAdded += claude.recordsAdded
        try pruneClaudeMessagesDaily()
        return total
    }

    /// Reads only bytes appended since the last run of each changed Claude transcript.
    @discardableResult
    public func ingestClaude(
        roots: [URL] = UsageStore.claudeRoots,
        only: Set<String>? = nil,
        progress: (@Sendable (IngestProgress) -> Void)? = nil) throws -> IngestResult
    {
        var changed: [(String, FileStamp)] = []
        var knownStamps: [String: FileStamp] = [:]
        let bulkLoaded: Bool
        if let only {
            bulkLoaded = false
            let rootPaths = roots.map { $0.path + "/" }
            for path in only where path.hasSuffix(".jsonl") && rootPaths.contains(where: path.hasPrefix) {
                if let stamp = Self.stamp(path), try isChanged(path, stamp) { changed.append((path, stamp)) }
            }
        } else {
            bulkLoaded = true
            try db.query("SELECT path, inode, size, mtime FROM file_cursor") { stmt in
                let path = SQLiteDB.columnText(stmt, 0)
                knownStamps[path] = FileStamp(
                    inode: SQLiteDB.columnInt(stmt, 1),
                    size: SQLiteDB.columnInt(stmt, 2),
                    mtime: SQLiteDB.columnInt(stmt, 3))
            }
            for root in roots {
                try Self.walkJSONL(root.path) { path, stamp in
                    if knownStamps[path] != stamp { changed.append((path, stamp)) }
                }
            }
        }
        // Oldest first, so a fork's parent is ingested before the fork when both are new.
        changed.sort { $0.1.mtime < $1.1.mtime }

        var result = IngestResult(filesScanned: 0, bytesRead: 0, recordsAdded: 0)
        guard !changed.isEmpty else { return result }
        let batchSize = 200
        do {
            nonisolated(unsafe) let readBuffer = JSONLReader.Buffer()
            var index = 0
            while index < changed.count {
                let batch = changed[index..<min(index + batchSize, changed.count)]
                try db.transaction {
                    var tokenBatch = TokenBatch()
                    var statBatch = StatBatch()
                    var scratchBuf: [UInt8] = []
                    scratchBuf.reserveCapacity(512)
                    let insertMessageStmt = try db.prepare("""
                    INSERT OR IGNORE INTO claude_message (id, day, model, input, output, cache_write, cache_write_1h, cache_read, stats)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """)
                    let insertEventStmt = try db.prepare("INSERT OR IGNORE INTO claude_event (id, day) VALUES (?, ?)")
                    let saveCursorStmt = try db.prepare("""
                    INSERT OR REPLACE INTO file_cursor (path, inode, size, mtime, offset, state)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """)
                    defer {
                        sqlite3_reset(insertMessageStmt); sqlite3_clear_bindings(insertMessageStmt)
                        sqlite3_reset(insertEventStmt); sqlite3_clear_bindings(insertEventStmt)
                        sqlite3_reset(saveCursorStmt); sqlite3_clear_bindings(saveCursorStmt)
                    }

                    for (path, stamp) in batch {
                        let (read, added) = try autoreleasepool {
                            let resumed: (offset: Int64, session: ClaudeLogParser.Session?)?
                            if bulkLoaded {
                                if let oldStamp = knownStamps[path],
                                   oldStamp.inode == stamp.inode,
                                   stamp.size > oldStamp.size || stamp == oldStamp
                                {
                                    resumed = try loadResumableCursor(path: path)
                                } else {
                                    resumed = nil
                                }
                            } else {
                                resumed = try loadResumableCursor(path: path, matching: stamp)
                            }
                            return try ingestClaudeFile(
                                path: path, stamp: stamp, resumed: resumed, buffer: readBuffer,
                                tokens: &tokenBatch, stats: &statBatch, scratchBuf: &scratchBuf,
                                insertMessageStmt: insertMessageStmt,
                                insertEventStmt: insertEventStmt,
                                saveCursorStmt: saveCursorStmt)
                        }
                        if bulkLoaded { knownStamps[path] = stamp }
                        result.filesScanned += 1
                        result.bytesRead += read
                        result.recordsAdded += added
                    }
                    try flush(tokenBatch)
                    try write(statBatch)
                }
                index += batch.count
                progress?(IngestProgress(filesDone: index, filesTotal: changed.count))
            }
        }
        if result.filesScanned > batchSize {
            // A large import leaves the malloc heap full of freed pages; hand them back to the OS
            // so the idle footprint stays small.
            try? db.exec("PRAGMA shrink_memory")
            malloc_zone_pressure_relief(nil, 0)
        }
        return result
    }

    private func isChanged(_ path: String, _ stamp: FileStamp) throws -> Bool {
        let known = try db.queryOne(
            "SELECT inode, size, mtime FROM file_cursor WHERE path = ?",
            bind: { SQLiteDB.bindText($0, 1, path) }
        ) { stmt in
            FileStamp(
                inode: SQLiteDB.columnInt(stmt, 0),
                size: SQLiteDB.columnInt(stmt, 1),
                mtime: SQLiteDB.columnInt(stmt, 2))
        }
        guard let known else { return true }
        return known != stamp
    }

    private enum PendingClaudeEvent {
        case prompt(id: String, at: Date, model: String)
        case edit(id: String, at: Date, model: String, added: Int64, removed: Int64)
        case compaction(id: String, at: Date, model: String, dropped: Int64)

        var id: String {
            switch self {
            case let .prompt(id, _, _): id
            case let .edit(id, _, _, _, _): id
            case let .compaction(id, _, _, _): id
            }
        }

        var at: Date {
            switch self {
            case let .prompt(_, at, _): at
            case let .edit(_, at, _, _, _): at
            case let .compaction(_, at, _, _): at
            }
        }
    }

    private func ingestClaudeFile(
        path: String, stamp: FileStamp,
        resumed: (offset: Int64, session: ClaudeLogParser.Session?)?,
        buffer: JSONLReader.Buffer,
        tokens: inout TokenBatch,
        stats: inout StatBatch,
        scratchBuf: inout [UInt8],
        insertMessageStmt: OpaquePointer,
        insertEventStmt: OpaquePointer,
        saveCursorStmt: OpaquePointer
    ) throws -> (Int64, Int) {
        // Counting is per message id and idempotent, so a replaced or truncated file can simply
        // be re-read from the start.
        var offset: Int64 = 0
        var session = ClaudeLogParser.Session(subagentFile: path.contains("/subagents/"))
        if let resumed {
            offset = resumed.offset
            if let decoded = resumed.session {
                session = decoded
            }
        }

        // Merge within the file first: streaming writes several lines per message.
        var latest: [String: ClaudeMessage] = [:]
        var order: [String] = []
        var events: [PendingClaudeEvent] = []
        let endOffset = try JSONLReader.forEachLine(url: URL(fileURLWithPath: path), from: offset, buffer: buffer) { line in
            for event in session.consume(line: line) {
                switch event {
                case let .message(m):
                    if latest[m.entry.messageID] != nil {
                        latest[m.entry.messageID]!.merge(m)
                    } else {
                        latest[m.entry.messageID] = ClaudeMessage(m)
                        order.append(m.entry.messageID)
                    }
                case let .prompt(id, at, model):
                    events.append(.prompt(id: "p:" + id, at: at, model: model))
                case let .edit(id, at, model, added, removed):
                    events.append(.edit(id: "e:" + id, at: at, model: model, added: added, removed: removed))
                case let .compaction(id, at, model, dropped):
                    events.append(.compaction(id: "c:" + id, at: at, model: model, dropped: dropped))
                }
            }
        }

        var added = 0
        for id in order {
            guard let message = latest[id] else { continue }
            if try upsertClaudeMessage(
                id: id, message,
                tokens: &tokens, stats: &stats, scratchBuf: &scratchBuf,
                insertMessageStmt: insertMessageStmt)
            {
                added += 1
            }
        }
        for event in events {
            let day = DayKey.string(for: event.at)
            SQLiteDB.bindText(insertEventStmt, 1, event.id)
            SQLiteDB.bindText(insertEventStmt, 2, day)
            try db.stepPrepared(insertEventStmt)
            if db.changes > 0 {
                switch event {
                case let .prompt(_, _, model):
                    stats.add(day: day, provider: .claude, model: model, key: StatKey.prompts, value: 1)
                case let .edit(_, _, model, addedLines, removedLines):
                    stats.add(day: day, provider: .claude, model: model, key: StatKey.linesAdded, value: addedLines)
                    stats.add(day: day, provider: .claude, model: model, key: StatKey.linesRemoved, value: removedLines)
                case let .compaction(_, _, model, dropped):
                    stats.add(day: day, provider: .claude, model: model, key: StatKey.compactions, value: 1)
                    stats.add(day: day, provider: .claude, model: model, key: StatKey.compactedTokens, value: dropped)
                }
            }
        }
        scratchBuf.removeAll(keepingCapacity: true)
        session.encodeUTF8(into: &scratchBuf)
        SQLiteDB.bindText(saveCursorStmt, 1, path)
        SQLiteDB.bindInt(saveCursorStmt, 2, stamp.inode)
        SQLiteDB.bindInt(saveCursorStmt, 3, stamp.size)
        SQLiteDB.bindInt(saveCursorStmt, 4, stamp.mtime)
        SQLiteDB.bindInt(saveCursorStmt, 5, endOffset)
        scratchBuf.withUnsafeBufferPointer { SQLiteDB.bindBytesAsText(saveCursorStmt, 6, $0) }
        try db.stepPrepared(saveCursorStmt)
        return (endOffset - offset, added)
    }

    /// Records a message's usage, advisor calls and activity, replacing any earlier count for the same id.
    /// Returns true for a message seen for the first time.
    private func upsertClaudeMessage(
        id: String, _ message: ClaudeMessage,
        tokens: inout TokenBatch,
        stats: inout StatBatch,
        scratchBuf: inout [UInt8],
        insertMessageStmt: OpaquePointer
    ) throws -> Bool {
        let record = message.record
        let normalizedAdvisors: [ClaudeLogParser.AdvisorUsage] = message.advisors.isEmpty ? [] : message.advisors.map {
            ClaudeLogParser.AdvisorUsage(position: $0.position, model: ModelName.normalize($0.model), tokens: $0.tokens)
        }
        let day = DayKey.string(for: record.timestamp)
        let model = ModelName.normalize(record.model)
        let newStats = MessageStats(message)

        // Common case: brand-new message. INSERT OR IGNORE combines existence check + insert in one B-tree op.
        scratchBuf.removeAll(keepingCapacity: true)
        newStats.encodeUTF8(into: &scratchBuf)
        SQLiteDB.bindText(insertMessageStmt, 1, id)
        SQLiteDB.bindText(insertMessageStmt, 2, day)
        SQLiteDB.bindText(insertMessageStmt, 3, model)
        SQLiteDB.bindInt(insertMessageStmt, 4, record.tokens.input)
        SQLiteDB.bindInt(insertMessageStmt, 5, record.tokens.output)
        SQLiteDB.bindInt(insertMessageStmt, 6, record.tokens.cacheWrite)
        SQLiteDB.bindInt(insertMessageStmt, 7, record.tokens.cacheWrite1h)
        SQLiteDB.bindInt(insertMessageStmt, 8, record.tokens.cacheRead)
        scratchBuf.withUnsafeBufferPointer { SQLiteDB.bindBytesAsText(insertMessageStmt, 9, $0) }
        try db.stepPrepared(insertMessageStmt)

        if db.changes > 0 {
            tokens.addTokens(day: day, provider: .claude, model: model, record.tokens)
            if !normalizedAdvisors.isEmpty {
                try syncClaudeAdvisors(messageID: id, day: day, existing: [], desired: normalizedAdvisors, tokens: &tokens)
            }
            stats.addNewMessage(day: day, provider: .claude, model: model, stats: newStats, tokens: record.tokens)
            return true
        }

        // Duplicate or updated message: load the stored row and merge.
        let existing = try db.queryOne(
            "SELECT day, model, input, output, cache_write, cache_write_1h, cache_read, stats FROM claude_message WHERE id = ?",
            bind: { SQLiteDB.bindText($0, 1, id) }
        ) { stmt -> (day: String, model: String, tokens: TokenCounts, stats: MessageStats?) in
            let oldTokens = TokenCounts(
                input: SQLiteDB.columnInt(stmt, 2),
                output: SQLiteDB.columnInt(stmt, 3),
                cacheWrite: SQLiteDB.columnInt(stmt, 4),
                cacheWrite1h: SQLiteDB.columnInt(stmt, 5),
                cacheRead: SQLiteDB.columnInt(stmt, 6))
            let oldStats = SQLiteDB.columnRawBytes(stmt, 7) { MessageStats.decode(from: $0) } ?? nil
            return (SQLiteDB.columnText(stmt, 0), SQLiteDB.columnText(stmt, 1), oldTokens, oldStats)
        }
        guard let e = existing else { return false }

        let old = e.tokens
        let oldAdvisors = try loadClaudeAdvisors(messageID: id)
        let replaceUsage = TokenCounts.shouldReplaceUsage(
            oldTokens: old, oldAdvisors: oldAdvisors.map(\.usage),
            newTokens: record.tokens, newAdvisors: normalizedAdvisors)
        let final = replaceUsage ? record.tokens : old
        let finalAdvisors = replaceUsage ? normalizedAdvisors : oldAdvisors.map(\.usage)
        let oldStats = e.stats
        let mergedStats = newStats.merged(with: oldStats)
        let tokensChanged = final != old
        let advisorsChanged = replaceUsage && finalAdvisors != oldAdvisors.map(\.usage)
        guard tokensChanged || advisorsChanged || mergedStats != oldStats else { return false }

        let oldDay = e.day
        let oldModel = e.model
        if tokensChanged {
            tokens.addDaily(day: oldDay, provider: .claude, model: oldModel, -old)
            tokens.addDaily(day: oldDay, provider: .claude, model: oldModel, final)
            if let band = ContextBand.of(old) {
                tokens.addLong(day: oldDay, provider: .claude, model: oldModel, band: band, -old)
            }
            if let band = ContextBand.of(final) {
                tokens.addLong(day: oldDay, provider: .claude, model: oldModel, band: band, final)
            }
        }
        if advisorsChanged {
            try syncClaudeAdvisors(messageID: id, day: oldDay, existing: oldAdvisors, desired: finalAdvisors, tokens: &tokens)
        }
        if tokensChanged || mergedStats != oldStats {
            stats.replace(
                day: oldDay, provider: .claude, model: oldModel,
                old: oldStats?.contributions(tokens: old) ?? [:], new: mergedStats.contributions(tokens: final))
            if final.context < old.context {
                // Flush pending batch stats so SQLite has the exact current peak before lowering it.
                try write(stats)
                stats = StatBatch()
                // A complete copy can carry less context than its preliminary line: drop the peak
                // that line set to the largest of the day's other messages.
                let others = try db.queryOne("""
                SELECT max(input + cache_write + cache_write_1h + cache_read) FROM claude_message
                WHERE day = ? AND model = ? AND id != ?
                """, bind: { stmt in
                    SQLiteDB.bindText(stmt, 1, oldDay)
                    SQLiteDB.bindText(stmt, 2, oldModel)
                    SQLiteDB.bindText(stmt, 3, id)
                }) { SQLiteDB.columnInt($0, 0) } ?? 0
                try db.execute("""
                UPDATE daily_stat SET value = ? WHERE day = ? AND provider = 'claude' AND model = ? AND key = ? AND value = ?
                """) { stmt in
                    SQLiteDB.bindInt(stmt, 1, others)
                    SQLiteDB.bindText(stmt, 2, oldDay)
                    SQLiteDB.bindText(stmt, 3, oldModel)
                    SQLiteDB.bindText(stmt, 4, StatKey.contextMax)
                    SQLiteDB.bindInt(stmt, 5, old.context)
                }
            }
            stats.addMaximum(day: oldDay, provider: .claude, model: oldModel, StatKey.contextMax, final.context)
            scratchBuf.removeAll(keepingCapacity: true)
            mergedStats.encodeUTF8(into: &scratchBuf)
            try db.execute("""
            UPDATE claude_message SET input = ?, output = ?, cache_write = ?, cache_write_1h = ?, cache_read = ?, stats = ? WHERE id = ?
            """) { stmt in
                SQLiteDB.bindInt(stmt, 1, final.input)
                SQLiteDB.bindInt(stmt, 2, final.output)
                SQLiteDB.bindInt(stmt, 3, final.cacheWrite)
                SQLiteDB.bindInt(stmt, 4, final.cacheWrite1h)
                SQLiteDB.bindInt(stmt, 5, final.cacheRead)
                scratchBuf.withUnsafeBufferPointer { SQLiteDB.bindBytesAsText(stmt, 6, $0) }
                SQLiteDB.bindText(stmt, 7, id)
            }
        }
        return false
    }

    private struct StoredAdvisor {
        var id: String
        var day: String
        var usage: ClaudeLogParser.AdvisorUsage
    }

    private static func advisorKey(messageID: String, position: Int) -> String {
        "\(messageID):advisor:\(position)"
    }

    private func loadClaudeAdvisors(messageID: String) throws -> [StoredAdvisor] {
        var advisors: [StoredAdvisor] = []
        try db.query("""
        SELECT id, position, day, model, input, output, cache_write, cache_write_1h, cache_read
        FROM claude_advisor WHERE message_id = ? ORDER BY position
        """, bind: { SQLiteDB.bindText($0, 1, messageID) }) { stmt in
            advisors.append(StoredAdvisor(
                id: SQLiteDB.columnText(stmt, 0),
                day: SQLiteDB.columnText(stmt, 2),
                usage: ClaudeLogParser.AdvisorUsage(
                    position: Int(SQLiteDB.columnInt(stmt, 1)),
                    model: SQLiteDB.columnText(stmt, 3),
                    tokens: TokenCounts(
                        input: SQLiteDB.columnInt(stmt, 4),
                        output: SQLiteDB.columnInt(stmt, 5),
                        cacheWrite: SQLiteDB.columnInt(stmt, 6),
                        cacheWrite1h: SQLiteDB.columnInt(stmt, 7),
                        cacheRead: SQLiteDB.columnInt(stmt, 8)))))
        }
        return advisors
    }

    /// Reconciles stored advisor calls for a message against `desired`, undoing and deleting stale
    /// entries and recording any new or updated ones under their own models.
    private func syncClaudeAdvisors(
        messageID: String, day: String, existing: [StoredAdvisor], desired: [ClaudeLogParser.AdvisorUsage],
        tokens: inout TokenBatch
    ) throws {
        let existingByID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        let desiredByID = Dictionary(uniqueKeysWithValues: desired.map { (Self.advisorKey(messageID: messageID, position: $0.position), $0) })

        for (advisorID, old) in existingByID {
            guard desiredByID[advisorID] != old.usage else { continue }
            tokens.addDaily(day: old.day, provider: .claude, model: old.usage.model, -old.usage.tokens)
            if let band = ContextBand.of(old.usage.tokens) {
                tokens.addLong(day: old.day, provider: .claude, model: old.usage.model, band: band, -old.usage.tokens)
            }
            if desiredByID[advisorID] == nil {
                try db.execute("DELETE FROM claude_advisor WHERE id = ?") { SQLiteDB.bindText($0, 1, advisorID) }
            }
        }
        for advisor in desired {
            let advisorID = Self.advisorKey(messageID: messageID, position: advisor.position)
            if let old = existingByID[advisorID], old.usage == advisor { continue }
            let targetDay = existingByID[advisorID]?.day ?? day
            tokens.addTokens(day: targetDay, provider: .claude, model: advisor.model, advisor.tokens)
            try db.execute("""
            INSERT OR REPLACE INTO claude_advisor
                (id, message_id, position, day, model, input, output, cache_write, cache_write_1h, cache_read)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """) { stmt in
                SQLiteDB.bindText(stmt, 1, advisorID)
                SQLiteDB.bindText(stmt, 2, messageID)
                SQLiteDB.bindInt(stmt, 3, Int64(advisor.position))
                SQLiteDB.bindText(stmt, 4, targetDay)
                SQLiteDB.bindText(stmt, 5, advisor.model)
                SQLiteDB.bindInt(stmt, 6, advisor.tokens.input)
                SQLiteDB.bindInt(stmt, 7, advisor.tokens.output)
                SQLiteDB.bindInt(stmt, 8, advisor.tokens.cacheWrite)
                SQLiteDB.bindInt(stmt, 9, advisor.tokens.cacheWrite1h)
                SQLiteDB.bindInt(stmt, 10, advisor.tokens.cacheRead)
            }
        }
    }

    // MARK: Activity stats

    func write(_ batch: StatBatch) throws {
        if !batch.sums.isEmpty {
            try db.withPrepared("""
            INSERT INTO daily_stat (day, provider, model, key, value) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(day, provider, model, key) DO UPDATE SET value = value + excluded.value
            """) { stmt in
                for (slot, value) in batch.sums where value != 0 {
                    SQLiteDB.bindText(stmt, 1, slot.day)
                    SQLiteDB.bindText(stmt, 2, slot.provider.rawValue)
                    SQLiteDB.bindText(stmt, 3, slot.model)
                    SQLiteDB.bindText(stmt, 4, slot.key)
                    SQLiteDB.bindInt(stmt, 5, value)
                    try db.stepPrepared(stmt)
                }
            }
        }
        if !batch.maxima.isEmpty {
            try db.withPrepared("""
            INSERT INTO daily_stat (day, provider, model, key, value) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(day, provider, model, key) DO UPDATE SET value = max(value, excluded.value)
            """) { stmt in
                for (slot, value) in batch.maxima where value > 0 {
                    SQLiteDB.bindText(stmt, 1, slot.day)
                    SQLiteDB.bindText(stmt, 2, slot.provider.rawValue)
                    SQLiteDB.bindText(stmt, 3, slot.model)
                    SQLiteDB.bindText(stmt, 4, slot.key)
                    SQLiteDB.bindInt(stmt, 5, value)
                    try db.stepPrepared(stmt)
                }
            }
        }
    }

    func flush(_ batch: TokenBatch) throws {
        if !batch.daily.isEmpty {
            try db.withPrepared("""
            INSERT INTO daily_usage (day, provider, model, input, output, cache_write, cache_write_1h, cache_read)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(day, provider, model) DO UPDATE SET
                input = input + excluded.input,
                output = output + excluded.output,
                cache_write = cache_write + excluded.cache_write,
                cache_write_1h = cache_write_1h + excluded.cache_write_1h,
                cache_read = cache_read + excluded.cache_read
            """) { stmt in
                for (key, t) in batch.daily {
                    if t == TokenCounts() && batch.dailyTouchedNegative.contains(key) { continue }
                    SQLiteDB.bindText(stmt, 1, key.day)
                    SQLiteDB.bindText(stmt, 2, key.provider.rawValue)
                    SQLiteDB.bindText(stmt, 3, key.model)
                    SQLiteDB.bindInt(stmt, 4, t.input)
                    SQLiteDB.bindInt(stmt, 5, t.output)
                    SQLiteDB.bindInt(stmt, 6, t.cacheWrite)
                    SQLiteDB.bindInt(stmt, 7, t.cacheWrite1h)
                    SQLiteDB.bindInt(stmt, 8, t.cacheRead)
                    try db.stepPrepared(stmt)
                }
            }
        }
        if !batch.dailyTouchedNegative.isEmpty {
            try db.withPrepared("""
            DELETE FROM daily_usage
            WHERE day = ? AND provider = ? AND model = ?
              AND input = 0 AND output = 0 AND cache_write = 0 AND cache_write_1h = 0 AND cache_read = 0
            """) { stmt in
                for key in batch.dailyTouchedNegative {
                    SQLiteDB.bindText(stmt, 1, key.day)
                    SQLiteDB.bindText(stmt, 2, key.provider.rawValue)
                    SQLiteDB.bindText(stmt, 3, key.model)
                    try db.stepPrepared(stmt)
                }
            }
        }
        if !batch.long.isEmpty {
            try db.withPrepared("""
            INSERT INTO daily_long_context (day, provider, model, band, input, output, cache_write, cache_write_1h, cache_read)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(day, provider, model, band) DO UPDATE SET
                input = input + excluded.input,
                output = output + excluded.output,
                cache_write = cache_write + excluded.cache_write,
                cache_write_1h = cache_write_1h + excluded.cache_write_1h,
                cache_read = cache_read + excluded.cache_read
            """) { stmt in
                for (key, t) in batch.long {
                    if t == TokenCounts() && batch.longTouchedNegative.contains(key) { continue }
                    SQLiteDB.bindText(stmt, 1, key.day)
                    SQLiteDB.bindText(stmt, 2, key.provider.rawValue)
                    SQLiteDB.bindText(stmt, 3, key.model)
                    SQLiteDB.bindInt(stmt, 4, key.band)
                    SQLiteDB.bindInt(stmt, 5, t.input)
                    SQLiteDB.bindInt(stmt, 6, t.output)
                    SQLiteDB.bindInt(stmt, 7, t.cacheWrite)
                    SQLiteDB.bindInt(stmt, 8, t.cacheWrite1h)
                    SQLiteDB.bindInt(stmt, 9, t.cacheRead)
                    try db.stepPrepared(stmt)
                }
            }
        }
        if !batch.longTouchedNegative.isEmpty {
            try db.withPrepared("""
            DELETE FROM daily_long_context
            WHERE day = ? AND provider = ? AND model = ? AND band = ?
              AND input = 0 AND output = 0 AND cache_write = 0 AND cache_write_1h = 0 AND cache_read = 0
            """) { stmt in
                for key in batch.longTouchedNegative {
                    SQLiteDB.bindText(stmt, 1, key.day)
                    SQLiteDB.bindText(stmt, 2, key.provider.rawValue)
                    SQLiteDB.bindText(stmt, 3, key.model)
                    SQLiteDB.bindInt(stmt, 4, key.band)
                    try db.stepPrepared(stmt)
                }
            }
        }
    }

    /// How long a Claude message id is kept for de-duplication. Copies of a message in later
    /// transcripts (resumed sessions) were seen up to 29 days after it, and Claude Code deletes
    /// transcripts after 30 days by default, so 90 days leaves a wide margin. A copy older than
    /// that would be counted twice; daily totals are never touched by pruning (ADR 0003).
    public static let claudeMessageRetentionDays = 90

    /// Drops Claude message ids older than the retention window. Returns the number removed.
    @discardableResult
    public func pruneClaudeMessages(now: Date = Date()) throws -> Int {
        let cutoff = DayKey.daysAgo(Self.claudeMessageRetentionDays, from: now)
        try db.execute("DELETE FROM claude_message WHERE day < ?") { SQLiteDB.bindText($0, 1, cutoff) }
        let removed = db.changes
        try db.execute("DELETE FROM claude_advisor WHERE day < ?") { SQLiteDB.bindText($0, 1, cutoff) }
        try db.execute("DELETE FROM claude_event WHERE day < ?") { SQLiteDB.bindText($0, 1, cutoff) }
        return removed
    }

    /// Prunes at most once per day, so refreshes don't scan the table each time.
    private func pruneClaudeMessagesDaily(now: Date = Date()) throws {
        let today = DayKey.string(for: now)
        let last = try db.queryOne("SELECT value FROM meta WHERE key = 'claude_message_pruned'") {
            SQLiteDB.columnOptionalText($0, 0)
        } ?? nil
        guard last != today else { return }
        try pruneClaudeMessages(now: now)
        try db.execute("INSERT OR REPLACE INTO meta (key, value) VALUES ('claude_message_pruned', ?)") {
            SQLiteDB.bindText($0, 1, today)
        }
    }

    /// A new response's tokens, in the daily totals and, if it was long, its Context Band.
    func addTokens(day: String, provider: ProviderID, model: String, _ t: TokenCounts) throws {
        try addDaily(day: day, provider: provider, model: model, t)
        if let band = ContextBand.of(t) {
            try addLong(day: day, provider: provider, model: model, band: band, t)
        }
    }

    func addDaily(day: String, provider: ProviderID, model: String, _ t: TokenCounts) throws {
        try db.execute("""
        INSERT INTO daily_usage (day, provider, model, input, output, cache_write, cache_write_1h, cache_read)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(day, provider, model) DO UPDATE SET
            input = input + excluded.input,
            output = output + excluded.output,
            cache_write = cache_write + excluded.cache_write,
            cache_write_1h = cache_write_1h + excluded.cache_write_1h,
            cache_read = cache_read + excluded.cache_read
        """) { stmt in
            SQLiteDB.bindText(stmt, 1, day)
            SQLiteDB.bindText(stmt, 2, provider.rawValue)
            SQLiteDB.bindText(stmt, 3, model)
            SQLiteDB.bindInt(stmt, 4, t.input)
            SQLiteDB.bindInt(stmt, 5, t.output)
            SQLiteDB.bindInt(stmt, 6, t.cacheWrite)
            SQLiteDB.bindInt(stmt, 7, t.cacheWrite1h)
            SQLiteDB.bindInt(stmt, 8, t.cacheRead)
        }
        if t.input < 0 || t.output < 0 || t.cacheWrite < 0 || t.cacheWrite1h < 0 || t.cacheRead < 0 {
            try db.execute("""
            DELETE FROM daily_usage
            WHERE day = ? AND provider = ? AND model = ?
              AND input = 0 AND output = 0 AND cache_write = 0 AND cache_write_1h = 0 AND cache_read = 0
            """) { stmt in
                SQLiteDB.bindText(stmt, 1, day)
                SQLiteDB.bindText(stmt, 2, provider.rawValue)
                SQLiteDB.bindText(stmt, 3, model)
            }
        }
    }

    func addLong(day: String, provider: ProviderID, model: String, band: Int64, _ t: TokenCounts) throws {
        try db.execute("""
        INSERT INTO daily_long_context (day, provider, model, band, input, output, cache_write, cache_write_1h, cache_read)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(day, provider, model, band) DO UPDATE SET
            input = input + excluded.input,
            output = output + excluded.output,
            cache_write = cache_write + excluded.cache_write,
            cache_write_1h = cache_write_1h + excluded.cache_write_1h,
            cache_read = cache_read + excluded.cache_read
        """) { stmt in
            SQLiteDB.bindText(stmt, 1, day)
            SQLiteDB.bindText(stmt, 2, provider.rawValue)
            SQLiteDB.bindText(stmt, 3, model)
            SQLiteDB.bindInt(stmt, 4, band)
            SQLiteDB.bindInt(stmt, 5, t.input)
            SQLiteDB.bindInt(stmt, 6, t.output)
            SQLiteDB.bindInt(stmt, 7, t.cacheWrite)
            SQLiteDB.bindInt(stmt, 8, t.cacheWrite1h)
            SQLiteDB.bindInt(stmt, 9, t.cacheRead)
        }
        if t.input < 0 || t.output < 0 || t.cacheWrite < 0 || t.cacheWrite1h < 0 || t.cacheRead < 0 {
            try db.execute("""
            DELETE FROM daily_long_context
            WHERE day = ? AND provider = ? AND model = ? AND band = ?
              AND input = 0 AND output = 0 AND cache_write = 0 AND cache_write_1h = 0 AND cache_read = 0
            """) { stmt in
                SQLiteDB.bindText(stmt, 1, day)
                SQLiteDB.bindText(stmt, 2, provider.rawValue)
                SQLiteDB.bindText(stmt, 3, model)
                SQLiteDB.bindInt(stmt, 4, band)
            }
        }
    }

    // MARK: Queries

    /// Daily rows with `day >= since` (inclusive), optionally for one provider.
    public func daily(since: String, provider: ProviderID? = nil) throws -> [DailyUsage] {
        let longSQL = provider == nil
            ? "SELECT day, provider, model, band, input, output, cache_write, cache_write_1h, cache_read FROM daily_long_context WHERE day >= ?"
            : "SELECT day, provider, model, band, input, output, cache_write, cache_write_1h, cache_read FROM daily_long_context WHERE day >= ? AND provider = ?"
        let usageSQL = provider == nil
            ? "SELECT day, provider, model, input, output, cache_write, cache_write_1h, cache_read FROM daily_usage WHERE day >= ?"
            : "SELECT day, provider, model, input, output, cache_write, cache_write_1h, cache_read FROM daily_usage WHERE day >= ? AND provider = ?"

        struct Key: Hashable {
            var day: String
            var provider: ProviderID
            var model: String
        }

        var long: [Key: [Int64: TokenCounts]] = [:]
        try db.query(longSQL, bind: { stmt in
            SQLiteDB.bindText(stmt, 1, since)
            if let provider { SQLiteDB.bindText(stmt, 2, provider.rawValue) }
        }) { stmt in
            guard let prov = SQLiteDB.columnProvider(stmt, 1) else { return }
            let key = Key(day: SQLiteDB.columnText(stmt, 0), provider: prov, model: SQLiteDB.columnText(stmt, 2))
            long[key, default: [:]][SQLiteDB.columnInt(stmt, 3)] = TokenCounts(
                input: SQLiteDB.columnInt(stmt, 4),
                output: SQLiteDB.columnInt(stmt, 5),
                cacheWrite: SQLiteDB.columnInt(stmt, 6),
                cacheWrite1h: SQLiteDB.columnInt(stmt, 7),
                cacheRead: SQLiteDB.columnInt(stmt, 8))
        }

        var rows: [DailyUsage] = []
        try db.query(usageSQL, bind: { stmt in
            SQLiteDB.bindText(stmt, 1, since)
            if let provider { SQLiteDB.bindText(stmt, 2, provider.rawValue) }
        }) { stmt in
            guard let prov = SQLiteDB.columnProvider(stmt, 1) else { return }
            let day = SQLiteDB.columnText(stmt, 0)
            let model = SQLiteDB.columnText(stmt, 2)
            let key = Key(day: day, provider: prov, model: model)
            rows.append(DailyUsage(
                day: day,
                provider: prov,
                model: model,
                tokens: TokenCounts(
                    input: SQLiteDB.columnInt(stmt, 3),
                    output: SQLiteDB.columnInt(stmt, 4),
                    cacheWrite: SQLiteDB.columnInt(stmt, 5),
                    cacheWrite1h: SQLiteDB.columnInt(stmt, 6),
                    cacheRead: SQLiteDB.columnInt(stmt, 7)),
                long: long[key] ?? [:]))
        }
        return rows
    }

    /// Activity counters with `day >= since`, optionally filtered by provider and/or key prefix.
    public func stats(since: String, provider: ProviderID? = nil, keyPrefix: String? = nil) throws -> [DailyStat] {
        let prefix = (keyPrefix?.isEmpty == false) ? keyPrefix : nil
        let upperBytes = prefix.flatMap { Self.prefixUpperBound($0) }

        var sql = "SELECT day, provider, model, key, value FROM daily_stat WHERE day >= ?"
        if provider != nil { sql += " AND provider = ?" }
        if prefix != nil {
            sql += upperBytes != nil ? " AND key >= ? AND key < ?" : " AND key >= ?"
        }

        var rows: [DailyStat] = []
        var lastModelBytes: [UInt8] = []
        var lastModel = ""
        var lastKeyBytes: [UInt8] = []
        var lastKey = ""

        try db.query(sql, bind: { stmt in
            var idx: Int32 = 1
            SQLiteDB.bindText(stmt, idx, since); idx += 1
            if let provider {
                SQLiteDB.bindText(stmt, idx, provider.rawValue); idx += 1
            }
            if let prefix {
                SQLiteDB.bindText(stmt, idx, prefix); idx += 1
                if let upperBytes {
                    upperBytes.withUnsafeBufferPointer { SQLiteDB.bindBytesAsText(stmt, idx, $0) }
                }
            }
        }) { stmt in
            guard let prov = SQLiteDB.columnProvider(stmt, 1) else { return }
            let day = SQLiteDB.columnText(stmt, 0)
            let model = Self.internColumnText(stmt, 2, lastBytes: &lastModelBytes, lastString: &lastModel)
            let key = Self.internColumnText(stmt, 3, lastBytes: &lastKeyBytes, lastString: &lastKey)
            let value = SQLiteDB.columnInt(stmt, 4)
            rows.append(DailyStat(day: day, provider: prov, model: model, key: key, value: value))
        }
        return rows
    }

    @inline(__always)
    private static func internColumnText(
        _ stmt: OpaquePointer, _ col: Int32, lastBytes: inout [UInt8], lastString: inout String
    ) -> String {
        guard let ptr = sqlite3_column_text(stmt, col) else { return "" }
        let len = Int(sqlite3_column_bytes(stmt, col))
        if len > 15, len == lastBytes.count, lastBytes.withUnsafeBufferPointer({ memcmp($0.baseAddress!, ptr, len) == 0 }) {
            return lastString
        }
        let str = String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
        if len > 15 {
            lastBytes.removeAll(keepingCapacity: true)
            lastBytes.append(contentsOf: UnsafeBufferPointer(start: ptr, count: len))
            lastString = str
        }
        return str
    }

    private static func prefixUpperBound(_ prefix: String) -> [UInt8]? {
        var bytes = Array(prefix.utf8)
        while let last = bytes.last, last == 0xFF {
            bytes.removeLast()
        }
        guard !bytes.isEmpty else { return nil }
        bytes[bytes.count - 1] += 1
        return bytes
    }

    // MARK: Internals

    struct FileStamp: Equatable {
        var inode: Int64
        var size: Int64
        var mtime: Int64

        init(inode: Int64, size: Int64, mtime: Int64) {
            self.inode = inode
            self.size = size
            self.mtime = mtime
        }

        init(_ st: stat) {
            inode = Int64(bitPattern: UInt64(st.st_ino))
            size = Int64(st.st_size)
            mtime = Int64(st.st_mtimespec.tv_sec) * 1000 + Int64(st.st_mtimespec.tv_nsec / 1_000_000)
        }
    }

    private func loadResumableCursor(path: String) throws -> (offset: Int64, session: ClaudeLogParser.Session?)? {
        try db.queryOne(
            "SELECT offset, state FROM file_cursor WHERE path = ?",
            bind: { SQLiteDB.bindText($0, 1, path) }
        ) { stmt in
            let offset = SQLiteDB.columnInt(stmt, 0)
            let session = SQLiteDB.columnRawBytes(stmt, 1) { ClaudeLogParser.Session.decodeJSON($0) } ?? nil
            return (offset, session)
        }
    }

    private func loadResumableCursor(path: String, matching stamp: FileStamp) throws -> (offset: Int64, session: ClaudeLogParser.Session?)? {
        try db.queryOne(
            "SELECT inode, size, mtime, offset, state FROM file_cursor WHERE path = ?",
            bind: { SQLiteDB.bindText($0, 1, path) }
        ) { stmt -> (offset: Int64, session: ClaudeLogParser.Session?)? in
            let oldStamp = FileStamp(
                inode: SQLiteDB.columnInt(stmt, 0),
                size: SQLiteDB.columnInt(stmt, 1),
                mtime: SQLiteDB.columnInt(stmt, 2))
            guard oldStamp.inode == stamp.inode, stamp.size > oldStamp.size || stamp == oldStamp else { return nil }
            let offset = SQLiteDB.columnInt(stmt, 3)
            let session = SQLiteDB.columnRawBytes(stmt, 4) { ClaudeLogParser.Session.decodeJSON($0) } ?? nil
            return (offset, session)
        } ?? nil
    }

    /// Recursively visits `*.jsonl` files using `getattrlistbulk(2)` in 64 KB chunks so each
    /// directory needs ~1 syscall instead of per-entry `stat(2)` calls.
    static func walkJSONL(_ root: String, _ visit: (String, FileStamp) throws -> Void) throws {
        guard !root.isEmpty else { return }
        var normalizedRoot = root
        while normalizedRoot.count > 1 && normalizedRoot.hasSuffix("/") {
            normalizedRoot.removeLast()
        }

        let rootFD = open(normalizedRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if rootFD < 0 {
            if errno == ENOTDIR, normalizedRoot.hasSuffix(".jsonl"), let st = Self.stamp(normalizedRoot) {
                try visit(normalizedRoot, st)
            }
            return
        }

        let bufSize = 64 * 1024
        let rawBuf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 8)
        defer { rawBuf.deallocate() }

        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr =
            attrgroup_t(ATTR_CMN_RETURNED_ATTRS) |
            attrgroup_t(ATTR_CMN_NAME) |
            attrgroup_t(ATTR_CMN_ERROR) |
            attrgroup_t(ATTR_CMN_OBJTYPE) |
            attrgroup_t(ATTR_CMN_MODTIME) |
            attrgroup_t(ATTR_CMN_FILEID)
        attrList.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)

        var pendingDirs: [String] = []
        var firstFD: Int32 = rootFD

        func scanDirectory(_ dirPath: String, fd: Int32) throws {
            let dirPrefix = dirPath == "/" ? "/" : dirPath + "/"
            var useReaddirFallback = false
            var gotAnyEntries = false
            while true {
                let retCount = getattrlistbulk(fd, &attrList, rawBuf, bufSize, 0)
                if retCount == 0 { break }
                if retCount < 0 {
                    if errno == EINTR { continue }
                    if !gotAnyEntries { useReaddirFallback = true }
                    break
                }
                gotAnyEntries = true
                var entryPtr = rawBuf
                let bufEnd = rawBuf + bufSize
                for _ in 0..<retCount {
                    guard entryPtr + MemoryLayout<UInt32>.size <= bufEnd else { break }
                    let entryLen = Int(entryPtr.loadUnaligned(as: UInt32.self))
                    guard entryLen >= MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size,
                          entryPtr + entryLen <= bufEnd
                    else { break }
                    let entryEnd = entryPtr + entryLen
                    var field = entryPtr + MemoryLayout<UInt32>.size
                    entryPtr = entryEnd

                    let returned = field.loadUnaligned(as: attribute_set_t.self)
                    field += MemoryLayout<attribute_set_t>.size

                    var entryError: UInt32 = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_ERROR)) != 0 {
                        entryError = field.loadUnaligned(as: UInt32.self)
                        field += MemoryLayout<UInt32>.size
                    }

                    var nameStart: UnsafePointer<UInt8>?
                    var nameLen = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                        let nameRef = field.loadUnaligned(as: attrreference_t.self)
                        let nameAddr = field + Int(nameRef.attr_dataoffset)
                        var len = Int(nameRef.attr_length)
                        if len > 0 && nameAddr >= rawBuf && nameAddr + len <= entryEnd {
                            let bytes = nameAddr.assumingMemoryBound(to: UInt8.self)
                            while len > 0 && bytes[len - 1] == 0 { len -= 1 }
                            nameStart = UnsafePointer(bytes)
                            nameLen = len
                        }
                        field += MemoryLayout<attrreference_t>.size
                    }

                    if entryError != 0 { continue }
                    guard let nameBytes = nameStart, nameLen > 0 else { continue }

                    let hasObjType = (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0
                    var objType: fsobj_type_t = 0
                    if hasObjType {
                        objType = field.loadUnaligned(as: fsobj_type_t.self)
                        field += MemoryLayout<fsobj_type_t>.size
                    }

                    let hasModTime = (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0
                    var modTime = timespec()
                    if hasModTime {
                        modTime = field.loadUnaligned(as: timespec.self)
                        field += MemoryLayout<timespec>.size
                    }

                    let hasFileID = (returned.commonattr & attrgroup_t(ATTR_CMN_FILEID)) != 0
                    var fileID: UInt64 = 0
                    if hasFileID {
                        fileID = field.loadUnaligned(as: UInt64.self)
                        field += MemoryLayout<UInt64>.size
                    }

                    let hasDataLength = (returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH)) != 0
                    var dataLength: off_t = 0
                    if hasDataLength {
                        dataLength = field.loadUnaligned(as: off_t.self)
                        field += MemoryLayout<off_t>.size
                    }

                    if hasObjType {
                        if objType == fsobj_type_t(VDIR.rawValue) {
                            if nameBytes[0] == 0x2E { continue }
                            let name = String(decoding: UnsafeBufferPointer(start: nameBytes, count: nameLen), as: UTF8.self)
                            pendingDirs.append(dirPrefix + name)
                        } else if objType == fsobj_type_t(VREG.rawValue) {
                            guard Self.hasJSONLSuffix(nameBytes, count: nameLen) else { continue }
                            let fullPath = dirPrefix + String(decoding: UnsafeBufferPointer(start: nameBytes, count: nameLen), as: UTF8.self)
                            let stamp: FileStamp
                            if hasFileID && hasModTime && hasDataLength {
                                stamp = FileStamp(
                                    inode: Int64(bitPattern: fileID),
                                    size: Int64(dataLength),
                                    mtime: Int64(modTime.tv_sec) * 1000 + Int64(modTime.tv_nsec / 1_000_000))
                            } else if let fallback = Self.lstatRegular(fullPath) {
                                stamp = fallback
                            } else {
                                continue
                            }
                            try visit(fullPath, stamp)
                        }
                    } else {
                        if nameBytes[0] == 0x2E && (nameLen == 1 || (nameLen == 2 && nameBytes[1] == 0x2E)) { continue }
                        let name = String(decoding: UnsafeBufferPointer(start: nameBytes, count: nameLen), as: UTF8.self)
                        let fullPath = dirPrefix + name
                        var st = stat()
                        guard lstat(fullPath, &st) == 0 else { continue }
                        let kind = st.st_mode & S_IFMT
                        if kind == S_IFDIR {
                            if nameBytes[0] != 0x2E { pendingDirs.append(fullPath) }
                        } else if kind == S_IFREG, Self.hasJSONLSuffix(nameBytes, count: nameLen) {
                            try visit(fullPath, FileStamp(st))
                        }
                    }
                }
            }
            if useReaddirFallback {
                let dupFD = dup(fd)
                if dupFD >= 0, let dir = fdopendir(dupFD) {
                    defer { closedir(dir) }
                    while let ent = readdir(dir) {
                        let nameLen = Int(ent.pointee.d_namlen)
                        guard nameLen > 0 else { continue }
                        let fullPath: String? = withUnsafeBytes(of: ent.pointee.d_name) { raw in
                            let bytes = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                            if bytes[0] == 0x2E && (nameLen == 1 || (nameLen == 2 && bytes[1] == 0x2E)) { return nil }
                            if ent.pointee.d_type == DT_DIR && bytes[0] == 0x2E { return nil }
                            if ent.pointee.d_type == DT_REG && !Self.hasJSONLSuffix(bytes, count: nameLen) { return nil }
                            return dirPrefix + String(decoding: UnsafeBufferPointer(start: bytes, count: nameLen), as: UTF8.self)
                        }
                        guard let fullPath else { continue }
                        var st = stat()
                        guard lstat(fullPath, &st) == 0 else { continue }
                        let kind = st.st_mode & S_IFMT
                        if kind == S_IFDIR {
                            if !fullPath.split(separator: "/").last!.hasPrefix(".") {
                                pendingDirs.append(fullPath)
                            }
                        } else if kind == S_IFREG, fullPath.hasSuffix(".jsonl") {
                            try visit(fullPath, FileStamp(st))
                        }
                    }
                } else if dupFD >= 0 {
                    close(dupFD)
                }
            }
        }

        do {
            defer { if firstFD >= 0 { close(firstFD) } }
            try scanDirectory(normalizedRoot, fd: firstFD)
            close(firstFD)
            firstFD = -1
        }
        while let dirPath = pendingDirs.popLast() {
            let fd = open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            try scanDirectory(dirPath, fd: fd)
        }
    }

    @inline(__always)
    private static func hasJSONLSuffix(_ bytes: UnsafePointer<UInt8>, count: Int) -> Bool {
        count >= 6
            && bytes[count - 6] == 0x2E
            && bytes[count - 5] == 0x6A
            && bytes[count - 4] == 0x73
            && bytes[count - 3] == 0x6F
            && bytes[count - 2] == 0x6E
            && bytes[count - 1] == 0x6C
    }

    private static func lstatRegular(_ path: String) -> FileStamp? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return FileStamp(st)
    }

    static func stamp(_ path: String) -> FileStamp? {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return FileStamp(st)
    }
}

/// Local calendar day keys (ADR 0003).
public enum DayKey {
    private struct HourCacheEntry: Sendable {
        var start: TimeInterval = 0
        var end: TimeInterval = -1
        var timeZone: TimeZone?
        var timeZoneIdentifier: String = ""
        var calendarIdentifier: Calendar.Identifier = .gregorian
        var day: String = ""
        var hour: Int = 0
    }

    private struct CacheState: Sendable {
        var slots: [HourCacheEntry] = Array(repeating: HourCacheEntry(), count: 64)
    }

    private static let cache = OSAllocatedUnfairLock(initialState: CacheState())

    private static func format(year: Int, month: Int, day: Int) -> String {
        guard (0...9999).contains(year), (0...99).contains(month), (0...99).contains(day) else {
            return String(format: "%04d-%02d-%02d", year, month, day)
        }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 10) { buf in
            buf[0] = UInt8(48 + (year / 1000) % 10)
            buf[1] = UInt8(48 + (year / 100) % 10)
            buf[2] = UInt8(48 + (year / 10) % 10)
            buf[3] = UInt8(48 + year % 10)
            buf[4] = 0x2D
            buf[5] = UInt8(48 + month / 10)
            buf[6] = UInt8(48 + month % 10)
            buf[7] = 0x2D
            buf[8] = UInt8(48 + day / 10)
            buf[9] = UInt8(48 + day % 10)
            return String(decoding: buf, as: UTF8.self)
        }
    }

    static func dayAndHour(for date: Date, calendar: Calendar = .current) -> (day: String, hour: Int) {
        let t = date.timeIntervalSince1970
        guard t.isFinite, abs(t) < 1e15 else {
            let c = calendar.dateComponents([.year, .month, .day, .hour], from: date)
            return (format(year: c.year!, month: c.month!, day: c.day!), c.hour!)
        }
        let bucket = Int(floor(t / 3600.0)) & 63
        let tz = calendar.timeZone
        let tzID = tz.identifier
        let calID = calendar.identifier
        if let hit = cache.withLock({ state -> (String, Int)? in
            let e = state.slots[bucket]
            if t >= e.start && t < e.end && e.calendarIdentifier == calID && e.timeZoneIdentifier == tzID && e.timeZone == tz {
                return (e.day, e.hour)
            }
            return nil
        }) {
            return hit
        }

        let c = calendar.dateComponents([.year, .month, .day, .hour], from: date)
        let day = format(year: c.year!, month: c.month!, day: c.day!)
        let hour = c.hour!
        if let interval = calendar.dateInterval(of: .hour, for: date) {
            let start = interval.start.timeIntervalSince1970
            let end = interval.end.timeIntervalSince1970
            if t >= start && t < end {
                cache.withLock { state in
                    state.slots[bucket] = HourCacheEntry(
                        start: start, end: end, timeZone: tz, timeZoneIdentifier: tzID,
                        calendarIdentifier: calID, day: day, hour: hour)
                }
            }
        }
        return (day, hour)
    }

    public static func string(for date: Date, calendar: Calendar = .current) -> String {
        dayAndHour(for: date, calendar: calendar).day
    }

    static func hour(for date: Date, calendar: Calendar = .current) -> Int {
        dayAndHour(for: date, calendar: calendar).hour
    }

    public static func daysAgo(_ n: Int, from now: Date = Date(), calendar: Calendar = .current) -> String {
        string(for: calendar.date(byAdding: .day, value: -n, to: calendar.startOfDay(for: now))!, calendar: calendar)
    }
}

public enum ModelName {
    /// Strips vendor prefixes so log names match pricing keys (e.g. "anthropic/claude-opus-4" → "claude-opus-4").
    public static func normalize(_ raw: String) -> String {
        // Fast path: already non-empty, trimmed, lowercase ASCII with no vendor slash.
        let alreadyClean = raw.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            let n = buf.count
            guard n > 0 else { return false }
            let first = buf[0]
            let last = buf[n - 1]
            if first == 0x20 || first == 0x09 || last == 0x20 || last == 0x09 { return false }
            for i in 0..<n {
                let b = buf[i]
                if b >= 0x80 || (b >= 0x41 && b <= 0x5A) || b == 0x2F { return false }
            }
            return true
        } ?? false
        if alreadyClean { return raw }

        var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
        return s.isEmpty ? "unknown" : s
    }

    /// Without a trailing date stamp, which providers spell as YYYYMMDD or YYYY-MM-DD:
    /// "claude-sonnet-5-5-20260101" → "claude-sonnet-5-5".
    public static func undated(_ name: String) -> String {
        @inline(__always)
        func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }

        func suffixLength(_ buf: UnsafeBufferPointer<UInt8>) -> Int {
            let n = buf.count
            // -YYYYMMDD (9 ASCII bytes)
            if n >= 9, buf[n - 9] == 0x2D,
               isDigit(buf[n - 8]), isDigit(buf[n - 7]), isDigit(buf[n - 6]), isDigit(buf[n - 5]),
               isDigit(buf[n - 4]), isDigit(buf[n - 3]), isDigit(buf[n - 2]), isDigit(buf[n - 1])
            {
                return 9
            }
            // -YYYY-MM-DD (11 ASCII bytes)
            if n >= 11, buf[n - 11] == 0x2D, buf[n - 6] == 0x2D, buf[n - 3] == 0x2D,
               isDigit(buf[n - 10]), isDigit(buf[n - 9]), isDigit(buf[n - 8]), isDigit(buf[n - 7]),
               isDigit(buf[n - 5]), isDigit(buf[n - 4]), isDigit(buf[n - 2]), isDigit(buf[n - 1])
            {
                return 11
            }
            return 0
        }

        let dropCount = name.utf8.withContiguousStorageIfAvailable(suffixLength)
            ?? Array(name.utf8).withUnsafeBufferPointer(suffixLength)

        guard dropCount > 0 else { return name }
        return String(name.utf8.dropLast(dropCount))!
    }
}

/// Streams lines of a file from a byte offset in 1 MB chunks. Returns the offset just past the
/// last complete line, so a half-written trailing line is re-read on the next ingest.
enum JSONLReader {
    static let chunkSize = 1024 * 1024
    /// Lines longer than this are skipped.
    static let maxLineBytes = 1024 * 1024

    /// Reusable scratch buffer so multi-file ingestion doesn't allocate/free 2 MB per file.
    final class Buffer {
        let pointer: UnsafeMutableRawPointer
        let capacity: Int

        init(capacity: Int = JSONLReader.chunkSize + JSONLReader.maxLineBytes) {
            precondition(capacity > JSONLReader.maxLineBytes)
            self.capacity = capacity
            self.pointer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 1)
        }

        deinit {
            pointer.deallocate()
        }
    }

    /// Calls `body` with each complete line (no newline) as a raw buffer valid only for the call.
    static func forEachLine(
        url: URL, from start: Int64, until: Int64? = nil, buffer: Buffer? = nil,
        _ body: (UnsafeRawBufferPointer) throws -> Void) throws -> Int64
    {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(fd) }
        // An offset inside a line only occurs while skipping an oversized line. Recover that
        // state from the preceding byte, without rereading its already discarded prefix.
        var skipping = false
        if start > 0 {
            var previous: UInt8 = 0
            let n: Int
            while true {
                let r = pread(fd, &previous, 1, off_t(start - 1))
                if r < 0 && errno == EINTR { continue }
                n = r
                break
            }
            guard n >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            if n == 1 { skipping = previous != 0x0A }
        }

        let activeBuffer = buffer ?? Buffer()
        return try withExtendedLifetime(activeBuffer) {
            let buf = activeBuffer.pointer
            let capacity = activeBuffer.capacity
            var filled = 0
            var fileOffset = start
            var consumedOffset = start

            var reachedLimit = false
            while !reachedLimit {
                let n = pread(fd, buf + filled, capacity - filled, off_t(fileOffset))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                if n == 0 { break }
                fileOffset += Int64(n)
                filled += n
                var lineStart = 0
                while lineStart < filled,
                      let nl = memchr(buf + lineStart, 0x0A, filled - lineStart)
                {
                    let end = buf.distance(to: nl)
                    if let until, consumedOffset + Int64(end + 1) > until {
                        reachedLimit = true
                        break
                    }
                    if skipping {
                        skipping = false
                    } else if end - lineStart > maxLineBytes {
                        // Skipped whether or not it happens to fit in the buffer, so a full read and an
                        // incremental one see the same lines.
                    } else if end > lineStart {
                        try body(UnsafeRawBufferPointer(start: buf + lineStart, count: end - lineStart))
                    }
                    lineStart = end + 1
                }
                consumedOffset += Int64(lineStart)
                if reachedLimit { break }
                let rest = filled - lineStart
                if rest > maxLineBytes {
                    consumedOffset += Int64(rest)
                    filled = 0
                    skipping = true
                } else {
                    if rest > 0, lineStart > 0 { memmove(buf, buf + lineStart, rest) }
                    filled = rest
                }
            }
            return consumedOffset
        }
    }
}
