import Foundation
import os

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
        try db.transaction {
            let version = try db.run("PRAGMA user_version").first?.first?.int ?? 0
            if version < Self.schemaVersion {
                try db.exec(Self.schema + Self.antigravityHistorySchema + "PRAGMA user_version = \(Self.schemaVersion);")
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
        if let only {
            let rootPaths = roots.map { $0.path + "/" }
            for path in only where path.hasSuffix(".jsonl") && rootPaths.contains(where: path.hasPrefix) {
                if let stamp = Self.stamp(path), try isChanged(path, stamp) { changed.append((path, stamp)) }
            }
        } else {
            for root in roots {
                try Self.walkJSONL(root.path) { path, stamp in
                    if try isChanged(path, stamp) { changed.append((path, stamp)) }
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
                    for (path, stamp) in batch {
                        let (read, added) = try autoreleasepool {
                            let cursor = try loadCursor(path: path)
                            return try ingestClaudeFile(path: path, stamp: stamp, cursor: cursor, buffer: readBuffer)
                        }
                        result.filesScanned += 1
                        result.bytesRead += read
                        result.recordsAdded += added
                    }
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
        guard let known = try db.run(
            "SELECT inode, size, mtime FROM file_cursor WHERE path = ?", [.text(path)]).first
        else { return true }
        return FileStamp(inode: known[0].int, size: known[1].int, mtime: known[2].int) != stamp
    }

    private func ingestClaudeFile(
        path: String, stamp: FileStamp, cursor: Cursor?, buffer: JSONLReader.Buffer
    ) throws -> (Int64, Int) {
        // Counting is per message id and idempotent, so a replaced or truncated file can simply
        // be re-read from the start.
        var offset: Int64 = 0
        var session = ClaudeLogParser.Session(subagentFile: path.contains("/subagents/"))
        if let cursor, cursor.stamp.inode == stamp.inode, stamp.size > cursor.stamp.size || stamp == cursor.stamp {
            offset = cursor.offset
            if let state = cursor.state, let decoded = try? JSONDecoder().decode(ClaudeLogParser.Session.self, from: state) {
                session = decoded
            }
        }

        // Merge within the file first: streaming writes several lines per message.
        var latest: [String: ClaudeMessage] = [:]
        var order: [String] = []
        var events: [(id: String, at: Date, model: String, values: [String: Int64])] = []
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
                    events.append(("p:" + id, at, model, [StatKey.prompts: 1]))
                case let .edit(id, at, model, added, removed):
                    events.append(("e:" + id, at, model, [StatKey.linesAdded: added, StatKey.linesRemoved: removed]))
                case let .compaction(id, at, model, dropped):
                    events.append(("c:" + id, at, model, [StatKey.compactions: 1, StatKey.compactedTokens: dropped]))
                }
            }
        }

        var added = 0
        for id in order {
            guard let message = latest[id] else { continue }
            if try upsertClaudeMessage(id: id, message) { added += 1 }
        }
        var stats = StatBatch()
        for event in events {
            let day = DayKey.string(for: event.at)
            try db.run("INSERT OR IGNORE INTO claude_event (id, day) VALUES (?, ?)", [.text(event.id), .text(day)])
            if db.changes > 0 {
                stats.add(StatEvent(timestamp: event.at, values: event.values), provider: .claude, model: event.model)
            }
        }
        try write(stats)
        let state = (try? JSONEncoder().encode(session)).map { String(decoding: $0, as: UTF8.self) }
        try saveCursor(path: path, stamp: stamp, offset: endOffset, state: state)
        return (endOffset - offset, added)
    }

    /// Records a message's usage, advisor calls and activity, replacing any earlier count for the same id.
    /// Returns true for a message seen for the first time.
    private func upsertClaudeMessage(id: String, _ message: ClaudeMessage) throws -> Bool {
        let record = message.record
        let normalizedAdvisors = message.advisors.map {
            ClaudeLogParser.AdvisorUsage(position: $0.position, model: ModelName.normalize($0.model), tokens: $0.tokens)
        }
        let existing = try db.run(
            "SELECT day, model, input, output, cache_write, cache_write_1h, cache_read, stats FROM claude_message WHERE id = ?",
            [.text(id)]).first

        if let e = existing {
            let old = TokenCounts(input: e[2].int, output: e[3].int, cacheWrite: e[4].int, cacheWrite1h: e[5].int, cacheRead: e[6].int)
            let oldAdvisors = try loadClaudeAdvisors(messageID: id)
            let replaceUsage = TokenCounts.shouldReplaceUsage(
                oldTokens: old, oldAdvisors: oldAdvisors.map(\.usage),
                newTokens: record.tokens, newAdvisors: normalizedAdvisors)
            let final = replaceUsage ? record.tokens : old
            let finalAdvisors = replaceUsage ? normalizedAdvisors : oldAdvisors.map(\.usage)
            let oldStats = e[7].text.flatMap { try? JSONDecoder().decode(MessageStats.self, from: Data($0.utf8)) }
            let newStats = MessageStats(message).merged(with: oldStats)
            let tokensChanged = final != old
            let advisorsChanged = replaceUsage && finalAdvisors != oldAdvisors.map(\.usage)
            guard tokensChanged || advisorsChanged || newStats != oldStats else { return false }

            let day = e[0].text ?? ""
            let model = e[1].text ?? ""
            if tokensChanged {
                try addDaily(day: day, provider: .claude, model: model, -old)
                try addDaily(day: day, provider: .claude, model: model, final)
                if let band = ContextBand.of(old) {
                    try addLong(day: day, provider: .claude, model: model, band: band, -old)
                }
                if let band = ContextBand.of(final) {
                    try addLong(day: day, provider: .claude, model: model, band: band, final)
                }
            }
            if advisorsChanged {
                try syncClaudeAdvisors(messageID: id, day: day, existing: oldAdvisors, desired: finalAdvisors)
            }
            if tokensChanged || newStats != oldStats {
                var stats = StatBatch()
                stats.replace(
                    day: day, provider: .claude, model: model,
                    old: oldStats?.contributions(tokens: old) ?? [:], new: newStats.contributions(tokens: final))
                if final.context < old.context {
                    // A complete copy can carry less context than its preliminary line: drop the peak
                    // that line set to the largest of the day's other messages.
                    let others = try db.run("""
                    SELECT max(input + cache_write + cache_write_1h + cache_read) FROM claude_message
                    WHERE day = ? AND model = ? AND id != ?
                    """, [.text(day), .text(model), .text(id)]).first?.first?.int ?? 0
                    try db.run("""
                    UPDATE daily_stat SET value = ? WHERE day = ? AND provider = 'claude' AND model = ? AND key = ? AND value = ?
                    """, [.int(others), .text(day), .text(model), .text(StatKey.contextMax), .int(old.context)])
                }
                stats.addMaximum(day: day, provider: .claude, model: model, StatKey.contextMax, final.context)
                try write(stats)
                try db.run("""
                UPDATE claude_message SET input = ?, output = ?, cache_write = ?, cache_write_1h = ?, cache_read = ?, stats = ? WHERE id = ?
                """, [.int(final.input), .int(final.output), .int(final.cacheWrite), .int(final.cacheWrite1h),
                      .int(final.cacheRead), .text(newStats.encoded), .text(id)])
            }
            return false
        }

        let day = DayKey.string(for: record.timestamp)
        let model = ModelName.normalize(record.model)
        try addTokens(day: day, provider: .claude, model: model, record.tokens)
        if !normalizedAdvisors.isEmpty {
            try syncClaudeAdvisors(messageID: id, day: day, existing: [], desired: normalizedAdvisors)
        }
        let newStats = MessageStats(message)
        var stats = StatBatch()
        stats.replace(day: day, provider: .claude, model: model, old: [:], new: newStats.contributions(tokens: record.tokens))
        stats.addMaximum(day: day, provider: .claude, model: model, StatKey.contextMax, record.tokens.context)
        try write(stats)
        try db.run("""
        INSERT INTO claude_message (id, day, model, input, output, cache_write, cache_write_1h, cache_read, stats)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, [.text(id), .text(day), .text(model),
              .int(record.tokens.input), .int(record.tokens.output), .int(record.tokens.cacheWrite),
              .int(record.tokens.cacheWrite1h), .int(record.tokens.cacheRead),
              .text(newStats.encoded)])
        return true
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
        try db.run("""
        SELECT id, position, day, model, input, output, cache_write, cache_write_1h, cache_read
        FROM claude_advisor WHERE message_id = ? ORDER BY position
        """, [.text(messageID)]).map { r in
            StoredAdvisor(
                id: r[0].text ?? "",
                day: r[2].text ?? "",
                usage: ClaudeLogParser.AdvisorUsage(
                    position: Int(r[1].int),
                    model: r[3].text ?? "",
                    tokens: TokenCounts(
                        input: r[4].int, output: r[5].int,
                        cacheWrite: r[6].int, cacheWrite1h: r[7].int, cacheRead: r[8].int)))
        }
    }

    /// Reconciles stored advisor calls for a message against `desired`, undoing and deleting stale
    /// entries and recording any new or updated ones under their own models.
    private func syncClaudeAdvisors(
        messageID: String, day: String, existing: [StoredAdvisor], desired: [ClaudeLogParser.AdvisorUsage]
    ) throws {
        let existingByID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        let desiredByID = Dictionary(uniqueKeysWithValues: desired.map { (Self.advisorKey(messageID: messageID, position: $0.position), $0) })

        for (advisorID, old) in existingByID {
            guard desiredByID[advisorID] != old.usage else { continue }
            try addDaily(day: old.day, provider: .claude, model: old.usage.model, -old.usage.tokens)
            if let band = ContextBand.of(old.usage.tokens) {
                try addLong(day: old.day, provider: .claude, model: old.usage.model, band: band, -old.usage.tokens)
            }
            if desiredByID[advisorID] == nil {
                try db.run("DELETE FROM claude_advisor WHERE id = ?", [.text(advisorID)])
            }
        }
        for advisor in desired {
            let advisorID = Self.advisorKey(messageID: messageID, position: advisor.position)
            if let old = existingByID[advisorID], old.usage == advisor { continue }
            let targetDay = existingByID[advisorID]?.day ?? day
            try addTokens(day: targetDay, provider: .claude, model: advisor.model, advisor.tokens)
            try db.run("""
            INSERT OR REPLACE INTO claude_advisor
                (id, message_id, position, day, model, input, output, cache_write, cache_write_1h, cache_read)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(advisorID), .text(messageID), .int(Int64(advisor.position)), .text(targetDay), .text(advisor.model),
                  .int(advisor.tokens.input), .int(advisor.tokens.output), .int(advisor.tokens.cacheWrite),
                  .int(advisor.tokens.cacheWrite1h), .int(advisor.tokens.cacheRead)])
        }
    }

    // MARK: Activity stats

    func write(_ batch: StatBatch) throws {
        for (slot, value) in batch.sums where value != 0 {
            try db.run("""
            INSERT INTO daily_stat (day, provider, model, key, value) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(day, provider, model, key) DO UPDATE SET value = value + excluded.value
            """, [.text(slot.day), .text(slot.provider.rawValue), .text(slot.model), .text(slot.key), .int(value)])
        }
        for (slot, value) in batch.maxima where value > 0 {
            try db.run("""
            INSERT INTO daily_stat (day, provider, model, key, value) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(day, provider, model, key) DO UPDATE SET value = max(value, excluded.value)
            """, [.text(slot.day), .text(slot.provider.rawValue), .text(slot.model), .text(slot.key), .int(value)])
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
        try db.run("DELETE FROM claude_message WHERE day < ?", [.text(cutoff)])
        let removed = db.changes
        try db.run("DELETE FROM claude_advisor WHERE day < ?", [.text(cutoff)])
        try db.run("DELETE FROM claude_event WHERE day < ?", [.text(cutoff)])
        return removed
    }

    /// Prunes at most once per day, so refreshes don't scan the table each time.
    private func pruneClaudeMessagesDaily(now: Date = Date()) throws {
        let today = DayKey.string(for: now)
        guard try db.run("SELECT value FROM meta WHERE key = 'claude_message_pruned'").first?.first?.text != today
        else { return }
        try pruneClaudeMessages(now: now)
        try db.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('claude_message_pruned', ?)", [.text(today)])
    }

    /// A new response's tokens, in the daily totals and, if it was long, its Context Band.
    func addTokens(day: String, provider: ProviderID, model: String, _ t: TokenCounts) throws {
        try addDaily(day: day, provider: provider, model: model, t)
        if let band = ContextBand.of(t) {
            try addLong(day: day, provider: provider, model: model, band: band, t)
        }
    }

    func addDaily(day: String, provider: ProviderID, model: String, _ t: TokenCounts) throws {
        try db.run("""
        INSERT INTO daily_usage (day, provider, model, input, output, cache_write, cache_write_1h, cache_read)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(day, provider, model) DO UPDATE SET
            input = input + excluded.input,
            output = output + excluded.output,
            cache_write = cache_write + excluded.cache_write,
            cache_write_1h = cache_write_1h + excluded.cache_write_1h,
            cache_read = cache_read + excluded.cache_read
        """, [.text(day), .text(provider.rawValue), .text(model),
              .int(t.input), .int(t.output), .int(t.cacheWrite), .int(t.cacheWrite1h), .int(t.cacheRead)])
        if t.input < 0 || t.output < 0 || t.cacheWrite < 0 || t.cacheWrite1h < 0 || t.cacheRead < 0 {
            try db.run("""
            DELETE FROM daily_usage
            WHERE day = ? AND provider = ? AND model = ?
              AND input = 0 AND output = 0 AND cache_write = 0 AND cache_write_1h = 0 AND cache_read = 0
            """, [.text(day), .text(provider.rawValue), .text(model)])
        }
    }

    func addLong(day: String, provider: ProviderID, model: String, band: Int64, _ t: TokenCounts) throws {
        try db.run("""
        INSERT INTO daily_long_context (day, provider, model, band, input, output, cache_write, cache_write_1h, cache_read)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(day, provider, model, band) DO UPDATE SET
            input = input + excluded.input,
            output = output + excluded.output,
            cache_write = cache_write + excluded.cache_write,
            cache_write_1h = cache_write_1h + excluded.cache_write_1h,
            cache_read = cache_read + excluded.cache_read
        """, [.text(day), .text(provider.rawValue), .text(model), .int(band),
              .int(t.input), .int(t.output), .int(t.cacheWrite), .int(t.cacheWrite1h), .int(t.cacheRead)])
        if t.input < 0 || t.output < 0 || t.cacheWrite < 0 || t.cacheWrite1h < 0 || t.cacheRead < 0 {
            try db.run("""
            DELETE FROM daily_long_context
            WHERE day = ? AND provider = ? AND model = ? AND band = ?
              AND input = 0 AND output = 0 AND cache_write = 0 AND cache_write_1h = 0 AND cache_read = 0
            """, [.text(day), .text(provider.rawValue), .text(model), .int(band)])
        }
    }

    private func saveCursor(path: String, stamp: FileStamp, offset: Int64, state: String?) throws {
        try db.run("""
        INSERT OR REPLACE INTO file_cursor (path, inode, size, mtime, offset, state)
        VALUES (?, ?, ?, ?, ?, ?)
        """, [.text(path), .int(stamp.inode), .int(stamp.size),
              .int(stamp.mtime), .int(offset), state.map { .text($0) } ?? .null])
    }

    // MARK: Queries

    /// Daily rows with `day >= since` (inclusive), optionally for one provider.
    public func daily(since: String, provider: ProviderID? = nil) throws -> [DailyUsage] {
        var sql = "SELECT day, provider, model, input, output, cache_write, cache_write_1h, cache_read FROM daily_usage WHERE day >= ?"
        var params: [SQLiteDB.Value] = [.text(since)]
        if let provider {
            sql += " AND provider = ?"
            params.append(.text(provider.rawValue))
        }
        struct Key: Hashable { var day, provider, model: String }
        var long: [Key: [Int64: TokenCounts]] = [:]
        for r in try db.run(sql.replacingOccurrences(of: "model, input", with: "model, band, input")
            .replacingOccurrences(of: "daily_usage", with: "daily_long_context"), params)
        {
            let key = Key(day: r[0].text ?? "", provider: r[1].text ?? "", model: r[2].text ?? "")
            long[key, default: [:]][r[3].int] = TokenCounts(
                input: r[4].int, output: r[5].int, cacheWrite: r[6].int, cacheWrite1h: r[7].int, cacheRead: r[8].int)
        }
        return try db.run(sql, params).compactMap { r in
            guard let provider = r[1].text.flatMap(ProviderID.init(rawValue:)) else { return nil }
            let key = Key(day: r[0].text ?? "", provider: r[1].text ?? "", model: r[2].text ?? "")
            return DailyUsage(
                day: key.day,
                provider: provider,
                model: key.model,
                tokens: TokenCounts(input: r[3].int, output: r[4].int, cacheWrite: r[5].int, cacheWrite1h: r[6].int, cacheRead: r[7].int),
                long: long[key] ?? [:])
        }
    }

    /// Activity counters with `day >= since`.
    public func stats(since: String) throws -> [DailyStat] {
        try db.run("SELECT day, provider, model, key, value FROM daily_stat WHERE day >= ?", [.text(since)]).compactMap { r in
            guard let provider = r[1].text.flatMap(ProviderID.init(rawValue:)) else { return nil }
            return DailyStat(day: r[0].text ?? "", provider: provider, model: r[2].text ?? "", key: r[3].text ?? "", value: r[4].int)
        }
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

    struct Cursor {
        var stamp: FileStamp
        var offset: Int64
        var state: Data?
    }

    private func loadCursor(path: String) throws -> Cursor? {
        guard let r = try db.run(
            "SELECT inode, size, mtime, offset, state FROM file_cursor WHERE path = ?", [.text(path)]).first
        else { return nil }
        return Cursor(
            stamp: FileStamp(inode: r[0].int, size: r[1].int, mtime: r[2].int),
            offset: r[3].int,
            state: r[4].text.map { Data($0.utf8) })
    }

    /// Recursively visits `*.jsonl` files with one stat each, via fts(3): no Foundation
    /// objects per file, which matters with ~100k session files.
    static func walkJSONL(_ root: String, _ visit: (String, FileStamp) throws -> Void) throws {
        guard FileManager.default.fileExists(atPath: root) else { return }
        let rootC = strdup(root)
        defer { free(rootC) }
        var argv: [UnsafeMutablePointer<CChar>?] = [rootC, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
        defer { fts_close(fts) }
        while let entry = fts_read(fts) {
            let info = Int32(entry.pointee.fts_info)
            if info == FTS_D, entry.pointee.fts_level > 0, String(cString: entry.pointee.fts_accpath).split(separator: "/").last?.hasPrefix(".") == true {
                fts_set(fts, entry, FTS_SKIP)
                continue
            }
            guard info == FTS_F, let st = entry.pointee.fts_statp?.pointee else { continue }
            let path = String(cString: entry.pointee.fts_path)
            guard path.hasSuffix(".jsonl") else { continue }
            try visit(path, FileStamp(st))
        }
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
