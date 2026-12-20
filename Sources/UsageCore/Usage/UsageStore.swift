import Foundation
import os
import SQLite3

/// A row of the daily aggregate (ADR 0003).
public struct DailyUsage: Sendable, Equatable {
    public var day: String  // yyyy-MM-dd, local calendar day
    public var provider: ProviderID
    public var model: String
    public var tokens: TokenCounts
    /// The part of `tokens` from long requests, by Context Band, for Long-context Prices.
    public var long: [Int64: TokenCounts]
    /// Cost recorded directly by the client (`costUsdTicks` for Grok), when models.dev prices don't apply.
    public var reportedCost: Double?
    /// True when some tokens in this row lacked a reported cost.
    public var hasUnpricedTokens: Bool

    public init(
        day: String, provider: ProviderID, model: String, tokens: TokenCounts,
        long: [Int64: TokenCounts] = [:], reportedCost: Double? = nil, hasUnpricedTokens: Bool = false
    ) {
        self.day = day
        self.provider = provider
        self.model = model
        self.tokens = tokens
        self.long = long
        self.reportedCost = reportedCost
        self.hasUnpricedTokens = hasUnpricedTokens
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
public struct DailyStat: Sendable, Equatable {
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
    let names: StringTable

    public init(path: URL = Paths.appSupport.appendingPathComponent("usage.sqlite")) throws {
        let db = try SQLiteDB(path: path.path, incrementalVacuum: true)
        let names = StringTable(db: db)
        try HistorySchema.prepare(db, names: names)
        self.db = db
        self.names = names
    }

    /// Every write goes through here: a rollback also takes back the names it added.
    func write<T>(_ body: () throws -> T) throws -> T {
        do {
            return try db.transaction(body)
        } catch {
            names.forget()
            throw error
        }
    }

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
    public static var codexRoots: [URL] { Paths.codexLogRoots() }
    public static var antigravityRoots: [URL] { AntigravityHistory.conversationsRoots() }
    public static var grokRoots: [URL] { Paths.grokLogRoots() }
    public static var logRoots: [URL] { claudeRoots + codexRoots + antigravityRoots + grokRoots }

    /// Ingests every source. With `only`, just those log paths are checked instead of walking every root.
    @discardableResult
    public func ingestAll(
        only: Set<String>? = nil,
        progress: (@Sendable (IngestProgress) -> Void)? = nil) throws -> IngestResult
    {
        try ingestAll(
            only: only, claudeRoots: Self.claudeRoots, codexRoots: Self.codexRoots,
            antigravityRoots: Self.antigravityRoots, grokRoots: Self.grokRoots, progress: progress)
    }

    /// Ingests one added login's logs into this store, leaving every other source untouched (ADR 0020).
    @discardableResult
    public func ingest(
        account: Account,
        progress: (@Sendable (IngestProgress) -> Void)? = nil) throws -> IngestResult
    {
        let roots = account.logRoots
        return try ingestAll(
            only: nil,
            claudeRoots: account.provider == .claude ? roots : [],
            codexRoots: account.provider == .codex ? roots : [],
            antigravityRoots: [],
            grokRoots: account.provider == .grok ? roots : [],
            progress: progress)
    }

    private static let sidecarSuffixes = ["", "-wal", "-shm", "-journal"]

    /// An added login's own history database, beside the main one (ADR 0020).
    public static func accountPath(_ id: String, beside main: URL) -> URL {
        let stem = main.deletingPathExtension().lastPathComponent
        return main.deletingLastPathComponent().appendingPathComponent("\(stem)-\(id).sqlite")
    }

    /// Deletes a SQLite database and its WAL/journal siblings, ignoring any that aren't there.
    public static func removeFiles(at url: URL) {
        let fm = FileManager.default
        for suffix in sidecarSuffixes {
            try? fm.removeItem(atPath: url.path + suffix)
        }
    }

    /// Deletes `<stem>-<id>.sqlite*` files beside `main` whose account id isn't in `ids`.
    /// Never touches `main` or unrelated files.
    public static func removeAccountFiles(beside main: URL, keeping ids: Set<String>) {
        let folder = main.deletingLastPathComponent()
        let stem = main.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty, let entries = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        let prefix = stem + "-"
        let mainName = main.lastPathComponent
        let fm = FileManager.default
        for entry in entries {
            if sidecarSuffixes.contains(where: { entry == mainName + $0 }) { continue }
            guard let id = accountID(in: entry, prefix: prefix), !ids.contains(id) else { continue }
            try? fm.removeItem(at: folder.appendingPathComponent(entry))
        }
    }

    private static func accountID(in fileName: String, prefix: String) -> String? {
        guard fileName.hasPrefix(prefix) else { return nil }
        let rest = fileName.dropFirst(prefix.count)
        guard let suffix = sidecarSuffixes.first(where: { rest.hasSuffix(".sqlite" + $0) }) else { return nil }
        let id = rest.dropLast(".sqlite".count + suffix.count)
        let parts = id.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2,
              ProviderID(rawValue: String(parts[0])) != nil,
              !parts[1].isEmpty,
              parts[1].utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
        else { return nil }
        return String(id)
    }

    @discardableResult
    func ingestAll(
        only: Set<String>?, claudeRoots: [URL], codexRoots: [URL] = [], antigravityRoots: [URL],
        grokRoots: [URL] = [], progress: (@Sendable (IngestProgress) -> Void)? = nil
    ) throws -> IngestResult {
        var total = antigravityRoots.isEmpty
            ? IngestResult(filesScanned: 0, bytesRead: 0, recordsAdded: 0)
            : try ingestAntigravity(roots: antigravityRoots, only: only, progress: progress)
        if !claudeRoots.isEmpty {
            let claude = try ingestClaude(roots: claudeRoots, only: only, progress: progress)
            total.filesScanned += claude.filesScanned
            total.bytesRead += claude.bytesRead
            total.recordsAdded += claude.recordsAdded
        }
        if !codexRoots.isEmpty {
            let codex = try ingestCodex(roots: codexRoots, only: only, progress: progress)
            total.filesScanned += codex.filesScanned
            total.bytesRead += codex.bytesRead
            total.recordsAdded += codex.recordsAdded
        }
        if !grokRoots.isEmpty {
            let grok = try ingestGrok(roots: grokRoots, only: only, progress: progress)
            total.filesScanned += grok.filesScanned
            total.bytesRead += grok.bytesRead
            total.recordsAdded += grok.recordsAdded
        }
        try pruneClaudeMessagesDaily()
        return total
    }

    /// Reads only bytes appended since the last run of each changed Codex rollout log.
    /// Returns immediately with zero database work when `roots` is empty.
    @discardableResult
    public func ingestCodex(
        roots: [URL] = UsageStore.codexRoots,
        only: Set<String>? = nil,
        progress: (@Sendable (IngestProgress) -> Void)? = nil) throws -> IngestResult
    {
        var result = IngestResult(filesScanned: 0, bytesRead: 0, recordsAdded: 0)
        guard !roots.isEmpty else { return result }

        var changed: [(String, FileStamp)] = []
        var knownStamps: [String: FileStamp]?
        if let only {
            let rootPaths = roots.map { $0.path + "/" }
            for path in only where path.hasSuffix(".jsonl") && rootPaths.contains(where: path.hasPrefix) {
                if let stamp = Self.stamp(path), try savedCodexCursor(path)?.stamp != stamp { changed.append((path, stamp)) }
            }
        } else {
            let known = try savedStamps()
            for root in roots {
                try Self.walkJSONL(root.path) { path, stamp in
                    if known[path] != stamp { changed.append((path, stamp)) }
                }
            }
            knownStamps = known
        }
        guard !changed.isEmpty else { return result }
        changed = changed.inOrder { $0.1.mtime < $1.1.mtime }

        let isLarge = changed.count > 50
        if isLarge { try? db.exec("PRAGMA cache_size=-8000") }
        defer {
            if isLarge {
                try? db.exec("PRAGMA cache_size=-2000; PRAGMA shrink_memory")
                malloc_zone_pressure_relief(nil, 0)
            }
        }

        let batchSize = 200
        let readBuffer = JSONLReader.Buffer()
        var index = 0
        while index < changed.count {
            let files = changed[index..<min(index + batchSize, changed.count)]
            try write {
                var tokens = TokenBatch()
                var stats = StatBatch()
                var cursors: [(path: String, stamp: FileStamp, offset: Int64, state: [UInt8])] = []
                cursors.reserveCapacity(files.count)

                for (path, stamp) in files {
                    let (read, added, endOffset, state) = try autoreleasepool {
                        let isNew = knownStamps.map { $0[path] == nil } ?? false
                        let cursor = isNew ? nil : try savedCodexCursor(path)
                        var parser = CodexLogParser()
                        var offset: Int64 = 0
                        if let cursor {
                            if cursor.continues(to: stamp), let decoded = cursor.parser {
                                parser = decoded
                                offset = cursor.offset
                            } else if let decoded = cursor.parser {
                                parser = CodexLogParser(replaying: decoded)
                            }
                        }
                        var added = 0
                        let url = URL(fileURLWithPath: path)
                        let endOffset = try JSONLReader.forEachLine(url: url, from: offset, buffer: readBuffer) { line in
                            let currentModel = ModelName.normalize(parser.model ?? "unknown")
                            let record = parser.consume(line: line) { event in
                                stats.add(event, provider: .codex, model: currentModel)
                            }
                            guard let record else { return }
                            let day = DayKey.string(for: record.timestamp)
                            let model = ModelName.normalize(record.model)
                            tokens.addTokens(day: day, provider: .codex, model: model, record.tokens)
                            stats.addResponse(day: day, provider: .codex, model: model, at: record.timestamp, tokens: record.tokens)
                            added += 1
                        }
                        return (endOffset - offset, added, endOffset, parser.encodeState())
                    }
                    cursors.append((path, stamp, endOffset, state))
                    knownStamps?[path] = stamp
                    result.filesScanned += 1
                    result.bytesRead += read
                    result.recordsAdded += added
                }

                try flush(tokens)
                try write(stats)
                let sortedCursors = try cursors.map { item -> (directory: Int64, name: String, stamp: FileStamp, offset: Int64, state: [UInt8]) in
                    let p = LogPath(item.path)
                    return (try names.intern(p.directory, .directory), p.name, item.stamp, item.offset, item.state)
                }.inOrder { ($0.directory, $0.name) < ($1.directory, $1.name) }
                try db.withPrepared("""
                INSERT OR REPLACE INTO file_cursor (dir, name, inode, size, mtime, offset, state) VALUES (?, ?, ?, ?, ?, ?, ?)
                """) { stmt in
                    for c in sortedCursors {
                        SQLiteDB.bindInt(stmt, 1, c.directory)
                        SQLiteDB.bindText(stmt, 2, c.name)
                        SQLiteDB.bindInt(stmt, 3, c.stamp.inode)
                        SQLiteDB.bindInt(stmt, 4, c.stamp.size)
                        SQLiteDB.bindInt(stmt, 5, c.stamp.mtime)
                        SQLiteDB.bindInt(stmt, 6, c.offset)
                        SQLiteDB.bindBlob(stmt, 7, c.state)
                        try db.stepPrepared(stmt)
                    }
                }
            }
            index += files.count
            progress?(IngestProgress(filesDone: index, filesTotal: changed.count))
        }
        return result
    }

    private struct CodexCursor {
        var stamp: FileStamp
        var offset: Int64
        var parser: CodexLogParser?

        func continues(to now: FileStamp) -> Bool {
            stamp.inode == now.inode && (now.size > stamp.size || now == stamp)
        }
    }

    private func savedCodexCursor(_ path: String) throws -> CodexCursor? {
        let p = LogPath(path)
        guard let directory = try names.find(p.directory, .directory) else { return nil }
        return try db.queryOne(
            "SELECT inode, size, mtime, offset, state FROM file_cursor WHERE dir = ? AND name = ?",
            bind: { SQLiteDB.bindInt($0, 1, directory); SQLiteDB.bindText($0, 2, p.name) }
        ) { stmt in
            CodexCursor(
                stamp: FileStamp(inode: SQLiteDB.columnInt(stmt, 0), size: SQLiteDB.columnInt(stmt, 1), mtime: SQLiteDB.columnInt(stmt, 2)),
                offset: SQLiteDB.columnInt(stmt, 3),
                parser: SQLiteDB.columnRawBytes(stmt, 4) { CodexLogParser.decodeState($0) } ?? nil)
        }
    }

    /// Reads only bytes appended since the last run of each changed Claude transcript.
    /// Returns immediately with zero database work when `roots` is empty.
    @discardableResult
    public func ingestClaude(
        roots: [URL] = UsageStore.claudeRoots,
        only: Set<String>? = nil,
        progress: (@Sendable (IngestProgress) -> Void)? = nil) throws -> IngestResult
    {
        var result = IngestResult(filesScanned: 0, bytesRead: 0, recordsAdded: 0)
        guard !roots.isEmpty else { return result }
        var changed: [(String, FileStamp)] = []
        /// The stamps saved for every log, when all of them are checked.
        var knownStamps: [String: FileStamp]?
        if let only {
            let rootPaths = roots.map { $0.path + "/" }
            for path in only where path.hasSuffix(".jsonl") && rootPaths.contains(where: path.hasPrefix) {
                if let stamp = Self.stamp(path), try savedCursor(path)?.stamp != stamp { changed.append((path, stamp)) }
            }
        } else {
            let known = try savedStamps()
            for root in roots {
                try Self.walkJSONL(root.path) { path, stamp in
                    if known[path] != stamp { changed.append((path, stamp)) }
                }
            }
            knownStamps = known
        }
        // Oldest first, so a fork's parent is ingested before the fork when both are new.
        changed = changed.inOrder { $0.1.mtime < $1.1.mtime }

        guard !changed.isEmpty else { return result }
        // A large import touches most of the database in every batch. Holding it all in memory writes
        // each page once per batch instead of each time it's pushed out.
        let isLarge = changed.count > 50
        if isLarge { try? db.exec("PRAGMA cache_size=-8000") }
        defer {
            if isLarge {
                try? db.exec("PRAGMA cache_size=-2000; PRAGMA shrink_memory")
                // It also leaves the malloc heap full of freed pages; hand them back to the OS so the
                // idle footprint stays small.
                malloc_zone_pressure_relief(nil, 0)
            }
        }
        var known: KnownIDs?
        let batchSize = 200
        let readBuffer = JSONLReader.Buffer()
        var index = 0
        while index < changed.count {
            let files = changed[index..<min(index + batchSize, changed.count)]
            try write {
                var batch = ClaudeBatch(known: isLarge ? try knownIDs(current: known) : nil)
                known = nil  // Held once, so adding to it doesn't copy it.
                for (path, stamp) in files {
                    let (read, added) = try autoreleasepool {
                        // Most files of a first import have no cursor, so don't look for one.
                        let isNew = knownStamps.map { $0[path] == nil } ?? false
                        let cursor = isNew ? nil : try batch.cursors[path] ?? savedCursor(path)
                        return try ingestClaudeFile(
                            path: path, stamp: stamp, resuming: cursor.flatMap { $0.continues(to: stamp) ? $0 : nil },
                            buffer: readBuffer, batch: &batch)
                    }
                    knownStamps?[path] = stamp
                    result.filesScanned += 1
                    result.bytesRead += read
                    result.recordsAdded += added
                    // Later files find these in the database instead, so memory stays bounded.
                    if batch.rowCount >= ClaudeBatch.maximumRows { try writeRows(of: &batch) }
                }
                try writeRows(of: &batch)
                try flush(batch.tokens)
                try write(batch.stats)
                known = batch.known
            }
            index += files.count
            progress?(IngestProgress(filesDone: index, filesTotal: changed.count))
        }
        return result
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

    /// Where reading a log stopped.
    private struct Cursor {
        var stamp: FileStamp
        var offset: Int64
        var session: ClaudeLogParser.Session?

        /// Whether the file now has only been added to, as far as its stamp can tell.
        func continues(to now: FileStamp) -> Bool {
            stamp.inode == now.inode && (now.size > stamp.size || now == stamp)
        }
    }

    /// Remembers every saved id in a fixed megabyte, so a large import needn't look in the database for
    /// each new one. A Bloom filter: it can take a new id for a known one, never the reverse.
    private struct KnownIDs {
        /// SQLite's `data_version` when the ids were read.
        let version: Int64
        private var bits = [UInt64](repeating: 0, count: 1 << 17)

        init(version: Int64) { self.version = version }

        private func places(_ id: CompactID) -> (UInt64, UInt64) {
            let hash = UInt64(bitPattern: Int64(id.hashValue))
            return (hash & 0x7F_FFFF, hash >> 32 & 0x7F_FFFF)
        }

        mutating func insert(_ id: CompactID) {
            let (a, b) = places(id)
            bits[Int(a >> 6)] |= 1 << (a & 63)
            bits[Int(b >> 6)] |= 1 << (b & 63)
        }

        func mayContain(_ id: CompactID) -> Bool {
            let (a, b) = places(id)
            return bits[Int(a >> 6)] & (1 << (a & 63)) != 0 && bits[Int(b >> 6)] & (1 << (b & 63)) != 0
        }
    }

    /// `current`, unless another process has written since: an id it added would be counted twice, so
    /// they're all read again. Called inside the transaction that relies on them.
    private func knownIDs(current: KnownIDs?) throws -> KnownIDs {
        // Changes only when another connection commits.
        let version = try db.queryOne("PRAGMA data_version") { SQLiteDB.columnInt($0, 0) } ?? 0
        if let current, current.version == version { return current }
        var fresh = KnownIDs(version: version)
        for table in ["claude_message", "claude_event"] {
            try db.query("SELECT id FROM \(table)") { stmt in
                if let id = SQLiteDB.columnRawBytes(stmt, 0, { CompactID(stored: $0) }) { fresh.insert(id) }
            }
        }
        return fresh
    }

    private struct StoredAdvisor {
        var day: Int64
        var usage: ClaudeLogParser.AdvisorUsage
    }

    /// What one transaction has counted so far. Rows wait here so they can be written in key order,
    /// and later files in the batch look here before the database: together they're always what the
    /// database would hold had each row been written at once.
    private struct ClaudeBatch {
        static let maximumRows = 8192

        struct Message {
            var day: Int64
            var data: [UInt8]
            var advisors: [StoredAdvisor]
            /// Whether its advisor calls have to be written, and whether older ones may be there.
            var advisorsChanged: Bool
            var isSaved: Bool
        }

        var known: KnownIDs?
        var tokens = TokenBatch()
        var stats = StatBatch()
        var messages: [CompactID: Message] = [:]
        var events: [CompactID: Int64] = [:]
        var cursors: [String: Cursor] = [:]

        var rowCount: Int { messages.count + events.count }

        func mayBeSaved(_ id: CompactID) -> Bool { known?.mayContain(id) ?? true }
    }

    private func ingestClaudeFile(
        path: String, stamp: FileStamp, resuming cursor: Cursor?, buffer: JSONLReader.Buffer, batch: inout ClaudeBatch
    ) throws -> (read: Int64, added: Int) {
        // Counting is per message id and idempotent, so a replaced or truncated file can simply
        // be re-read from the start.
        let offset = cursor?.offset ?? 0
        var session = cursor?.session ?? ClaudeLogParser.Session(subagentFile: path.contains("/subagents/"))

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
            if try count(message, id: CompactID(id), in: &batch) { added += 1 }
        }
        for event in events {
            let id = CompactID(event.id)
            guard try batch.events[id] == nil && !(batch.mayBeSaved(id) && isSaved(event: id)) else { continue }
            let (day, number, _) = DayKey.moment(for: event.at)
            batch.events[id] = number
            switch event {
            case let .prompt(_, _, model):
                batch.stats.add(day: day, provider: .claude, model: model, key: StatKey.prompts, value: 1)
            case let .edit(_, _, model, addedLines, removedLines):
                batch.stats.add(day: day, provider: .claude, model: model, key: StatKey.linesAdded, value: addedLines)
                batch.stats.add(day: day, provider: .claude, model: model, key: StatKey.linesRemoved, value: removedLines)
            case let .compaction(_, _, model, dropped):
                batch.stats.add(day: day, provider: .claude, model: model, key: StatKey.compactions, value: 1)
                batch.stats.add(day: day, provider: .claude, model: model, key: StatKey.compactedTokens, value: dropped)
            }
        }
        batch.cursors[path] = Cursor(stamp: stamp, offset: endOffset, session: session)
        return (endOffset - offset, added)
    }

    /// Counts a message's usage, advisor calls and activity, replacing any earlier count for the same id.
    /// Returns true for a message seen for the first time.
    private func count(_ message: ClaudeMessage, id: CompactID, in batch: inout ClaudeBatch) throws -> Bool {
        let record = message.record
        let advisors = message.advisors.map {
            ClaudeLogParser.AdvisorUsage(position: $0.position, model: ModelName.normalize($0.model), tokens: $0.tokens)
        }
        let newStats = MessageStats(message)

        guard let saved = try batch.messages[id] ?? (batch.mayBeSaved(id) ? savedMessage(id) : nil) else {
            let (day, number, _) = DayKey.moment(for: record.timestamp)
            let model = ModelName.normalize(record.model)
            batch.tokens.addTokens(day: day, provider: .claude, model: model, record.tokens)
            let stored = recount(advisors, replacing: [], day: number, tokens: &batch.tokens)
            batch.stats.addNewMessage(day: day, provider: .claude, model: model, stats: newStats, tokens: record.tokens)
            batch.messages[id] = ClaudeBatch.Message(
                day: number, data: try encode(day: number, model: names.intern(model, .model), tokens: record.tokens, stats: newStats),
                advisors: stored, advisorsChanged: !stored.isEmpty, isSaved: false)
            return true
        }

        // Another copy of a message already counted: it keeps the first one's day and model.
        guard let (modelID, old, oldStats) = try saved.data.withUnsafeBytes({
            try MessageData.decode($0, day: saved.day, toolName: names.string)
        }), let model = try names.string(modelID) else { throw Self.unreadable }
        let oldAdvisors = saved.advisors.map(\.usage)
        let replaceUsage = TokenCounts.shouldReplaceUsage(
            oldTokens: old, oldAdvisors: oldAdvisors, newTokens: record.tokens, newAdvisors: advisors)
        let final = replaceUsage ? record.tokens : old
        let mergedStats = newStats.merged(with: oldStats)
        let tokensChanged = final != old
        let advisorsChanged = replaceUsage && advisors != oldAdvisors
        let statsChanged = mergedStats != oldStats
        guard tokensChanged || advisorsChanged || statsChanged else { return false }

        let day = DayKey.string(fromDayNumber: saved.day)
        var updated = saved
        if tokensChanged {
            batch.tokens.addDaily(day: day, provider: .claude, model: model, -old)
            batch.tokens.addDaily(day: day, provider: .claude, model: model, final)
            if let band = ContextBand.of(old) {
                batch.tokens.addLong(day: day, provider: .claude, model: model, band: band, -old)
            }
            if let band = ContextBand.of(final) {
                batch.tokens.addLong(day: day, provider: .claude, model: model, band: band, final)
            }
        }
        if advisorsChanged {
            updated.advisors = recount(advisors, replacing: saved.advisors, day: saved.day, tokens: &batch.tokens)
            updated.advisorsChanged = true
        }
        if tokensChanged || statsChanged {
            batch.stats.replace(
                day: day, provider: .claude, model: model,
                old: oldStats?.contributions(tokens: old) ?? [:], new: mergedStats.contributions(tokens: final))
            if final.context < old.context {
                // Flush pending batch stats so SQLite has the exact current peak before lowering it.
                try write(batch.stats)
                batch.stats = StatBatch()
                try lowerPeak(day: saved.day, model: modelID, from: old.context, without: id, in: batch)
            }
            batch.stats.addMaximum(day: day, provider: .claude, model: model, StatKey.contextMax, final.context)
            updated.data = try encode(day: saved.day, model: modelID, tokens: final, stats: mergedStats)
        }
        batch.messages[id] = updated
        return false
    }

    /// A complete copy can carry less context than its preliminary line. If that line set the day's
    /// peak, drops it to the largest of the day's other messages.
    private func lowerPeak(day: Int64, model: Int64, from peak: Int64, without id: CompactID, in batch: ClaudeBatch) throws {
        guard let key = try names.find(StatKey.contextMax, .statKey) else { return }
        func bindKey(_ stmt: OpaquePointer, _ first: Int32) {
            SQLiteDB.bindInt(stmt, first, day)
            SQLiteDB.bindInt(stmt, first + 1, ProviderID.claude.code)
            SQLiteDB.bindInt(stmt, first + 2, model)
            SQLiteDB.bindInt(stmt, first + 3, key)
        }
        let current = try db.queryOne(
            "SELECT value FROM daily_stat WHERE day = ? AND provider = ? AND model = ? AND key = ?", bind: { bindKey($0, 1) }
        ) { SQLiteDB.columnInt($0, 0) }
        guard current == peak else { return }

        var others: Int64 = 0
        func context(_ data: UnsafeRawBufferPointer) throws -> Int64 {
            var reader = ByteReader(data)
            guard let usage = MessageData.usage(&reader) else { throw Self.unreadable }
            return usage.model == model ? usage.tokens.context : 0
        }
        try db.query("SELECT id, data FROM claude_message WHERE day = ?", bind: { SQLiteDB.bindInt($0, 1, day) }) { stmt in
            let other = SQLiteDB.columnRawBytes(stmt, 0) { CompactID(stored: $0) }
            guard let other, other != id, batch.messages[other] == nil else { return }
            others = max(others, try SQLiteDB.columnRawBytes(stmt, 1, context) ?? 0)
        }
        for (other, message) in batch.messages where other != id && message.day == day {
            others = max(others, try message.data.withUnsafeBytes(context))
        }
        try db.execute("UPDATE daily_stat SET value = ? WHERE day = ? AND provider = ? AND model = ? AND key = ?") { stmt in
            SQLiteDB.bindInt(stmt, 1, others)
            bindKey(stmt, 2)
        }
    }

    /// Moves the totals from `old` advisor calls to `new` ones, each under its own model. A call keeps
    /// the day it was first counted on.
    private func recount(
        _ new: [ClaudeLogParser.AdvisorUsage], replacing old: [StoredAdvisor], day: Int64, tokens: inout TokenBatch
    ) -> [StoredAdvisor] {
        guard !new.isEmpty || !old.isEmpty else { return [] }
        let before = Dictionary(uniqueKeysWithValues: old.map { ($0.usage.position, $0) })
        let after = Dictionary(uniqueKeysWithValues: new.map { ($0.position, $0) })
        for stored in old where after[stored.usage.position] != stored.usage {
            let usage = stored.usage, day = DayKey.string(fromDayNumber: stored.day)
            tokens.addDaily(day: day, provider: .claude, model: usage.model, -usage.tokens)
            if let band = ContextBand.of(usage.tokens) {
                tokens.addLong(day: day, provider: .claude, model: usage.model, band: band, -usage.tokens)
            }
        }
        return new.map { usage in
            let stored = before[usage.position]
            if let stored, stored.usage == usage { return stored }
            let target = stored?.day ?? day
            tokens.addTokens(day: DayKey.string(fromDayNumber: target), provider: .claude, model: usage.model, usage.tokens)
            return StoredAdvisor(day: target, usage: usage)
        }
    }

    // MARK: Rows

    private static var unreadable: ProviderError { .unexpected("A saved message can't be read") }

    private func encode(day: Int64, model: Int64, tokens: TokenCounts, stats: MessageStats) throws -> [UInt8] {
        try MessageData.encode(day: day, model: model, tokens: tokens, stats: stats) { try names.intern($0, .tool) }
    }

    private func savedMessage(_ id: CompactID) throws -> ClaudeBatch.Message? {
        let row = try db.queryOne(
            "SELECT day, data FROM claude_message WHERE id = ?", bind: { SQLiteDB.bindBlob($0, 1, id.bytes) }
        ) { (SQLiteDB.columnInt($0, 0), SQLiteDB.columnRawBytes($0, 1) { Array($0) } ?? []) }
        guard let (day, data) = row else { return nil }
        var advisors: [StoredAdvisor] = []
        try db.query("""
        SELECT position, day, model, input, output, cache_write, cache_write_1h, cache_read
        FROM claude_advisor WHERE message_id = ? ORDER BY position
        """, bind: { SQLiteDB.bindBlob($0, 1, id.bytes) }) { stmt in
            guard let model = try names.string(SQLiteDB.columnInt(stmt, 2)) else { throw Self.unreadable }
            advisors.append(StoredAdvisor(day: SQLiteDB.columnInt(stmt, 1), usage: ClaudeLogParser.AdvisorUsage(
                position: Int(SQLiteDB.columnInt(stmt, 0)), model: model, tokens: Self.tokens(stmt, from: 3))))
        }
        return ClaudeBatch.Message(day: day, data: data, advisors: advisors, advisorsChanged: false, isSaved: true)
    }

    private func isSaved(event id: CompactID) throws -> Bool {
        try db.queryOne("SELECT 1 FROM claude_event WHERE id = ?", bind: { SQLiteDB.bindBlob($0, 1, id.bytes) }) { _ in true } ?? false
    }

    private func savedStamps() throws -> [String: FileStamp] {
        var stamps: [String: FileStamp] = [:]
        try db.query("SELECT dir, name, inode, size, mtime FROM file_cursor") { stmt in
            guard let directory = try names.string(SQLiteDB.columnInt(stmt, 0)) else { return }
            stamps[directory + SQLiteDB.columnText(stmt, 1)] = FileStamp(
                inode: SQLiteDB.columnInt(stmt, 2), size: SQLiteDB.columnInt(stmt, 3), mtime: SQLiteDB.columnInt(stmt, 4))
        }
        return stamps
    }

    private func savedCursor(_ path: String) throws -> Cursor? {
        let path = LogPath(path)
        guard let directory = try names.find(path.directory, .directory) else { return nil }
        return try db.queryOne(
            "SELECT inode, size, mtime, offset, state FROM file_cursor WHERE dir = ? AND name = ?",
            bind: { SQLiteDB.bindInt($0, 1, directory); SQLiteDB.bindText($0, 2, path.name) }
        ) { stmt in
            Cursor(
                stamp: FileStamp(inode: SQLiteDB.columnInt(stmt, 0), size: SQLiteDB.columnInt(stmt, 1), mtime: SQLiteDB.columnInt(stmt, 2)),
                offset: SQLiteDB.columnInt(stmt, 3),
                session: try SQLiteDB.columnRawBytes(stmt, 4) { try ClaudeLogParser.Session.decode($0, modelName: names.string) } ?? nil)
        }
    }

    /// Writes the waiting rows in key order, so each page is visited once, and empties them.
    private func writeRows(of batch: inout ClaudeBatch) throws {
        for id in batch.messages.keys { batch.known?.insert(id) }
        for id in batch.events.keys { batch.known?.insert(id) }
        let messages = batch.messages.sorted { $0.key < $1.key }
        try db.withPrepared("INSERT OR REPLACE INTO claude_message (id, day, data) VALUES (?, ?, ?)") { stmt in
            for (id, message) in messages {
                SQLiteDB.bindBlob(stmt, 1, id.bytes)
                SQLiteDB.bindInt(stmt, 2, message.day)
                SQLiteDB.bindBlob(stmt, 3, message.data)
                try db.stepPrepared(stmt)
            }
        }
        for (id, message) in messages where message.advisorsChanged {
            if message.isSaved {
                try db.execute("DELETE FROM claude_advisor WHERE message_id = ?") { SQLiteDB.bindBlob($0, 1, id.bytes) }
            }
            for advisor in message.advisors {
                let model = try names.intern(advisor.usage.model, .model)
                try db.execute("""
                INSERT INTO claude_advisor (message_id, position, day, model, input, output, cache_write, cache_write_1h, cache_read)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """) { stmt in
                    SQLiteDB.bindBlob(stmt, 1, id.bytes)
                    SQLiteDB.bindInt(stmt, 2, Int64(advisor.usage.position))
                    SQLiteDB.bindInt(stmt, 3, advisor.day)
                    SQLiteDB.bindInt(stmt, 4, model)
                    Self.bind(advisor.usage.tokens, to: stmt, from: 5)
                }
            }
        }
        try db.withPrepared("INSERT INTO claude_event (id, day) VALUES (?, ?)") { stmt in
            for (id, day) in batch.events.sorted(by: { $0.key < $1.key }) {
                SQLiteDB.bindBlob(stmt, 1, id.bytes)
                SQLiteDB.bindInt(stmt, 2, day)
                try db.stepPrepared(stmt)
            }
        }
        let cursors = try batch.cursors.map { path, cursor in
            let path = LogPath(path)
            return (directory: try names.intern(path.directory, .directory), name: path.name, cursor: cursor)
        }.inOrder { ($0.directory, $0.name) < ($1.directory, $1.name) }
        for (directory, name, cursor) in cursors {
            let state = try cursor.session?.encodeCompact { try names.intern($0, .model) }
            try db.execute("""
            INSERT OR REPLACE INTO file_cursor (dir, name, inode, size, mtime, offset, state) VALUES (?, ?, ?, ?, ?, ?, ?)
            """) { stmt in
                SQLiteDB.bindInt(stmt, 1, directory)
                SQLiteDB.bindText(stmt, 2, name)
                SQLiteDB.bindInt(stmt, 3, cursor.stamp.inode)
                SQLiteDB.bindInt(stmt, 4, cursor.stamp.size)
                SQLiteDB.bindInt(stmt, 5, cursor.stamp.mtime)
                SQLiteDB.bindInt(stmt, 6, cursor.offset)
                if let state { SQLiteDB.bindBlob(stmt, 7, state) } else { SQLiteDB.bindNull(stmt, 7) }
            }
        }
        batch.messages = [:]
        batch.events = [:]
        batch.cursors = [:]
    }

    private static func tokens(_ stmt: OpaquePointer, from column: Int32) -> TokenCounts {
        TokenCounts(
            input: SQLiteDB.columnInt(stmt, column), output: SQLiteDB.columnInt(stmt, column + 1),
            cacheWrite: SQLiteDB.columnInt(stmt, column + 2), cacheWrite1h: SQLiteDB.columnInt(stmt, column + 3),
            cacheRead: SQLiteDB.columnInt(stmt, column + 4))
    }

    private static func bind(_ t: TokenCounts, to stmt: OpaquePointer, from index: Int32) {
        SQLiteDB.bindInt(stmt, index, t.input)
        SQLiteDB.bindInt(stmt, index + 1, t.output)
        SQLiteDB.bindInt(stmt, index + 2, t.cacheWrite)
        SQLiteDB.bindInt(stmt, index + 3, t.cacheWrite1h)
        SQLiteDB.bindInt(stmt, index + 4, t.cacheRead)
    }

    /// The key of a daily table's row, as it's stored. `last` is the band or counter, if it has one.
    private struct RowKey: Hashable, Comparable {
        var day: Int64
        var provider: Int64
        var model: Int64
        var last: Int64 = 0

        static func < (a: RowKey, b: RowKey) -> Bool {
            (a.day, a.provider, a.model, a.last) < (b.day, b.provider, b.model, b.last)
        }

        func bind(to stmt: OpaquePointer, hasLast: Bool) {
            SQLiteDB.bindInt(stmt, 1, day)
            SQLiteDB.bindInt(stmt, 2, provider)
            SQLiteDB.bindInt(stmt, 3, model)
            if hasLast { SQLiteDB.bindInt(stmt, 4, last) }
        }
    }

    private func rowKey(day: String, provider: ProviderID, model: String, last: Int64 = 0) throws -> RowKey {
        guard let number = DayKey.dayNumber(for: day) else { throw ProviderError.unexpected("Not a day: \(day)") }
        return RowKey(day: number, provider: provider.code, model: try names.intern(model, .model), last: last)
    }

    // MARK: Activity stats

    func write(_ batch: StatBatch) throws {
        // Numbered in name order, most rows are read back in the order `stats` returns them.
        for key in Set(batch.sums.keys.map(\.key)).union(batch.maxima.keys.map(\.key)).inOrder(<) { _ = try names.intern(key, .statKey) }
        func save(_ values: [StatBatch.Slot: Int64], where isKept: (Int64) -> Bool, update: String) throws {
            let rows = try values.filter { isKept($0.value) }.map { slot, value in
                (key: try rowKey(day: slot.day, provider: slot.provider, model: slot.model, last: names.intern(slot.key, .statKey)), value: value)
            }.inOrder { $0.key < $1.key }
            guard !rows.isEmpty else { return }
            try db.withPrepared("""
            INSERT INTO daily_stat (day, provider, model, key, value) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(day, provider, model, key) DO UPDATE SET value = \(update)
            """) { stmt in
                for (key, value) in rows {
                    key.bind(to: stmt, hasLast: true)
                    SQLiteDB.bindInt(stmt, 5, value)
                    try db.stepPrepared(stmt)
                }
            }
        }
        try save(batch.sums, where: { $0 != 0 }, update: "value + excluded.value")
        try save(batch.maxima, where: { $0 > 0 }, update: "max(value, excluded.value)")
    }

    func flush(_ batch: TokenBatch) throws {
        try flush(
            batch.daily.map { (try rowKey(day: $0.key.day, provider: $0.key.provider, model: $0.key.model), $0.value) },
            lowered: batch.dailyTouchedNegative.map { try rowKey(day: $0.day, provider: $0.provider, model: $0.model) },
            table: "daily_usage", last: nil)
        try flush(
            batch.long.map { (try rowKey(day: $0.key.day, provider: $0.key.provider, model: $0.key.model, last: $0.key.band), $0.value) },
            lowered: batch.longTouchedNegative.map { try rowKey(day: $0.day, provider: $0.provider, model: $0.model, last: $0.band) },
            table: "daily_long_context", last: "band")
    }

    /// Adds token changes to a daily table, then drops those of the `lowered` rows that came to nothing.
    private func flush(_ rows: [(key: RowKey, tokens: TokenCounts)], lowered: [RowKey], table: String, last: String?) throws {
        let columns = ["day", "provider", "model"] + (last.map { [$0] } ?? [])
        let counts = ["input", "output", "cache_write", "cache_write_1h", "cache_read"]
        let dropped = Set(lowered)
        let kept = rows.filter { !($0.tokens == TokenCounts() && dropped.contains($0.key)) }
        if !kept.isEmpty {
            let names = columns + counts
            try db.withPrepared("""
            INSERT INTO \(table) (\(names.joined(separator: ", "))) VALUES (\(names.map { _ in "?" }.joined(separator: ", ")))
            ON CONFLICT(\(columns.joined(separator: ", "))) DO UPDATE SET \(counts.map { "\($0) = \($0) + excluded.\($0)" }.joined(separator: ", "))
            """) { stmt in
                for (key, tokens) in kept.inOrder({ $0.key < $1.key }) {
                    key.bind(to: stmt, hasLast: last != nil)
                    Self.bind(tokens, to: stmt, from: Int32(columns.count) + 1)
                    try db.stepPrepared(stmt)
                }
            }
        }
        if !lowered.isEmpty {
            try db.withPrepared("DELETE FROM \(table) WHERE \((columns.map { "\($0) = ?" } + counts.map { "\($0) = 0" }).joined(separator: " AND "))") { stmt in
                for key in lowered.inOrder(<) {
                    key.bind(to: stmt, hasLast: last != nil)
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
        let cutoff = DayKey.dayBounds(from: DayKey.daysAgo(Self.claudeMessageRetentionDays, from: now))
        var removed = 0, removedAny = false
        try write {
            for table in ["claude_message", "claude_advisor", "claude_event"] {
                try db.execute("DELETE FROM \(table) WHERE day < ? OR (day >= ? AND day < ?)") { stmt in
                    SQLiteDB.bindInt(stmt, 1, cutoff.first)
                    SQLiteDB.bindInt(stmt, 2, DayKey.irregularBase)
                    SQLiteDB.bindInt(stmt, 3, cutoff.firstIrregular)
                }
                if table == "claude_message" { removed = db.changes }
                removedAny = removedAny || db.changes > 0
            }
        }
        if removedAny {
            // Give the freed pages back. The file shrinks when the log is folded into it.
            try? db.exec("PRAGMA incremental_vacuum; PRAGMA wal_checkpoint(PASSIVE)")
        }
        return removed
    }

    /// Prunes at most once per day, so refreshes don't scan the table each time.
    private func pruneClaudeMessagesDaily(now: Date = Date()) throws {
        let today = DayKey.string(for: now)
        let last = try db.queryOne("SELECT value FROM meta WHERE key = 'claude_message_pruned'") {
            SQLiteDB.columnOptionalText($0, 0)
        } ?? nil
        guard last != today else { return }
        // Moved from version 1 while the database was too busy to be rebuilt.
        if try !HistorySchema.canShrink(db) { HistorySchema.compact(db) }
        try pruneClaudeMessages(now: now)
        try db.execute("INSERT OR REPLACE INTO meta (key, value) VALUES ('claude_message_pruned', ?)") {
            SQLiteDB.bindText($0, 1, today)
        }
    }

    // MARK: Queries

    /// Daily rows with `day >= since` (inclusive), optionally for one provider, sorted by day, provider
    /// and model.
    public func daily(since: String, provider: ProviderID? = nil) throws -> [DailyUsage] {
        try db.read {
            let models = try names.list(.model)
            var long: [RowOrder: [Int64: TokenCounts]] = [:]
            try readDaily(
                "SELECT day, provider, model, band, input, output, cache_write, cache_write_1h, cache_read FROM daily_long_context",
                since: since, provider: provider, models: models
            ) { stmt, order in long[order, default: [:]][SQLiteDB.columnInt(stmt, 3)] = Self.tokens(stmt, from: 4) }
            var rows: [(order: RowOrder, value: TokenCounts)] = []
            try readDaily(
                "SELECT day, provider, model, input, output, cache_write, cache_write_1h, cache_read FROM daily_usage",
                since: since, provider: provider, models: models
            ) { stmt, order in rows.append((order, Self.tokens(stmt, from: 3))) }
            let grokCosts = (provider == nil || provider == .grok) && rows.contains(where: { $0.order.provider == .grok })
                ? try grokReportedCosts(since: since)
                : [:]
            return Self.sorted(rows, since: since) { day, order, tokens in
                let model = models.names[order.model]
                let cost = order.provider == .grok ? grokCosts[GrokDay(day: day, model: model)] : nil
                return DailyUsage(
                    day: day, provider: order.provider, model: model, tokens: tokens, long: long[order] ?? [:],
                    reportedCost: cost?.known, hasUnpricedTokens: cost?.partial ?? false)
            }
        }
    }

    /// Activity counters with `day >= since`, optionally filtered by provider and/or key prefix, sorted
    /// by day, provider, model and key.
    public func stats(since: String, provider: ProviderID? = nil, keyPrefix: String? = nil) throws -> [DailyStat] {
        try db.read {
            let keys = try names.list(.statKey), prefix = (keyPrefix ?? "").utf8
            let wanted = keys.names.map { prefix.isEmpty || $0.utf8.starts(with: prefix) }
            guard wanted.contains(true) else { return [] }
            let models = try names.list(.model)
            var rows: [(order: RowOrder, value: Int64)] = []
            try readDaily(
                "SELECT day, provider, model, key, value FROM daily_stat", since: since, provider: provider, models: models
            ) { stmt, order in
                guard let key = keys.place(SQLiteDB.columnInt(stmt, 3)) else { throw Self.unnamed }
                if wanted[key] { rows.append((order.with(key: key), SQLiteDB.columnInt(stmt, 4))) }
            }
            return Self.sorted(rows, since: since) { day, order, value in
                DailyStat(day: day, provider: order.provider, model: models.names[order.model], key: keys.names[order.key], value: value)
            }
        }
    }

    private static var unnamed: ProviderError { .unexpected("A saved total has no name") }

    /// Where a row goes among the others: by day, then by its Provider's, model's and key's names as
    /// text sorts. Their places share one number, since comparing strings would be most of a query.
    private struct RowOrder: Hashable, Comparable {
        var day: Int64
        private var places: UInt64

        init(day: Int64, provider: ProviderID, model: Int) {
            let place: UInt64 = switch provider {
            case .antigravity: 0
            case .claude: 1
            case .codex: 2
            case .copilot: 3
            case .cursor: 4
            case .gemini: 5
            case .grok: 6
            }
            self.day = day
            places = place << 60 | UInt64(model) << 30
        }

        func with(key: Int) -> RowOrder {
            var order = self
            order.places |= UInt64(key)
            return order
        }

        /// Whether only the key differs.
        func isInGroup(of other: RowOrder) -> Bool {
            day == other.day && places >> 30 == other.places >> 30
        }

        var provider: ProviderID {
            switch places >> 60 {
            case 0: .antigravity
            case 1: .claude
            case 2: .codex
            case 3: .copilot
            case 4: .cursor
            case 5: .gemini
            default: .grok
            }
        }
        var model: Int { Int(places >> 30 & 0x3FFF_FFFF) }
        var key: Int { Int(places & 0x3FFF_FFFF) }

        static func < (a: RowOrder, b: RowOrder) -> Bool {
            a.day == b.day ? a.places < b.places : a.day < b.day
        }
    }

    /// Reads a daily table whose first columns are day, provider and model. Days that aren't in the
    /// Gregorian calendar all come along; `sorted` drops the ones before `since`.
    private func readDaily(
        _ select: String, since: String, provider: ProviderID?, models: StringTable.Listing,
        row: (OpaquePointer, RowOrder) throws -> Void
    ) throws {
        try db.query(select + (provider == nil ? " WHERE day >= ?" : " WHERE day >= ? AND provider = ?"), bind: { stmt in
            SQLiteDB.bindInt(stmt, 1, DayKey.firstDay(notBefore: since))
            if let provider { SQLiteDB.bindInt(stmt, 2, provider.code) }
        }) { stmt in
            guard let provider = ProviderID(code: SQLiteDB.columnInt(stmt, 1)) else { return }
            guard let model = models.place(SQLiteDB.columnInt(stmt, 2)) else { throw Self.unnamed }
            try row(stmt, RowOrder(day: SQLiteDB.columnInt(stmt, 0), provider: provider, model: model))
        }
    }

    /// Rows come grouped by day, Provider and model, with each group's keys mostly in order. So it's the
    /// groups that get sorted, which are far fewer.
    private static func sorted<Value, Row>(
        _ rows: [(order: RowOrder, value: Value)], since: String, _ make: (_ day: String, RowOrder, Value) -> Row
    ) -> [Row] {
        var rows = rows
        var groups: [Range<Int>] = []
        rows.withUnsafeMutableBufferPointer { all in
            var start = 0
            while start < all.count {
                var end = start + 1, isSorted = true
                while end < all.count, all[end].order.isInGroup(of: all[start].order) {
                    if all[end].order < all[end - 1].order { isSorted = false }
                    end += 1
                }
                if !isSorted {
                    var group = UnsafeMutableBufferPointer(rebasing: all[start..<end])
                    group.sort { $0.order < $1.order }
                }
                groups.append(start..<end)
                start = end
            }
        }
        if let last = rows.last, last.order.day >= DayKey.irregularBase {
            // Those days' numbers don't say where they belong, but their text does.
            let text = { (group: Range<Int>) in DayKey.string(fromDayNumber: rows[group.lowerBound].order.day) }
            groups.removeAll { text($0).utf8.lexicographicallyPrecedes(since.utf8) }
            groups.sort { a, b in
                let x = rows[a.lowerBound].order, y = rows[b.lowerBound].order
                return x.day == y.day ? x < y : text(a) < text(b)
            }
        } else {
            groups.sort { rows[$0.lowerBound].order < rows[$1.lowerBound].order }
        }

        var result: [Row] = [], lastDay: Int64?, day = ""
        result.reserveCapacity(rows.count)
        for group in groups {
            for (order, value) in rows[group] {
                if order.day != lastDay {
                    day = DayKey.string(fromDayNumber: order.day)
                    lastDay = order.day
                }
                result.append(make(day, order, value))
            }
        }
        return result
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
        var number: Int64 = 0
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
        let moment = moment(for: date, calendar: calendar)
        return (moment.day, moment.hour)
    }

    /// The local day a time falls on, as text and as a day number, and its hour.
    static func moment(for date: Date, calendar: Calendar = .current) -> (day: String, number: Int64, hour: Int) {
        let t = date.timeIntervalSince1970
        guard t.isFinite, abs(t) < 1e15 else {
            let c = calendar.dateComponents([.year, .month, .day, .hour], from: date)
            return (format(year: c.year!, month: c.month!, day: c.day!), dayNumber(year: c.year!, month: c.month!, day: c.day!), c.hour!)
        }
        let bucket = Int(floor(t / 3600.0)) & 63
        let tz = calendar.timeZone
        let tzID = tz.identifier
        let calID = calendar.identifier
        if let hit = cache.withLock({ state -> (String, Int64, Int)? in
            let e = state.slots[bucket]
            if t >= e.start && t < e.end && e.calendarIdentifier == calID && e.timeZoneIdentifier == tzID && e.timeZone == tz {
                return (e.day, e.number, e.hour)
            }
            return nil
        }) {
            return hit
        }

        let c = calendar.dateComponents([.year, .month, .day, .hour], from: date)
        let day = format(year: c.year!, month: c.month!, day: c.day!)
        let number = dayNumber(year: c.year!, month: c.month!, day: c.day!)
        let hour = c.hour!
        if let interval = calendar.dateInterval(of: .hour, for: date) {
            let start = interval.start.timeIntervalSince1970
            let end = interval.end.timeIntervalSince1970
            if t >= start && t < end {
                cache.withLock { state in
                    state.slots[bucket] = HourCacheEntry(
                        start: start, end: end, timeZone: tz, timeZoneIdentifier: tzID,
                        calendarIdentifier: calID, day: day, number: number, hour: hour)
                }
            }
        }
        return (day, number, hour)
    }

    // MARK: Day numbers

    /// Days are saved as days since 1970-01-01. The keys come from the user's own calendar, though,
    /// and one such as the Buddhist or Islamic has dates the Gregorian doesn't, like 2571-02-29. Those
    /// are saved as this plus their digits, which no real day number reaches.
    static let irregularBase: Int64 = 1 << 40

    static func dayNumber(for date: Date, calendar: Calendar = .current) -> Int64 {
        moment(for: date, calendar: calendar).number
    }

    /// nil if `string` isn't a key this makes. Otherwise `string(fromDayNumber:)` gives it back.
    static func dayNumber(for string: String) -> Int64? {
        var string = string
        return string.withUTF8 { text in
            let count = text.count
            // A year is four digits, or more without leading zeros.
            guard (10...14).contains(count), count == 10 || text[0] != 0x30, text[count - 6] == 0x2D, text[count - 3] == 0x2D else { return nil }
            func number(_ range: Range<Int>) -> Int? {
                var value = 0
                for i in range {
                    guard text[i] >= 0x30, text[i] <= 0x39 else { return nil }
                    value = value * 10 + Int(text[i] - 0x30)
                }
                return value
            }
            guard let year = number(0..<count - 6), let month = number(count - 5..<count - 3), let day = number(count - 2..<count) else { return nil }
            return dayNumber(year: year, month: month, day: day)
        }
    }

    static func string(fromDayNumber number: Int64) -> String {
        if number >= irregularBase {
            let digits = Int(number - irregularBase)
            return format(year: digits / 10_000, month: digits / 100 % 100, day: digits % 100)
        }
        // Howard Hinnant's civil_from_days: years run from March, in 400-year eras.
        let z = number + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shifted = (5 * dayOfYear + 2) / 153
        let month = shifted < 10 ? shifted + 3 : shifted - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return format(year: Int(year), month: Int(month), day: Int(dayOfYear - (153 * shifted + 2) / 5 + 1))
    }

    private static func dayNumber(year: Int, month: Int, day: Int) -> Int64 {
        let isLeap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let length = month == 2 ? (isLeap ? 29 : 28) : [4, 6, 9, 11].contains(month) ? 30 : 31
        guard (0...9999).contains(year), (1...12).contains(month), (1...length).contains(day) else {
            return irregularBase + Int64(year) * 10_000 + Int64(month) * 100 + Int64(day)
        }
        // days_from_civil
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return Int64(era * 146_097 + dayOfEra - 719_468)
    }

    /// The first regular day whose key sorts at or after `since`, which can be any text: "0000" is
    /// every day. One past the year 9999 if there is none.
    static func firstDay(notBefore since: String) -> Int64 {
        if let exact = dayNumber(for: since), exact < irregularBase { return exact }
        var low = dayNumber(year: 0, month: 1, day: 1), high = dayNumber(year: 9999, month: 12, day: 31) + 1
        while low < high {
            let middle = low + (high - low) / 2
            if string(fromDayNumber: middle).utf8.lexicographicallyPrecedes(since.utf8) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// Where days from `key` on start among the regular and the irregular day numbers.
    static func dayBounds(from key: String) -> (first: Int64, firstIrregular: Int64) {
        let digits = key.utf8.reduce(Int64(0)) { $1 == 0x2D ? $0 : $0 &* 10 &+ Int64($1) &- 0x30 }
        return (firstDay(notBefore: key), irregularBase + digits)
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
    /// Each import makes its own and reads one file at a time, so it's never used from two places.
    final class Buffer: @unchecked Sendable {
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
