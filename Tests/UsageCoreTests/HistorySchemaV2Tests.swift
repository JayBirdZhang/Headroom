import Foundation
import Testing
@testable import UsageCore

// MARK: - Helpers

private func withTempDir<T>(_ body: (URL) async throws -> T) async throws -> T {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-v2-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    return try await body(dir)
}

private func assistant(
    _ id: String, at ts: String = "2026-10-15T10:00:00.000Z", model: String = "claude-sonnet-5-5",
    input: Int = 100, output: Int = 50, read: Int = 0, advisors: [(model: String, output: Int)] = [], tools: [(String, String)] = []
) -> String {
    let calls = tools.map { #"{"type":"tool_use","id":"\#($0.0)","name":"\#($0.1)","input":{}}"# }.joined(separator: ",")
    let iterations = advisors.map { #"{"type":"advisor_message","model":"\#($0.model)","input_tokens":10,"output_tokens":\#($0.output)}"# }.joined(separator: ",")
    return #"{"type":"assistant","timestamp":"\#(ts)","message":{"id":"\#(id)","model":"\#(model)","content":[\#(calls)],"usage":{"input_tokens":\#(input),"output_tokens":\#(output),"cache_read_input_tokens":\#(read),"iterations":[\#(iterations)]}}}"# + "\n"
}

private func write(_ text: String, to url: URL, modified: Double) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_000 + modified)], ofItemAtPath: url.path)
}

private func pragma(_ name: String, _ db: SQLiteDB) throws -> Int64 {
    try #require(try db.queryOne("PRAGMA \(name)") { SQLiteDB.columnInt($0, 0) })
}

private func count(_ table: String, _ db: SQLiteDB) throws -> Int64 {
    try #require(try db.queryOne("SELECT count(*) FROM \(table)") { SQLiteDB.columnInt($0, 0) })
}

private let letters = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

/// 24 base62 characters, the same for the same `seed`.
private func base62(_ seed: Int) -> String {
    var state = UInt64(bitPattern: Int64(seed)) &* 0x9E37_79B9_7F4A_7C15 | 1
    return "01" + String((0..<22).map { _ in
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return letters[Int(state % 62)]
    })
}

private func uuid(_ seed: Int) -> String {
    let hex = base62(seed).utf8.map { String(format: "%02x", $0) }.joined()
    let d = Array(hex.prefix(32))
    return [d[0..<8], d[8..<12], d[12..<16], d[16..<20], d[20..<32]].map { String($0) }.joined(separator: "-")
}

// MARK: - 1. Ids

@Test func compactIDsComeBackExactlyAndTakeTheSpaceTheyShould() throws {
    let id = "01ABCxyz0189ZZaaMNbvQW7k", lower = "0f8fad5b-d9cb-469f-a165-70867728950e"
    #expect(id.utf8.count == 24)
    let packed: [(String, tag: UInt8, bytes: Int)] = [
        ("msg_" + id, 1, 19), ("toolu_" + id, 2, 19), ("p:" + lower, 3, 17), ("c:" + lower, 4, 17), ("e:toolu_" + id, 5, 19), (lower, 6, 17),
        // Both ends of each range.
        ("msg_" + String(repeating: "0", count: 24), 1, 19), ("msg_" + String(repeating: "z", count: 24), 1, 19),
        ("00000000-0000-0000-0000-000000000000", 6, 17), ("ffffffff-ffff-ffff-ffff-ffffffffffff", 6, 17),
    ]
    for (string, tag, bytes) in packed {
        let compact = CompactID(string)
        #expect(compact.string == string)
        #expect(compact.bytes.first == tag && compact.bytes.count == bytes, "\(string)")
    }
    let short = String(id.dropLast()), upper = lower.uppercased()
    let raw: [String] = [
        "", "m", "msg_", "msg_\(id)x", "msg_\(short)", "msg_\(short)-", "MSG_\(id)", "toolu_\(short)", "e:\(lower)", "p:\(id)",
        upper, "p:\(upper)", lower.replacingOccurrences(of: "-", with: "0"), "c:\(lower.dropLast())g",
        "ünï-é-e\u{301}-🦊", String(repeating: "é", count: 14), "a\0b", String(repeating: "x", count: 300),
    ]
    for string in raw {
        let compact = CompactID(string)
        #expect(compact.string.map { Array($0.utf8) } == Array(string.utf8))
        #expect(compact.bytes == [0] + Array(string.utf8), "\(string)")
    }
    // Inside a blob, each has to say where it ends.
    var joined: [UInt8] = []
    let all = packed.map(\.0) + raw
    for string in all { CompactID.append(string, to: &joined) }
    joined.withUnsafeBytes { buffer in
        var reader = ByteReader(buffer)
        for string in all { #expect(CompactID.read(from: &reader).map { Array($0.utf8) } == Array(string.utf8)) }
        #expect(reader.isAtEnd)
    }
    for seed in 0..<2000 {
        for string in ["msg_" + base62(seed), "toolu_" + base62(seed), "e:toolu_" + base62(seed), uuid(seed), "p:" + uuid(seed)] {
            #expect(CompactID(string).string == string && CompactID(string).bytes[0] != 0)
        }
    }
    // Packed ids sort as their strings do.
    let ids = (0..<500).map { "msg_" + base62($0) }
    #expect(ids.sorted() == ids.map { CompactID($0) }.sorted().map { $0.string! })
    #expect(CompactID("ab") < CompactID("abc") && !(CompactID("abc") < CompactID("ab")))
    // Bytes no id makes are refused, not misread.
    for bad in [[], [9, 1], [1, 2, 3], [1] + [UInt8](repeating: 0xFF, count: 18), [6] + [UInt8](repeating: 0, count: 17)] as [[UInt8]] {
        #expect(bad.withUnsafeBytes { CompactID(stored: $0) }.string == nil)
    }
}

// MARK: - 2. Blobs

private final class Names {
    private(set) var all: [String] = []
    func id(_ name: String) -> Int64 {
        if let known = all.firstIndex(of: name) { return Int64(known + 1) }
        all.append(name)
        return Int64(all.count)
    }
    func name(_ id: Int64) -> String? { all.indices.contains(Int(id) - 1) ? all[Int(id) - 1] : nil }
}

@Test func messageDataRoundTripsEveryField() throws {
    let names = Names()
    let day: Int64 = 20_741, noon = day * 86_400_000 + 43_200_000
    func tools(_ n: Int) -> [String: String] { Dictionary(uniqueKeysWithValues: (0..<n).map { ("toolu_" + base62($0), ["Read", "Edit", "MCP"][$0 % 3]) }) }
    var samples: [MessageStats?] = [
        nil,
        MessageStats(t: [:], s: noon, e: noon, r: nil, p: nil, h: nil),
        MessageStats(t: tools(1), s: noon, e: noon + 4000, r: noon - 2500, p: noon - 9000, h: 12),
        // Times that run backwards, or belong to another day.
        MessageStats(t: [:], s: noon, e: noon - 5, r: noon + 7, p: noon + 90_000_000, h: 23),
        MessageStats(t: ["": "", "a \"q\" \\ \u{0}": "Wéird 🦊", uuid(3): "x"], s: 0, e: 0, r: 0, p: nil, h: 0),
        MessageStats(t: [:], s: .min, e: .max, r: .max, p: .min, h: .max),
        MessageStats(t: [:], s: .max, e: .min, r: nil, p: 0, h: .min),
    ]
    // The count has four bits before it needs a byte of its own.
    samples += [14, 15, 16, 200].map { MessageStats(t: tools($0), s: noon, e: noon, r: nil, p: noon, h: nil) }
    let counts = [
        TokenCounts(), TokenCounts(input: 1), TokenCounts(cacheWrite1h: 300), TokenCounts(input: 127, output: 128, cacheWrite: 16_383, cacheWrite1h: 16_384, cacheRead: 2_000_000),
        TokenCounts(input: .max, output: .max, cacheRead: .max), TokenCounts(input: -1, output: .min),
    ]
    for stats in samples {
        for tokens in counts {
            for day in [day, 0, -700_000, DayKey.irregularBase + 25_710_229] {
                let data = MessageData.encode(day: day, model: names.id("claude-opus-5-5"), tokens: tokens, stats: stats, toolID: names.id)
                let back = try #require(data.withUnsafeBytes { MessageData.decode($0, day: day, toolName: names.name) })
                #expect(names.name(back.model) == "claude-opus-5-5")
                #expect(back.tokens == tokens && back.stats == stats)
                for length in 0..<min(data.count, 40) {
                    #expect(data[..<length].withUnsafeBytes { MessageData.decode($0, day: day, toolName: names.name) } == nil)
                }
            }
        }
    }
    let usual = MessageData.encode(
        day: day, model: 1, tokens: TokenCounts(input: 12, output: 800, cacheWrite: 2_000, cacheRead: 90_000), stats: samples[2], toolID: names.id)
    #expect(usual.count <= 48, "\(usual.count)")
}

@Test func sessionsRoundTripAsCompactBytesAndStillReadJSON() throws {
    let names = Names()
    let time = Date(timeIntervalSince1970: 1_790_000_000.123)
    var full = ClaudeLogParser.Session(subagentFile: true)
    full.lastUser = time
    full.lastUserWasPrompt = true
    full.lastAssistant = time.addingTimeInterval(0.1)
    full.current = "msg_" + base62(1)
    full.currentRequest = time.addingTimeInterval(-1e-7)
    full.currentStepStart = Date(timeIntervalSinceReferenceDate: -0.1)
    full.model = "claude-opus-5-5"
    full.unanswered = .init(id: uuid(1), at: time)
    full.pendingEdits = ["toolu_" + base62(2): "claude-opus-5-5", "odd \"é\"": "", "": "other"]
    var empty = ClaudeLogParser.Session()
    empty.pendingEdits = [:]
    empty.current = ""
    var usual = ClaudeLogParser.Session()
    usual.lastUser = time
    usual.lastAssistant = time
    usual.current = full.current
    usual.model = full.model
    for session in [ClaudeLogParser.Session(), ClaudeLogParser.Session(subagentFile: true), full, empty, usual] {
        let data = session.encodeCompact(modelID: names.id)
        #expect(data.first != UInt8(ascii: "{"))
        #expect(data.withUnsafeBytes { ClaudeLogParser.Session.decode($0, modelName: names.name) } == session)
        #expect(Array(session.encodeJSON().utf8).withUnsafeBytes { ClaudeLogParser.Session.decode($0, modelName: names.name) } == session)
        for length in 0..<data.count {
            #expect(data[..<length].withUnsafeBytes { ClaudeLogParser.Session.decode($0, modelName: names.name) } == nil)
        }
    }
    #expect(usual.encodeCompact(modelID: names.id).count <= 45)
}

// MARK: - 3. Days

@Test func dayNumbersMatchTheCalendar() throws {
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = try #require(TimeZone(identifier: "UTC"))
    #expect(DayKey.dayNumber(for: "1970-01-01") == 0)
    #expect(DayKey.string(fromDayNumber: 0) == "1970-01-01" && DayKey.string(fromDayNumber: -1) == "1969-12-31")
    let first = try #require(DayKey.dayNumber(for: "2000-01-01")), last = try #require(DayKey.dayNumber(for: "2035-12-31"))
    #expect(last - first == 13_148)
    for number in first...last {
        let c = utc.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(number) * 86_400))
        let text = String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
        #expect(DayKey.string(fromDayNumber: number) == text)
        #expect(DayKey.dayNumber(for: text) == number)
    }
    for (text, next) in [("1900-02-28", "1900-03-01"), ("2000-02-28", "2000-02-29"), ("2100-02-28", "2100-03-01"), ("0000-02-28", "0000-02-29"), ("9999-12-30", "9999-12-31")] {
        #expect(try #require(DayKey.dayNumber(for: text)) + 1 == DayKey.dayNumber(for: next))
    }
    // A number and its text always name the same local day, clock changes included.
    for zone in ["America/Los_Angeles", "Europe/London", "Australia/Lord_Howe", "America/St_Johns", "Pacific/Apia", "Asia/Shanghai"] {
        for id in [Calendar.Identifier.gregorian, .buddhist, .islamicUmmAlQura, .hebrew, .japanese] {
            var calendar = Calendar(identifier: id)
            calendar.timeZone = try #require(TimeZone(identifier: zone))
            for step in 0..<1500 {
                let date = Date(timeIntervalSince1970: 1_290_000_000 + Double(step) * 331_777)
                let text = DayKey.string(for: date, calendar: calendar), number = DayKey.dayNumber(for: date, calendar: calendar)
                #expect(DayKey.dayNumber(for: text) == number)
                #expect(DayKey.string(fromDayNumber: number) == text)
            }
        }
    }
}

@Test func daysOnlyOtherCalendarsHaveAreKeptAndUnreadableOnesRefused() throws {
    for text in ["2571-02-29", "1448-02-30", "5787-13-01", "0010-02-29", "10000-01-01"] {
        let number = try #require(DayKey.dayNumber(for: text))
        #expect(number >= DayKey.irregularBase && DayKey.string(fromDayNumber: number) == text)
    }
    for text in ["", "2026", "2026-1-01", "2026-01-1", "2026/01/01", "2026-01-01 ", "02026-01-01", "-026-01-01", "２026-01-01"] {
        #expect(DayKey.dayNumber(for: text) == nil, "\(text)")
    }
    #expect(DayKey.string(fromDayNumber: DayKey.firstDay(notBefore: "0000")) == "0000-01-01")
    #expect(DayKey.string(fromDayNumber: DayKey.firstDay(notBefore: "")) == "0000-01-01")
    #expect(DayKey.string(fromDayNumber: DayKey.firstDay(notBefore: "2026-09")) == "2026-09-01")
    #expect(DayKey.string(fromDayNumber: DayKey.firstDay(notBefore: "2026-09-31")) == "2026-10-01")
    #expect(DayKey.firstDay(notBefore: "zzz") == (try #require(DayKey.dayNumber(for: "9999-12-31"))) + 1)
}

// MARK: - 4. Moving from version 1

/// As version 1 wrote them.
private let version1 = """
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID;
CREATE TABLE daily_usage (day TEXT NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL,
    input INTEGER NOT NULL DEFAULT 0, output INTEGER NOT NULL DEFAULT 0, cache_write INTEGER NOT NULL DEFAULT 0,
    cache_write_1h INTEGER NOT NULL DEFAULT 0, cache_read INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (day, provider, model)) WITHOUT ROWID;
CREATE TABLE daily_long_context (day TEXT NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL, band INTEGER NOT NULL,
    input INTEGER NOT NULL DEFAULT 0, output INTEGER NOT NULL DEFAULT 0, cache_write INTEGER NOT NULL DEFAULT 0,
    cache_write_1h INTEGER NOT NULL DEFAULT 0, cache_read INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (day, provider, model, band)) WITHOUT ROWID;
CREATE TABLE file_cursor (path TEXT PRIMARY KEY, inode INTEGER NOT NULL, size INTEGER NOT NULL, mtime INTEGER NOT NULL,
    offset INTEGER NOT NULL, state BLOB) WITHOUT ROWID;
CREATE TABLE claude_message (id TEXT PRIMARY KEY, day TEXT NOT NULL, model TEXT NOT NULL, input INTEGER NOT NULL, output INTEGER NOT NULL,
    cache_write INTEGER NOT NULL, cache_write_1h INTEGER NOT NULL, cache_read INTEGER NOT NULL, stats TEXT) WITHOUT ROWID;
CREATE TABLE claude_advisor (id TEXT PRIMARY KEY, message_id TEXT NOT NULL, position INTEGER NOT NULL, day TEXT NOT NULL, model TEXT NOT NULL,
    input INTEGER NOT NULL, output INTEGER NOT NULL, cache_write INTEGER NOT NULL, cache_write_1h INTEGER NOT NULL, cache_read INTEGER NOT NULL) WITHOUT ROWID;
CREATE INDEX claude_advisor_message ON claude_advisor (message_id);
CREATE TABLE daily_stat (day TEXT NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL, key TEXT NOT NULL, value INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (day, provider, model, key)) WITHOUT ROWID;
CREATE TABLE claude_event (id TEXT PRIMARY KEY, day TEXT NOT NULL) WITHOUT ROWID;
CREATE TABLE antigravity_cursor (path TEXT PRIMARY KEY, inode INTEGER NOT NULL, stamp TEXT NOT NULL, next INTEGER NOT NULL) WITHOUT ROWID;
CREATE TABLE antigravity_response (key TEXT PRIMARY KEY) WITHOUT ROWID;
PRAGMA user_version = 1;
"""

/// A version 1 database with `messages` messages over 60 days, and everything else it can hold.
private func makeVersion1(at url: URL, messages: Int, transcript: URL? = nil) throws {
    let db = try SQLiteDB(path: url.path)
    try db.exec(version1)
    try db.transaction {
        let models = ["claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-5-5"]
        for i in 0..<messages {
            let day = DayKey.string(fromDayNumber: 20_650 + Int64(i % 60)), s = (20_650 + Int64(i % 60)) * 86_400_000 + 40_000_000 + Int64(i)
            let stats = MessageStats(t: i % 3 == 0 ? [:] : ["toolu_" + base62(i): "Edit"], s: s, e: s + 4_000, r: s - 2_000, p: s - 9_000, h: 11)
            try db.run("INSERT INTO claude_message VALUES (?, ?, ?, ?, ?, 900, 0, 120000, ?)", [
                .text("msg_" + base62(i)), .text(day), .text(models[i % 3]), .int(Int64(i)), .int(300), i == 7 ? .null : .text(stats.encoded),
            ])
            try db.run("INSERT INTO claude_event VALUES (?, ?)", [.text((i % 2 == 0 ? "p:" : "c:") + uuid(i)), .text(day)])
            if i % 10 == 0 {
                try db.run("INSERT INTO claude_advisor VALUES (?, ?, 1, ?, 'claude-opus-5-5', 5, 6, 7, 8, 9)", [
                    .text("msg_" + base62(i) + ":advisor:1"), .text("msg_" + base62(i)), .text(day),
                ])
            }
        }
        // The names are out of order, and one day exists only in the Buddhist calendar.
        for (n, day) in ["2026-07-17", "2571-02-29", "2026-09-14", "2572-01-01", "0010-01-01"].enumerated() {
            for (p, provider) in ["claude", "antigravity"].enumerated() {
                for (m, model) in ["zeta", "claude-sonnet-5-5", "Alpha", "gemini-4-neon"].enumerated() {
                    let value = Int64(n * 1000 + p * 100 + m + 1)
                    try db.run("INSERT INTO daily_usage VALUES (?, ?, ?, ?, 2, 3, 4, ?)", [.text(day), .text(provider), .text(model), .int(value), .int(value * 7)])
                    if m % 2 == 0 {
                        for band in [100_000, 400_000] as [Int64] {
                            try db.run("INSERT INTO daily_long_context VALUES (?, ?, ?, ?, ?, 1, 0, 0, 5)", [.text(day), .text(provider), .text(model), .int(band), .int(value)])
                        }
                    }
                    for (k, key) in ["tool.Read", "context.max", "hour.09", "tokens.hour.09", "tool.Bash", "zero"].enumerated() {
                        try db.run("INSERT INTO daily_stat VALUES (?, ?, ?, ?, ?)", [.text(day), .text(provider), .text(model), .text(key), .int(k == 5 ? 0 : value + Int64(k))])
                    }
                }
            }
        }
        try db.run("INSERT INTO antigravity_cursor VALUES ('/a/b.db', 5, '10:20/30:40', 17)")
        try db.run("INSERT INTO antigravity_response VALUES ('resp_1')")
        try db.run("INSERT INTO meta VALUES ('claude_message_pruned', '2026-09-14')")
        try db.run("INSERT INTO file_cursor VALUES ('/logs/broken.jsonl', 1, 2, 3, 4, '{\"half')")
        try db.run("INSERT INTO file_cursor VALUES ('bare.jsonl', 1, 2, 3, 4, NULL)")
        if let transcript {
            let stamp = try #require(UsageStore.stamp(transcript.path))
            var session = ClaudeLogParser.Session()
            session.model = "claude-opus-5-5"
            session.pendingEdits = ["toolu_" + base62(90_001): "claude-haiku-5-5"]
            try db.run("INSERT INTO file_cursor VALUES (?, ?, ?, ?, ?, ?)", [
                .text(transcript.path), .int(stamp.inode), .int(stamp.size), .int(stamp.mtime), .int(stamp.size), .text(session.encodeJSON()),
            ])
        }
    }
    try db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
}

private func size(_ url: URL) throws -> Int {
    try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
}

@Test func version1DatabasesMoveOverWhole() async throws {
    try await withTempDir { dir in
        let url = dir.appendingPathComponent("usage.sqlite"), projects = dir.appendingPathComponent("projects")
        let transcript = projects.appendingPathComponent("p/one.jsonl")
        try write(String(repeating: " ", count: 200) + "\n", to: transcript, modified: 0)
        try makeVersion1(at: url, messages: 3000, transcript: transcript)
        let before = try size(url)

        // What version 1 answered, read straight from its tables in their key order.
        var usage: [DailyUsage] = [], stats: [DailyStat] = []
        do {
            let old = try SQLiteDB(path: url.path)
            func tokens(_ s: OpaquePointer, _ c: Int32) -> TokenCounts {
                TokenCounts(input: SQLiteDB.columnInt(s, c), output: SQLiteDB.columnInt(s, c + 1), cacheWrite: SQLiteDB.columnInt(s, c + 2),
                            cacheWrite1h: SQLiteDB.columnInt(s, c + 3), cacheRead: SQLiteDB.columnInt(s, c + 4))
            }
            try old.query("SELECT * FROM daily_usage ORDER BY day, provider, model") { s in
                usage.append(DailyUsage(day: SQLiteDB.columnText(s, 0), provider: SQLiteDB.columnProvider(s, 1)!, model: SQLiteDB.columnText(s, 2), tokens: tokens(s, 3)))
            }
            try old.query("SELECT * FROM daily_long_context") { s in
                let i = usage.firstIndex { $0.day == SQLiteDB.columnText(s, 0) && $0.provider == SQLiteDB.columnProvider(s, 1) && $0.model == SQLiteDB.columnText(s, 2) }!
                usage[i].long[SQLiteDB.columnInt(s, 3)] = tokens(s, 4)
            }
            try old.query("SELECT * FROM daily_stat ORDER BY day, provider, model, key") { s in
                stats.append(DailyStat(day: SQLiteDB.columnText(s, 0), provider: SQLiteDB.columnProvider(s, 1)!, model: SQLiteDB.columnText(s, 2), key: SQLiteDB.columnText(s, 3), value: SQLiteDB.columnInt(s, 4)))
            }
        }
        #expect(usage.count == 40 && stats.count == 240)

        let store = try UsageStore(path: url)
        let db = try SQLiteDB(path: url.path)
        #expect(try pragma("user_version", db) == 3)
        #expect(try pragma("auto_vacuum", db) == 2)
        #expect(try pragma("freelist_count", db) == 0)
        #expect(try db.queryOne("PRAGMA integrity_check") { SQLiteDB.columnText($0, 0) } == "ok")
        let leftovers = try db.run("SELECT name FROM sqlite_master WHERE name LIKE '%v1%' OR name = 'claude_advisor_message'")
        #expect(leftovers.isEmpty)
        let after = try size(url)
        #expect(after * 2 < before, "\(before) -> \(after)")

        // Every row, in version 1's order, for any kind of `since`.
        for since in ["0000", "", "2026-07-17", "2026-07-18", "2571-02-29", "2571-03", "zzz"] {
            #expect(try await store.daily(since: since) == usage.filter { $0.day >= since })
            #expect(try await store.stats(since: since) == stats.filter { $0.day >= since })
            #expect(try await store.stats(since: since, provider: .antigravity, keyPrefix: "tool") == stats.filter { $0.day >= since && $0.provider == .antigravity && $0.key.hasPrefix("tool") })
        }
        #expect(try await store.stats(since: "0000", keyPrefix: "nothing").isEmpty)
        #expect(try count("claude_message", db) == 3000 && count("claude_event", db) == 3000 && count("claude_advisor", db) == 300)
        #expect(try count("file_cursor", db) == 3)
        #expect(try db.run("SELECT path, inode, stamp, next FROM antigravity_cursor").first?.compactMap(\.text) == ["/a/b.db", "10:20/30:40"])
        #expect(try db.run("SELECT next FROM antigravity_cursor").first?.first?.int == 17)
        #expect(try db.run("SELECT key FROM antigravity_response").first?.first?.text == "resp_1")
        #expect(try db.run("SELECT value FROM meta").first?.first?.text == "2026-09-14")

        // The log picks up where it was left: nothing to do, then only what's added.
        #expect(try await store.ingestClaude(roots: [projects]).filesScanned == 0)
        let call = "toolu_" + base62(90_001)
        let result = #"{"type":"user","uuid":"\#(uuid(9))","timestamp":"2026-09-13T12:00:00.000Z","toolUseResult":{"structuredPatch":[{"lines":["+a","+b","-c"]}]},"message":{"content":[{"type":"tool_result","tool_use_id":"\#(call)"}]}}"# + "\n"
        // Message 0 again, more complete and without its advisor call, and message 7, which had no stats.
        let added = result
            + assistant("msg_" + base62(0), at: "2026-09-13T12:00:01.000Z", input: 40, output: 900, read: 250_000, tools: [("toolu_x", "Bash")])
            + assistant("msg_" + base62(7), at: "2026-09-13T12:00:02.000Z", input: 7, output: 300, read: 0)
            + assistant("msg_" + base62(99_999), at: "2026-09-13T12:00:03.000Z", input: 3, output: 4)
        let file = try FileHandle(forWritingTo: transcript)
        try file.seekToEnd()
        try file.write(contentsOf: Data(added.utf8))
        try file.close()
        let more = try await store.ingestClaude(roots: [projects])
        #expect(more.filesScanned == 1 && more.recordsAdded == 1 && more.bytesRead == Int64(added.utf8.count))

        let now = try await store.daily(since: "0000")
        func change(_ day: String, _ model: String) -> TokenCounts? { now.first { $0.day == day && $0.provider == .claude && $0.model == model }?.tokens }
        // Message 0 was on 2026-07-16 under claude-sonnet-5-5: input 0 -> 40, output 300 -> 900, writes 900 -> 0, reads 120,000 -> 250,000.
        #expect(DayKey.string(fromDayNumber: 20_650) == "2026-07-16")
        #expect(change("2026-07-16", "claude-sonnet-5-5") == TokenCounts(input: 40, output: 600, cacheWrite: -900, cacheRead: 130_000))
        // Its advisor call moved out of claude-opus-5-5.
        #expect(change("2026-07-16", "claude-opus-5-5") == TokenCounts(input: -5, output: -6, cacheWrite: -7, cacheWrite1h: -8, cacheRead: -9))
        #expect(try count("claude_advisor", db) == 299)
        let counted = try await store.stats(since: "0000", provider: .claude)
        // The edit is credited to the model remembered in the cursor.
        #expect(counted.first { $0.model == "claude-haiku-5-5" && $0.key == StatKey.linesAdded }?.value == 2)
        #expect(counted.first { $0.day == "2026-07-16" && $0.key == "tool.Bash" && $0.model == "claude-sonnet-5-5" }?.value == 1)
        // Message 7 had never been counted as a response.
        #expect(counted.first { $0.day == "2026-07-23" && $0.model == "claude-opus-5-5" && $0.key == StatKey.responses }?.value == 1)

        // Pruning gives the space back. Ids are random, so what's pruned is spread over every page, and
        // SQLite only joins pages once they're mostly empty: this takes 50 of the 60 days.
        let pages = try pragma("page_count", db)
        let cutoffDay = try #require(Calendar.current.date(byAdding: .day, value: 90 + 50, to: Date(timeIntervalSince1970: 20_650 * 86_400 + 43_200)))
        let cutoff = DayKey.daysAgo(90, from: cutoffDay)
        let expected = (0..<60).filter { DayKey.string(fromDayNumber: 20_650 + $0) < cutoff }.count * 50
        #expect(try await store.pruneClaudeMessages(now: cutoffDay) == expected)
        #expect(try await store.pruneClaudeMessages(now: cutoffDay) == 0)
        #expect(try pragma("freelist_count", db) == 0)
        #expect(try pragma("page_count", db) < pages / 2)
        try db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        #expect(try size(url) < after / 2)
        #expect(try await store.daily(since: "0000") == now)
    }
}

@Test func pruningComparesDaysOfOtherCalendarsAsText() async throws {
    try await withTempDir { dir in
        let store = try UsageStore(path: dir.appendingPathComponent("usage.sqlite"))
        let db = try SQLiteDB(path: dir.appendingPathComponent("usage.sqlite").path)
        let now = Date(), cutoff = DayKey.daysAgo(90, from: now), year = cutoff.prefix(4)
        for (id, day) in ["\(year)-00-99", "\(year)-99-01", "0010-02-29", "2571-02-29", cutoff].enumerated() {
            try db.run("INSERT INTO claude_event VALUES (x'00\(String(format: "%02x", id))', ?)", [.int(try #require(DayKey.dayNumber(for: day)))])
        }
        try await store.pruneClaudeMessages(now: now)
        let left = try db.run("SELECT day FROM claude_event").map { DayKey.string(fromDayNumber: $0[0].int) }
        #expect(Set(left) == ["\(year)-99-01", "2571-02-29", cutoff])
    }
}

@Test func aFailedMoveLeavesVersion1AsItWas() async throws {
    try await withTempDir { dir in
        let url = dir.appendingPathComponent("usage.sqlite")
        try makeVersion1(at: url, messages: 50)
        let db = try SQLiteDB(path: url.path)
        try db.exec("CREATE TABLE claude_event_v1 (id)")  // Stands in the way of the last table.
        #expect(throws: (any Error).self) { try UsageStore(path: url) }
        #expect(try pragma("user_version", db) == 1)
        #expect(try count("claude_message", db) == 50 && count("daily_stat", db) == 240)
        try db.exec("DROP TABLE claude_event_v1")
        let store = try UsageStore(path: url)
        #expect(try await store.daily(since: "0000").count == 40)
    }
}

@Test func aReaderElsewhereDoesNotHoldUpTheMove() async throws {
    try await withTempDir { dir in
        let url = dir.appendingPathComponent("usage.sqlite")
        try makeVersion1(at: url, messages: 50)
        let reader = try SQLiteDB(path: url.path)
        try reader.exec("BEGIN")
        #expect(try count("claude_message", reader) == 50)
        let start = Date()
        let store = try UsageStore(path: url)
        #expect(Date().timeIntervalSince(start) < 3)
        #expect(try await store.daily(since: "0000").count == 40)
        #expect(try pragma("user_version", reader) == 1)  // Still in its own moment.
        try reader.exec("COMMIT")
        #expect(try pragma("user_version", reader) == 3)
    }
}

@Test func newDatabasesCanShrinkAndOnesThatCannotAreRebuiltByTheDailyPrune() async throws {
    try await withTempDir { dir in
        let url = dir.appendingPathComponent("usage.sqlite")
        do {
            _ = try UsageStore(path: url)
            let db = try SQLiteDB(path: url.path)
            #expect(try pragma("auto_vacuum", db) == 2 && pragma("user_version", db) == 3)
            // As left by a move whose rebuild found the database busy.
            try db.exec("PRAGMA auto_vacuum = NONE; VACUUM")
            #expect(try pragma("auto_vacuum", db) == 0)
        }
        let store = try UsageStore(path: url)
        _ = try await store.ingestAll(only: nil, claudeRoots: [], antigravityRoots: [])
        #expect(try pragma("auto_vacuum", SQLiteDB(path: url.path)) == 2)
    }
}

// MARK: - 5. One batch is the same as one file at a time

@Test func copiesWithinABatchCountAsTheyWouldOneFileAtATime() async throws {
    try await withTempDir { dir in
        let projects = dir.appendingPathComponent("projects")
        let m = (0..<8).map { "msg_" + base62($0) }, t = (0..<6).map { "toolu_" + base62($0) }
        let files: [String] = [
            // Already saved when the batch starts; it holds the day's peak until file 6.
            assistant(m[0], output: 1, read: 900_000) + assistant(m[7], output: 9, read: 60_000),
            // The batch. Preliminary copies, one with the batch's own peak.
            assistant(m[1], at: "2026-10-15T10:00:00.000Z", output: 1, read: 950_000, advisors: [("claude-opus-5-5", 5), ("claude-haiku-5-5", 7)], tools: [(t[0], "Read")]),
            assistant(m[2], at: "2026-10-15T11:00:00.000Z", output: 20, read: 140_000, tools: [(t[1], "Bash"), (t[2], "Bash")]),
            // More complete: more output, less context, another tool, one advisor changed and one gone.
            assistant(m[1], at: "2026-10-15T10:00:09.000Z", output: 700, read: 120_000, advisors: [("claude-opus-5-5", 50)], tools: [(t[3], "Edit")]),
            // A less complete copy adds its tool but not its usage.
            assistant(m[1], at: "2026-10-15T09:59:50.000Z", output: 2, read: 990_000, advisors: [("zeta", 1)], tools: [(t[4], "Grep"), (t[0], "Renamed")]),
            // Lowers the saved peak to the largest of the others, some saved and some only in this batch.
            assistant(m[0], at: "2026-10-15T12:00:00.000Z", output: 30, read: 10),
            assistant(m[3], model: "claude-opus-5-5", read: 800_000) + assistant(m[4], at: "2026-10-16T12:00:00.000Z", read: 800_000),
            assistant(m[2], at: "2026-10-15T11:00:01.000Z", output: 20, read: 130_000) + assistant(m[5], model: "Älpha", output: 1),
        ]
        func url(_ i: Int) -> URL { projects.appendingPathComponent("p\(i % 3)/\(i).jsonl") }
        for (i, text) in files.enumerated() { try write(text, to: url(i), modified: Double(i)) }

        let single = try UsageStore(path: dir.appendingPathComponent("single.sqlite"))
        var added = 0
        for i in files.indices { added += try await single.ingestClaude(roots: [projects], only: [url(i).path]).recordsAdded }
        let batched = try UsageStore(path: dir.appendingPathComponent("batched.sqlite"))
        _ = try await batched.ingestClaude(roots: [projects], only: [url(0).path])
        let result = try await batched.ingestClaude(roots: [projects])
        #expect(result.filesScanned == files.count - 1)
        #expect(result.recordsAdded + 2 == added && added == 7)

        let usage = try await batched.daily(since: "0000"), stats = try await batched.stats(since: "0000")
        #expect(usage == (try await single.daily(since: "0000")))
        #expect(stats == (try await single.stats(since: "0000")))
        let day = DayKey.string(for: Date(timeIntervalSince1970: 1_792_058_400))  // 2026-10-15T10:00:00Z
        #expect(stats.first { $0.day == day && $0.model == "claude-sonnet-5-5" && $0.key == StatKey.contextMax }?.value == 130_100)
        let called = Dictionary(uniqueKeysWithValues: stats.filter { $0.model == "claude-sonnet-5-5" && $0.key.hasPrefix("tool.") }.map { ($0.key, $0.value) })
        #expect(called == ["tool.Read": 1, "tool.Edit": 1, "tool.Grep": 1, "tool.Bash": 2])
        #expect(usage.first { $0.model == "claude-haiku-5-5" } == nil && usage.first { $0.model == "zeta" } == nil)

        // The rows behind the totals agree too.
        func saved(_ name: String) throws -> [[String]] {
            let db = try SQLiteDB(path: dir.appendingPathComponent(name).path), names = StringTable(db: db)
            var rows: [[String]] = []
            try db.query("SELECT id, day, data FROM claude_message ORDER BY id") { s in
                let day = SQLiteDB.columnInt(s, 1)
                let (model, tokens, stats) = try #require(try SQLiteDB.columnRawBytes(s, 2) { try MessageData.decode($0, day: day, toolName: names.string) } ?? nil)
                let tools = stats?.t.sorted { $0.key < $1.key }.map { "\($0)=\($1)" } ?? []
                rows.append(["\(SQLiteDB.columnRawBytes(s, 0) { Array($0) }!)", "\(day)", try names.string(model) ?? "", "\(tokens)", "\(stats!.s) \(stats!.e) \(stats!.h!)"] + tools)
            }
            try db.query("SELECT message_id, position, day, model, output FROM claude_advisor") { s in
                rows.append(["\(SQLiteDB.columnRawBytes(s, 0) { Array($0) }!)", try names.string(SQLiteDB.columnInt(s, 3)) ?? ""] + ([1, 2, 4] as [Int32]).map { "\(SQLiteDB.columnInt(s, $0))" })
            }
            return rows
        }
        #expect(try saved("single.sqlite") == saved("batched.sqlite"))
    }
}

@Test func aLargeImportSeesWhatAnotherProcessAddsMeanwhile() async throws {
    try await withTempDir { dir in
        let projects = dir.appendingPathComponent("projects"), path = dir.appendingPathComponent("usage.sqlite")
        for i in 0..<250 { try write(assistant("msg_" + base62(i)), to: projects.appendingPathComponent("\(i).jsonl"), modified: Double(i)) }
        let store = try UsageStore(path: path)
        // After the first 200 files, someone else saves the last file's message.
        let result = try await store.ingestClaude(roots: [projects]) { progress in
            guard progress.filesDone == 200, let other = try? SQLiteDB(path: path.path) else { return }
            try? other.execute("INSERT INTO claude_message SELECT ?, day, data FROM claude_message LIMIT 1") { SQLiteDB.bindBlob($0, 1, CompactID("msg_" + base62(249)).bytes) }
        }
        #expect(result.filesScanned == 250 && result.recordsAdded == 249)
        #expect(try await store.daily(since: "0000").first?.tokens == TokenCounts(input: 24_900, output: 12_450))
        // Large imports borrow memory and give it back.
        #expect(try await store.cacheSize() == -2000)
    }
}

private extension UsageStore {
    func cacheSize() throws -> Int64? { try db.queryOne("PRAGMA cache_size") { SQLiteDB.columnInt($0, 0) } }
}

// MARK: - 6. Names after a rollback

@Test func namesFromARolledBackImportAreForgotten() async throws {
    try await withTempDir { dir in
        let path = dir.appendingPathComponent("usage.sqlite"), projects = dir.appendingPathComponent("projects")
        let good = projects.appendingPathComponent("a/1.jsonl"), locked = projects.appendingPathComponent("b/2.jsonl")
        try write(assistant("m1", model: "first-model", tools: [("t1", "First"), ("t2", "Second")]), to: good, modified: 1)
        try write(assistant("m2", model: "second-model", tools: [("t3", "Third")]), to: locked, modified: 2)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

        let store = try UsageStore(path: path), other = try UsageStore(path: path), db = try SQLiteDB(path: path.path)
        await #expect(throws: (any Error).self) { try await store.ingestClaude(roots: [projects]) }
        #expect(try count("str_dict", db) == 0 && count("claude_message", db) == 0)

        // Another process now gets the ids that were handed out and taken back.
        let elsewhere = dir.appendingPathComponent("elsewhere")
        try write(assistant("m9", model: "other-model", tools: [("t9", "Other")]), to: elsewhere.appendingPathComponent("9.jsonl"), modified: 3)
        try await other.ingestClaude(roots: [elsewhere])

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path)
        #expect(try await store.ingestClaude(roots: [projects]).recordsAdded == 2)
        let fresh = try UsageStore(path: path)
        for reader in [store, other, fresh] {
            #expect(try await reader.daily(since: "0000").map(\.model) == ["first-model", "other-model", "second-model"])
            let tools = try await reader.stats(since: "0000", keyPrefix: "tool.").map { "\($0.model) \($0.key) \($0.value)" }
            #expect(tools == ["first-model tool.First 1", "first-model tool.Second 1", "other-model tool.Other 1", "second-model tool.Third 1"])
        }
        #expect(try await fresh.ingestClaude(roots: [projects, elsewhere]).filesScanned == 0)
        // Every id in use has a name.
        #expect(try count("daily_stat WHERE key NOT IN (SELECT id FROM str_dict WHERE kind = 2) OR model NOT IN (SELECT id FROM str_dict WHERE kind = 1)", db) == 0)
        #expect(try count("file_cursor WHERE dir NOT IN (SELECT id FROM str_dict WHERE kind = 4)", db) == 0)
    }
}

@Test func version2UpgradesCleanlyToVersion3KeepingExistingData() async throws {
    try await withTempDir { dir in
        let url = dir.appendingPathComponent("usage.sqlite")
        do {
            let db = try SQLiteDB(path: url.path)
            try db.exec("""
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID;
            CREATE TABLE str_dict (id INTEGER PRIMARY KEY, kind INTEGER NOT NULL, val TEXT NOT NULL, UNIQUE (kind, val));
            CREATE TABLE daily_usage (
                day INTEGER NOT NULL, provider INTEGER NOT NULL, model INTEGER NOT NULL,
                input INTEGER NOT NULL DEFAULT 0, output INTEGER NOT NULL DEFAULT 0,
                cache_write INTEGER NOT NULL DEFAULT 0, cache_write_1h INTEGER NOT NULL DEFAULT 0, cache_read INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (day, provider, model)
            ) WITHOUT ROWID;
            CREATE TABLE daily_long_context (
                day INTEGER NOT NULL, provider INTEGER NOT NULL, model INTEGER NOT NULL, band INTEGER NOT NULL,
                input INTEGER NOT NULL DEFAULT 0, output INTEGER NOT NULL DEFAULT 0,
                cache_write INTEGER NOT NULL DEFAULT 0, cache_write_1h INTEGER NOT NULL DEFAULT 0, cache_read INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (day, provider, model, band)
            ) WITHOUT ROWID;
            CREATE TABLE daily_stat (
                day INTEGER NOT NULL, provider INTEGER NOT NULL, model INTEGER NOT NULL, key INTEGER NOT NULL, value INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (day, provider, model, key)
            ) WITHOUT ROWID;
            CREATE TABLE file_cursor (
                dir INTEGER NOT NULL, name TEXT NOT NULL, inode INTEGER NOT NULL, size INTEGER NOT NULL, mtime INTEGER NOT NULL, offset INTEGER NOT NULL, state BLOB,
                PRIMARY KEY (dir, name)
            ) WITHOUT ROWID;
            CREATE TABLE claude_message (id BLOB PRIMARY KEY, day INTEGER NOT NULL, data BLOB NOT NULL) WITHOUT ROWID;
            CREATE TABLE claude_advisor (
                message_id BLOB NOT NULL, position INTEGER NOT NULL, day INTEGER NOT NULL, model INTEGER NOT NULL,
                input INTEGER NOT NULL, output INTEGER NOT NULL, cache_write INTEGER NOT NULL, cache_write_1h INTEGER NOT NULL, cache_read INTEGER NOT NULL,
                PRIMARY KEY (message_id, position)
            ) WITHOUT ROWID;
            CREATE TABLE claude_event (id BLOB PRIMARY KEY, day INTEGER NOT NULL) WITHOUT ROWID;
            """ + UsageStore.antigravityHistorySchema + "\nPRAGMA user_version = 2;")
            let day = try #require(DayKey.dayNumber(for: "2026-11-15"))
            try db.exec("INSERT INTO str_dict VALUES (1, 1, 'claude-opus-5-5'), (2, 2, 'tokens.hour.10')")
            try db.run("INSERT INTO daily_usage VALUES (?, ?, 1, 120, 30, 0, 0, 50)", [.int(day), .int(ProviderID.claude.code)])
            try db.run("INSERT INTO daily_stat VALUES (?, ?, 1, 2, 150)", [.int(day), .int(ProviderID.claude.code)])
        }

        let store = try UsageStore(path: url)
        let db = try SQLiteDB(path: url.path)
        #expect(try pragma("user_version", db) == 3)
        for table in ["grok_cursor", "grok_record", "grok_key", "grok_child"] {
            let exists = try db.queryOne("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", bind: { SQLiteDB.bindText($0, 1, table) }) { _ in true }
            #expect(exists == true, "Missing table \(table) after v2->v3 upgrade")
        }
        let rows = try await store.daily(since: "0000")
        #expect(rows.count == 1)
        #expect(rows[0].provider == .claude && rows[0].model == "claude-opus-5-5" && rows[0].tokens.input == 120)
        let stats = try await store.stats(since: "0000")
        #expect(stats.count == 1 && stats[0].value == 150)
    }
}
