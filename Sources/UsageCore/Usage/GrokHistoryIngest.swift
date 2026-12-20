import Foundation

private typealias GrokSpend = GrokHistory.Spend

extension UsageStore {
    /// Grok keeps keys and the token and cost contributions needed to deduplicate copied turns and
    /// folded subagents. Prompts and responses stay out of the database.
    ///
    /// `grok_record` is one model's share of a turn, net of the subagents folded into it, under the
    /// local day and hour it finished. `grok_key` names it by prompt, finish time and model, with the
    /// gross usage when a child was taken out of it. `grok_child` links a subagent to the parent turn
    /// that included its usage.
    static let grokHistorySchema = """
    CREATE TABLE IF NOT EXISTS grok_cursor (
        path TEXT PRIMARY KEY, inode INTEGER NOT NULL, size INTEGER NOT NULL,
        mtime INTEGER NOT NULL, offset INTEGER NOT NULL
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS grok_record (
        id INTEGER PRIMARY KEY, day TEXT NOT NULL, hour INTEGER NOT NULL, model TEXT NOT NULL,
        input INTEGER NOT NULL, output INTEGER NOT NULL, cache_write INTEGER NOT NULL, cache_read INTEGER NOT NULL,
        cost_ticks INTEGER
    );
    CREATE INDEX IF NOT EXISTS grok_record_daily ON grok_record (day, model);
    CREATE TABLE IF NOT EXISTS grok_key (
        key TEXT PRIMARY KEY, record INTEGER NOT NULL, turn TEXT NOT NULL, session TEXT NOT NULL,
        millis INTEGER NOT NULL, gross TEXT
    ) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS grok_key_session ON grok_key (session, millis);
    CREATE INDEX IF NOT EXISTS grok_key_turn ON grok_key (turn);
    CREATE TABLE IF NOT EXISTS grok_child (
        path TEXT NOT NULL, child TEXT NOT NULL, prompt TEXT NOT NULL, finished INTEGER NOT NULL,
        turn TEXT,
        PRIMARY KEY (path, child)
    ) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS grok_child_turn ON grok_child (turn);
    CREATE INDEX IF NOT EXISTS grok_child_session ON grok_child (child);

    """

    /// A day and model of Grok's history, for its reported costs.
    struct GrokDay: Hashable, Sendable {
        let day: String
        let model: String
    }

    private struct GrokCursor {
        var stamp: FileStamp
        var offset: Int64
    }

    /// The usage already counted in a turn's folded children, by model, before their own deductions.
    private struct GrokDeductions {
        var folded: Bool
        var models: [String: GrokSpend]
    }

    /// Reads only what each changed session log appended. With `only`, just those paths are checked,
    /// as the log watcher names them. Returns at once, touching nothing, when `roots` is empty.
    @discardableResult
    public func ingestGrok(
        roots: [URL] = UsageStore.grokRoots, only: Set<String>? = nil,
        progress: (@Sendable (IngestProgress) -> Void)? = nil
    ) throws -> IngestResult {
        var result = IngestResult(filesScanned: 0, bytesRead: 0, recordsAdded: 0)
        guard !roots.isEmpty else { return result }

        var changed: [(path: String, session: String, stamp: FileStamp)] = []
        if let only {
            for path in only {
                guard let session = roots.lazy.compactMap({ GrokHistory.session(of: path, under: $0) }).first,
                      let stamp = Self.stamp(path), try grokCursor(path)?.stamp != stamp
                else { continue }
                changed.append((path, session, stamp))
            }
        } else {
            var known: [String: FileStamp] = [:]
            try db.query("SELECT path, inode, size, mtime FROM grok_cursor") { stmt in
                known[SQLiteDB.columnText(stmt, 0)] = FileStamp(
                    inode: SQLiteDB.columnInt(stmt, 1), size: SQLiteDB.columnInt(stmt, 2), mtime: SQLiteDB.columnInt(stmt, 3))
            }
            for root in roots {
                try Self.walkJSONL(root.path) { path, stamp in
                    guard let session = GrokHistory.session(of: path, under: root), known[path] != stamp else { return }
                    changed.append((path, session, stamp))
                }
            }
        }
        guard !changed.isEmpty else { return result }
        // Oldest first, so a parent is usually read before the forks and children that follow it.
        changed = changed.inOrder { ($0.stamp.mtime, $0.path) < ($1.stamp.mtime, $1.path) }

        for (index, file) in changed.enumerated() {
            do {
                // One file a transaction: its records, links and daily totals land together or not at all.
                let read = try write { () throws -> (bytes: Int64, records: Int)? in
                    var tokens = TokenBatch()
                    var stats = StatBatch()
                    let read = try ingestGrokFile(file.path, session: file.session, tokens: &tokens, stats: &stats)
                    try flush(tokens)
                    try write(stats)
                    return read
                }
                if let read {
                    result.filesScanned += 1
                    result.bytesRead += read.bytes
                    result.recordsAdded += read.records
                }
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
                // A session removed after it was found is gone; the totals already saved stay.
            }
            progress?(IngestProgress(filesDone: index + 1, filesTotal: changed.count))
        }
        return result
    }

    private func ingestGrokFile(
        _ path: String, session folder: String, tokens: inout TokenBatch, stats: inout StatBatch
    ) throws -> (bytes: Int64, records: Int)? {
        // Checked again under the write lock, in case another import advanced this cursor.
        let cursor = try grokCursor(path)
        guard let stamp = Self.stamp(path), cursor?.stamp != stamp else { return nil }
        let offset = cursor.flatMap {
            $0.stamp.inode == stamp.inode && stamp.size > $0.stamp.size ? $0.offset : nil
        } ?? 0
        var added = 0
        var changedSessions = Set<String>()
        let pathValue = SQLiteDB.Value.text(path)
        if offset == 0 { try db.run("DELETE FROM grok_child WHERE path = ? AND turn IS NULL", [pathValue]) }
        let end = try JSONLReader.forEachLine(url: URL(fileURLWithPath: path), from: offset, until: stamp.size) { line in
            switch GrokHistory.event(line) {
            case let .spawned(child, prompt):
                try db.run(
                    "INSERT OR IGNORE INTO grok_child (path, child, prompt, finished) VALUES (?, ?, ?, 0)",
                    [pathValue, .text(child), .text(prompt)])
            case let .finished(child, millis):
                // 0 is pending, 1 means finished without its own timestamp.
                try db.run(
                    "UPDATE grok_child SET finished = ? WHERE path = ? AND child = ? AND turn IS NULL",
                    [.int(millis ?? 1), pathValue, .text(child)])
            case let .turn(turn):
                let prompt: [SQLiteDB.Value] = [pathValue, .text(turn.prompt)]
                if let millis = turn.millis, !turn.models.isEmpty {
                    let key = "grok:\(turn.prompt):\(millis)"
                    // A child that finished before this turn completed is folded into it.
                    try db.run("""
                    UPDATE grok_child SET turn = ?, finished = CASE WHEN finished = 1 THEN ? ELSE finished END
                    WHERE path = ? AND prompt = ? AND finished > 0 AND turn IS NULL
                    """, [.text(key), .int(millis)] + prompt)
                    let session = turn.origin ?? folder
                    let (day, hour) = DayKey.dayAndHour(for: Date(timeIntervalSince1970: Double(millis) / 1000))
                    let deductions = try grokDeductions(turn: key)
                    for (model, spend) in turn.models.inOrder({ $0.key < $1.key }) {
                        if try countGrok(
                            turn: key, session: session, millis: millis, day: day, hour: hour, model: model,
                            spend: spend, deductions: deductions, tokens: &tokens, stats: &stats)
                        {
                            added += 1
                            changedSessions.insert(session)
                        }
                    }
                }
                // A finish after this turn must not be put down to a later reuse of its prompt id.
                try db.run("DELETE FROM grok_child WHERE path = ? AND prompt = ? AND turn IS NULL", prompt)
            case nil:
                break
            }
        }
        for session in changedSessions.inOrder(<) {
            try reconcileGrokParents(of: session, tokens: &tokens, stats: &stats)
        }
        try db.run(
            "INSERT OR REPLACE INTO grok_cursor (path, inode, size, mtime, offset) VALUES (?, ?, ?, ?, ?)",
            [pathValue, .int(stamp.inode), .int(stamp.size), .int(stamp.mtime), .int(end)])
        return (end - offset, added)
    }

    private func grokCursor(_ path: String) throws -> GrokCursor? {
        guard let row = try db.run("SELECT inode, size, mtime, offset FROM grok_cursor WHERE path = ?", [.text(path)]).first
        else { return nil }
        return GrokCursor(stamp: FileStamp(inode: row[0].int, size: row[1].int, mtime: row[2].int), offset: row[3].int)
    }

    /// The records already counted in a turn's folded child sessions, before their own deductions.
    /// The same link can be in several copies of a parent log.
    private func grokDeductions(turn: String) throws -> GrokDeductions {
        var totals: [String: GrokSpend] = [:]
        let records = try db.run("""
        SELECT r.model, r.input, r.output, r.cache_write, r.cache_read, r.cost_ticks, k.gross
        FROM (SELECT child, max(finished) AS finished FROM grok_child WHERE turn = ? GROUP BY child) AS link
        LEFT JOIN grok_key AS k ON k.session = link.child AND k.millis <= link.finished
        LEFT JOIN grok_record AS r ON r.id = k.record
        """, [.text(turn)])
        for row in records {
            guard let model = row[0].text else { continue }
            let spend = Self.grokGross(row[6]) ?? GrokSpend(grokRow: row[1...5])
            if var existing = totals[model] {
                existing.tokens += spend.tokens
                // Keep known child ticks even if another child turn was unpriced, so subtracting never double-counts.
                if let more = spend.ticks { existing.ticks = (existing.ticks ?? 0) + more }
                totals[model] = existing
            } else {
                totals[model] = spend
            }
        }
        return GrokDeductions(folded: !records.isEmpty, models: totals)
    }

    /// If a child is read after its parent, revises the parent in the same transaction that counts the
    /// child. That covers either order, and a child log restored from a backup.
    private func reconcileGrokParents(of child: String, tokens: inout TokenBatch, stats: inout StatBatch) throws {
        let turns = try db.run("SELECT DISTINCT turn FROM grok_child WHERE child = ? AND turn IS NOT NULL", [.text(child)])
        for row in turns {
            guard let turn = row[0].text else { continue }
            let deductions = try grokDeductions(turn: turn).models
            let records = try db.run("""
            SELECT r.id, r.day, r.hour, r.model, r.input, r.output, r.cache_write, r.cache_read, r.cost_ticks, k.gross
            FROM grok_key AS k JOIN grok_record AS r ON r.id = k.record WHERE k.turn = ?
            """, [.text(turn)])
            for record in records {
                guard let day = record[1].text, let model = record[3].text, let gross = Self.grokGross(record[9]) else { continue }
                try updateGrok(
                    record[0], day: day, hour: Int(record[2].int), model: model,
                    old: GrokSpend(grokRow: record[4...8]), new: gross.subtracting(deductions[model]),
                    tokens: &tokens, stats: &stats)
            }
        }
    }

    /// Counts one model's share of a turn, or revises the count of a copy already seen. A fork keeps
    /// the prompt and finish time, though its session changes, so its copies count once.
    private func countGrok(
        turn: String, session: String, millis: Int64, day: String, hour: Int, model: String, spend: GrokSpend,
        deductions: GrokDeductions, tokens: inout TokenBatch, stats: inout StatBatch
    ) throws -> Bool {
        let key = SQLiteDB.Value.text(turn + ":" + model)
        let saved = try db.run("""
        SELECT r.id, r.day, r.hour, r.input, r.output, r.cache_write, r.cache_read, r.cost_ticks, k.gross
        FROM grok_key AS k JOIN grok_record AS r ON r.id = k.record WHERE k.key = ?
        """, [key]).first
        if let row = saved {
            let previous = GrokSpend(grokRow: row[3...7])
            let previousGross = Self.grokGross(row[8]) ?? previous
            let gross = previousGross.merging(spend)
            let net = gross.subtracting(deductions.models[model])
            let grossChanged = deductions.folded && (row[8].text == nil || gross != previousGross)
            guard grossChanged || net != previous else { return false }
            if grossChanged {
                try db.run("UPDATE grok_key SET gross = ? WHERE key = ?", [Self.grokGrossValue(gross), key])
            }
            try updateGrok(
                row[0], day: row[1].text ?? day, hour: Int(row[2].int), model: model, old: previous, new: net,
                tokens: &tokens, stats: &stats)
        } else {
            let net = spend.subtracting(deductions.models[model])
            try db.run(
                "INSERT INTO grok_record (day, hour, model, input, output, cache_write, cache_read, cost_ticks) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                [.text(day), .int(Int64(hour)), .text(model)] + net.grokBindings)
            try db.run(
                "INSERT INTO grok_key (key, record, turn, session, millis, gross) VALUES (?, last_insert_rowid(), ?, ?, ?, ?)",
                [key, .text(turn), .text(session), .int(millis), Self.grokGrossValue(deductions.folded ? spend : nil)])
            if !net.tokens.isZero {
                tokens.addTokens(day: day, provider: .grok, model: model, net.tokens)
                stats.add(day: day, provider: .grok, model: model, key: StatKey.hourTokens(hour), value: net.tokens.total)
            }
        }
        return true
    }

    /// Moves a record's daily, long-context and hourly totals from `old` to `new`, on the day and hour
    /// it was first counted.
    private func updateGrok(
        _ id: SQLiteDB.Value, day: String, hour: Int, model: String, old: GrokSpend, new: GrokSpend,
        tokens: inout TokenBatch, stats: inout StatBatch
    ) throws {
        guard old != new else { return }
        if old.tokens != new.tokens {
            tokens.addDaily(day: day, provider: .grok, model: model, -old.tokens)
            tokens.addDaily(day: day, provider: .grok, model: model, new.tokens)
            if let band = ContextBand.of(old.tokens) {
                tokens.addLong(day: day, provider: .grok, model: model, band: band, -old.tokens)
            }
            if let band = ContextBand.of(new.tokens) {
                tokens.addLong(day: day, provider: .grok, model: model, band: band, new.tokens)
            }
            stats.add(
                day: day, provider: .grok, model: model, key: StatKey.hourTokens(hour),
                value: new.tokens.total - old.tokens.total)
        }
        try db.run(
            "UPDATE grok_record SET input = ?, output = ?, cache_write = ?, cache_read = ?, cost_ticks = ? WHERE id = ?",
            new.grokBindings + [id])
    }

    static func grokGross(_ value: SQLiteDB.Value) -> GrokHistory.Spend? {
        guard let text = value.text,
              let root = JSON.object(Data(text.utf8)),
              let t = JSON.dict(root["tokens"]),
              let input = JSON.int64(t["input"]), let output = JSON.int64(t["output"]),
              let cacheWrite = JSON.int64(t["cacheWrite"]), let cacheRead = JSON.int64(t["cacheRead"])
        else { return nil }
        let cacheWrite1h = JSON.int64(t["cacheWrite1h"]) ?? 0
        let ticks = JSON.int64(root["ticks"])
        return GrokSpend(
            tokens: TokenCounts(
                input: input, output: output, cacheWrite: cacheWrite, cacheWrite1h: cacheWrite1h, cacheRead: cacheRead),
            ticks: ticks)
    }

    static func grokGrossValue(_ spend: GrokHistory.Spend?) -> SQLiteDB.Value {
        guard let spend else { return .null }
        let t = spend.tokens
        let ticks = spend.ticks.map { ",\"ticks\":\($0)" } ?? ""
        return .text(
            "{\"tokens\":{\"input\":\(t.input),\"output\":\(t.output),\"cacheWrite\":\(t.cacheWrite),\"cacheWrite1h\":\(t.cacheWrite1h),\"cacheRead\":\(t.cacheRead)}\(ticks)}")
    }

    /// Grok's own costs by day and model from `since` on, in USD. `known` is nil when no turn reported
    /// one, and `partial` says some turns with tokens reported none.
    func grokReportedCosts(since: String) throws -> [GrokDay: (known: Double?, partial: Bool)] {
        let rows = try db.run("""
        SELECT day, model, sum(cost_ticks), count(cost_ticks) < count(*)
        FROM grok_record WHERE day >= ? AND (input > 0 OR output > 0 OR cache_write > 0 OR cache_read > 0)
        GROUP BY day, model
        """, [.text(since)])
        var costs: [GrokDay: (known: Double?, partial: Bool)] = [:]
        for row in rows {
            guard let day = row[0].text, let model = row[1].text else { continue }
            let known = row[2].optionalInt.map { Double($0) / GrokHistory.ticksPerDollar }
            costs[GrokDay(day: day, model: model)] = (known, row[3].int != 0)
        }
        return costs
    }
}

private extension GrokHistory.Spend {
    /// input, output, cache_write, cache_read and cost_ticks, in that order.
    init(grokRow values: ArraySlice<SQLiteDB.Value>) {
        let i = values.startIndex
        self.init(
            tokens: TokenCounts(
                input: values[i].int, output: values[i + 1].int,
                cacheWrite: values[i + 2].int, cacheRead: values[i + 3].int),
            ticks: values[i + 4].optionalInt)
    }

    var grokBindings: [SQLiteDB.Value] {
        [.int(tokens.input), .int(tokens.output), .int(tokens.cacheWrite), .int(tokens.cacheRead), ticks.map(SQLiteDB.Value.int) ?? .null]
    }
}
