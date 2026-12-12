import Foundation
import Testing
@testable import UsageCore

/// Protocol Buffers as the Antigravity CLI writes its conversations, built by hand. Field numbers
/// and their order follow real databases; identifiers and counts are made up.
private enum PB {
    static func varint(_ value: UInt64) -> [UInt8] {
        var value = value, out: [UInt8] = []
        repeat {
            out.append(UInt8(value & 0x7F) | (value >= 0x80 ? 0x80 : 0))
            value >>= 7
        } while value > 0
        return out
    }

    static func int(_ number: Int, _ value: UInt64) -> [UInt8] { varint(UInt64(number << 3)) + varint(value) }
    static func bytes(_ number: Int, _ value: [UInt8]) -> [UInt8] { varint(UInt64(number << 3 | 2)) + varint(UInt64(value.count)) + value }
    static func string(_ number: Int, _ value: String) -> [UInt8] { bytes(number, Array(value.utf8)) }
    static func time(_ number: Int, _ seconds: Int64, nanos: UInt64 = 250_000_000) -> [UInt8] {
        bytes(number, int(1, UInt64(seconds)) + int(2, nanos))
    }
}

private struct Usage {
    var input: UInt64 = 0, output: UInt64 = 0, cached: UInt64 = 0
    var response: String? = nil

    /// Output is thinking plus text; 1 and 6 aren't token counts.
    var encoded: [UInt8] {
        var out = PB.int(1, 1532) + PB.int(2, input) + PB.int(3, output)
        if cached > 0 { out += PB.int(5, cached) }
        out += PB.int(6, 24)
        if let response { out += PB.string(7, response) }
        return out + PB.int(9, output / 3) + PB.int(10, output - output / 3)
    }
}

private struct Conversation {
    let url: URL
    /// Kept open, so writes stay in the WAL as while agy runs.
    let db: SQLiteDB

    init(root: URL, id: String) throws {
        url = root.appendingPathComponent("\(id).db")
        db = try SQLiteDB(path: url.path)
        try db.exec("""
        CREATE TABLE steps (idx integer, step_type integer NOT NULL DEFAULT 0, metadata blob, step_payload blob, PRIMARY KEY (idx));
        CREATE TABLE gen_metadata (idx integer, data blob, size integer NOT NULL DEFAULT 0, PRIMARY KEY (idx));
        """)
    }

    /// The generation's request comes first and can be large; its usage and model follow.
    func generation(_ index: Int, steps: [Int], model: String? = "gemini-4-neon", usage: Usage, request: Int = 0) throws {
        var generation = request > 0 ? PB.bytes(1, [UInt8](repeating: 0x41, count: request / 2)) + PB.bytes(2, [UInt8](repeating: 0x42, count: request / 2)) : []
        generation += PB.int(3, 1532) + PB.bytes(4, usage.encoded) + PB.bytes(11, PB.int(1, 7))
        if let model { generation += PB.string(19, model) }
        generation += PB.bytes(20, PB.string(1, "used_claude") + PB.string(2, "false"))
        let packed = steps.flatMap { PB.varint(UInt64($0)) }
        let data = (steps.isEmpty ? [] : PB.bytes(2, packed)) + PB.string(4, "trajectory") + PB.bytes(1, generation)
        try insert("gen_metadata (idx, data, size)", "\(index)", data, extra: ", \(data.count)")
    }

    /// The reply step gets its completion time and the request's usage in one write.
    func step(_ index: Int, created: Int64, completed: Int64?, nanos: UInt64 = 250_000_000, usage: Usage) throws {
        var metadata = PB.time(1, created) + PB.int(3, 2)
        if let completed {
            metadata += PB.time(6, completed - 1) + PB.time(7, completed, nanos: nanos) + PB.time(8, completed) + PB.bytes(9, usage.encoded)
        }
        try db.run("DELETE FROM steps WHERE idx = ?", [.int(Int64(index))])
        try insert("steps (idx, metadata)", "\(index)", metadata)
    }

    private func insert(_ table: String, _ key: String, _ blob: [UInt8], extra: String = "") throws {
        let hex = blob.map { String(format: "%02X", $0) }.joined()
        try db.exec("INSERT OR REPLACE INTO \(table) VALUES (\(key), X'\(hex)'\(extra))")
    }
}

private struct AntigravityFixture {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("antigravity-\(UUID())")
    let store: UsageStore
    var root: URL { dir.appendingPathComponent("conversations") }

    init() throws {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        store = try UsageStore(path: dir.appendingPathComponent("usage.sqlite"))
    }

    func conversation(_ id: String) throws -> Conversation { try Conversation(root: root, id: id) }
    func ingest(only: Set<String>? = nil) async throws -> UsageStore.IngestResult { try await store.ingestAntigravity(roots: [root], only: only) }
    func rows() async throws -> [DailyUsage] { try await store.daily(since: "0000", provider: .antigravity) }
    func remove() { try? FileManager.default.removeItem(at: dir) }
}

private let completed: Int64 = 1_796_298_626

@Test func antigravityCountsAFinishedGenerationOnTheDayItCompleted() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let usage = Usage(input: 8187, output: 607, cached: 13231, response: "r1")
    try c.generation(0, steps: [1, 2], model: "Gemini-4-Neon", usage: usage)
    try c.step(1, created: completed - 12, completed: completed, usage: usage)
    try c.step(2, created: completed, completed: nil, usage: usage)

    #expect(try await f.ingest().recordsAdded == 1)
    let rows = try await f.rows()
    let row = try #require(rows.first)
    #expect(rows.count == 1)
    #expect(row.model == "gemini-4-neon")
    #expect(row.day == DayKey.string(for: Date(timeIntervalSince1970: Double(completed))))
    #expect(row.tokens == TokenCounts(input: 8187, output: 607, cacheRead: 13231))
}

@Test func antigravityWaitsForAStreamingGenerationAndCountsItOnce() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let first = Usage(input: 1000, output: 100, response: "r1")
    let second = Usage(input: 200, output: 20, cached: 1100, response: "r2")
    try c.generation(0, steps: [1], usage: first)
    try c.step(1, created: completed - 5, completed: completed, usage: first)
    try c.generation(1, steps: [2], usage: Usage())
    try c.step(2, created: completed + 1, completed: nil, usage: Usage())

    #expect(try await f.ingest().recordsAdded == 1)
    #expect(try await f.ingest().filesScanned == 0)

    try c.generation(1, steps: [2], usage: second)
    try c.step(2, created: completed + 1, completed: completed + 9, usage: second)
    #expect(try await f.ingest().recordsAdded == 1)
    try c.step(3, created: completed + 10, completed: nil, usage: Usage())
    #expect(try await f.ingest().recordsAdded == 0)
    #expect(try await f.rows().map(\.tokens.total).reduce(0, +) == 1100 + 1320)
}

@Test func antigravityPassesOverAGenerationThatNeverFinished() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let usage = Usage(input: 500, output: 50, response: "r2")
    try c.generation(0, steps: [], model: nil, usage: Usage(), request: 4096)
    try c.generation(1, steps: [1], usage: usage)
    try c.step(1, created: completed - 5, completed: completed, usage: usage)

    #expect(try await f.ingest().recordsAdded == 1)
    let cursor = try SQLiteDB(path: f.dir.appendingPathComponent("usage.sqlite").path)
        .run("SELECT next FROM antigravity_cursor").first?.first?.int
    #expect(cursor == 2)
}

@Test func antigravitySkipsALargeRequestWithoutReadingIt() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let usage = Usage(input: 4_000_000, output: 900, cached: 120_000, response: "r1")
    try c.generation(0, steps: [1], usage: usage, request: 3_000_000)
    try c.step(1, created: completed - 30, completed: completed, usage: usage)

    #expect(try await f.ingest().recordsAdded == 1)
    let row = try #require(try await f.rows().first)
    #expect(row.tokens == TokenCounts(input: 4_000_000, output: 900, cacheRead: 120_000))
    #expect(row.long[ContextBand.sizes.last!] == row.tokens)
}

@Test func antigravityCountsAResponseOnceAcrossCopiedConversations() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let usage = Usage(input: 300, output: 30, response: "same")
    for id in ["original", "copy"] {
        let c = try f.conversation(id)
        try c.generation(0, steps: [1], usage: usage)
        try c.step(1, created: completed - 5, completed: completed, usage: usage)
    }
    let other = try f.conversation("other")
    let unnamed = Usage(input: 40, output: 4)
    try other.generation(0, steps: [1], usage: unnamed)
    try other.step(1, created: completed - 5, completed: completed, usage: unnamed)

    #expect(try await f.ingest().recordsAdded == 2)
    #expect(try await f.rows().map(\.tokens.total).reduce(0, +) == 330 + 44)
}

@Test func antigravitySkipsAnImpossibleCountAndKeysAnEmptyResponseIdByItsPlace() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let corrupt = Usage(input: UInt64.max, output: 10, response: "bad")
    let first = Usage(input: 100, output: 10, response: "")
    let second = Usage(input: 200, output: 20, response: "")
    for (index, usage) in [corrupt, first, second].enumerated() {
        try c.generation(index, steps: [index + 1], usage: usage)
        try c.step(index + 1, created: completed - 5, completed: completed, usage: usage)
    }

    #expect(try await f.ingest().recordsAdded == 2)
    #expect(try await f.rows().map(\.tokens.total).reduce(0, +) == 110 + 220)
}

@Test func antigravityIngestAllOnlyChecksConversationsFromTheWatcher() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let usage = Usage(input: 100, output: 10, response: "r1")
    let c = try f.conversation("c1")
    try c.generation(0, steps: [1], usage: usage)
    try c.step(1, created: completed - 5, completed: completed, usage: usage)
    let wal = c.url.path + "-wal"
    #expect(FileManager.default.fileExists(atPath: wal))

    #expect(try await f.store.ingestAll(only: [], claudeRoots: [], antigravityRoots: [f.root]).filesScanned == 0)
    #expect(try await f.store.ingestAll(only: [f.root.appendingPathComponent("c1.db-shm").path], claudeRoots: [], antigravityRoots: [f.root]).filesScanned == 0)
    #expect(try await f.store.ingestAll(only: [wal], claudeRoots: [], antigravityRoots: [f.root]).recordsAdded == 1)
    #expect(try await f.store.ingestAll(only: [wal, c.url.path], claudeRoots: [], antigravityRoots: [f.root]).filesScanned == 0)
}

@Test func antigravityPricesGoogleAndClaudeModelsFromTheirTables() throws {
    let json = #"""
    {
      "google": {"models": {"gemini-4-neon": {"cost": {"input": 3, "output": 15, "cache_read": 0.15}}}},
      "anthropic": {"models": {"claude-opus-4-6": {"cost": {"input": 15, "output": 75, "cache_read": 1.5, "cache_write": 18.75}}}}
    }
    """#
    let table = try PriceTable.parse(Data(json.utf8), fetchedAt: nil)
    let tokens = TokenCounts(input: 1_000_000, output: 100_000, cacheRead: 2_000_000)
    #expect(table.cost(provider: .antigravity, model: "gemini-4-neon", tokens: tokens) == 3 + 1.5 + 0.3)
    #expect(table.cost(provider: .antigravity, model: "claude-opus-4-6", tokens: tokens) == 15 + 7.5 + 3.0)
    #expect(table.cost(provider: .antigravity, model: "claude-opus-4-6-20260101", tokens: tokens) == 15 + 7.5 + 3.0)
    #expect(table.cost(provider: .antigravity, model: "anthropic/claude-opus-4-6", tokens: tokens) == 15 + 7.5 + 3.0)
    #expect(table.cost(provider: .antigravity, model: "gemini-3.8-flash-n", tokens: tokens) == nil)
}

@Test func antigravityDiscoversAllConversationRootsAndDeduplicatesAcrossThem() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let home = f.dir.appendingPathComponent("home", isDirectory: true)
    let cli = home.appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
    let desktop = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
    let acp = home.appendingPathComponent(".gemini/antigravity-acp/conversations", isDirectory: true)
    let t3A = home.appendingPathComponent(".t3/userdata/providers/antigravity/prof-a/antigravity-acp/conversations", isDirectory: true)
    let t3B = home.appendingPathComponent(".t3/userdata/providers/antigravity/prof-b/antigravity-acp/conversations", isDirectory: true)
    let t3Empty = home.appendingPathComponent(".t3/userdata/providers/antigravity/prof-c", isDirectory: true)
    for dir in [cli, desktop, acp, t3A, t3B, t3Empty] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    let roots = Paths.antigravityConversationRoots(home: home)
    #expect(roots == [cli, desktop, acp, t3A, t3B].map { $0.resolvingSymlinksInPath() })

    // A conversation appearing in two roots (CLI and T3 Code) counts once via its response id.
    let shared = Usage(input: 100, output: 10, response: "shared-id")
    let desktopOnly = Usage(input: 200, output: 20, response: "desktop-id")
    let acpOnly = Usage(input: 300, output: 30, response: "acp-id")
    let t3Only = Usage(input: 400, output: 40, response: "t3-id")

    let c1 = try Conversation(root: cli, id: "c1")
    try c1.generation(0, steps: [1], usage: shared)
    try c1.step(1, created: completed - 5, completed: completed, usage: shared)

    let c2 = try Conversation(root: t3A, id: "c1")
    try c2.generation(0, steps: [1], usage: shared)
    try c2.step(1, created: completed - 5, completed: completed, usage: shared)
    try c2.generation(1, steps: [2], model: "claude-opus-4-6", usage: t3Only)
    try c2.step(2, created: completed - 4, completed: completed, usage: t3Only)

    let c3 = try Conversation(root: desktop, id: "c3")
    try c3.generation(0, steps: [1], usage: desktopOnly)
    try c3.step(1, created: completed - 3, completed: completed, usage: desktopOnly)

    let c4 = try Conversation(root: acp, id: "c4")
    try c4.generation(0, steps: [1], usage: acpOnly)
    try c4.step(1, created: completed - 2, completed: completed, usage: acpOnly)

    let result = try await f.store.ingestAntigravity(roots: roots)
    #expect(result.recordsAdded == 4)
    #expect(try await f.rows().map(\.tokens.total).reduce(0, +) == 110 + 220 + 330 + 440)
}

@Test func logWatcherPicksUpRootAppearingAfterLaunch() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let home = f.dir.appendingPathComponent("home", isDirectory: true)
    let cli = home.appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
    try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)

    let watcher = LogWatcher(roots: { Paths.antigravityConversationRoots(home: home) })
    #expect(watcher.drain() == .all)
    #expect(watcher.drain() == .paths([]))

    // A new T3 Code root appears after launch.
    let t3 = home.appendingPathComponent(".t3/userdata/providers/antigravity/new-hash/antigravity-acp/conversations", isDirectory: true)
    try FileManager.default.createDirectory(at: t3, withIntermediateDirectories: true)
    let c = try Conversation(root: t3, id: "late")
    let usage = Usage(input: 500, output: 50, response: "late-1")
    try c.generation(0, steps: [1], usage: usage)
    try c.step(1, created: completed - 5, completed: completed, usage: usage)

    // Next refresh detects the new root and triggers a full scan.
    let changes = watcher.drain()
    #expect(changes == .all)
    let only: Set<String>? = if case let .paths(p) = changes { p } else { nil }
    let r = try await f.store.ingestAntigravity(roots: Paths.antigravityConversationRoots(home: home), only: only)
    #expect(r.recordsAdded == 1)
    #expect(try await f.rows().map(\.tokens.total) == [550])
    #expect(watcher.drain() == .paths([]))
}

@Test func antigravityCountsAConversationAcrossTwoRootsOnce() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let second = f.dir.appendingPathComponent("other/conversations")
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)

    let shared = Usage(input: 100, output: 10, response: "shared")
    let own = Usage(input: 200, output: 20, response: "own")
    let original = try f.conversation("c1")
    try original.generation(0, steps: [1], usage: shared)
    try original.step(1, created: completed - 5, completed: completed, usage: shared)
    let copy = try Conversation(root: second, id: "c1")
    try copy.generation(0, steps: [1], usage: shared)
    try copy.step(1, created: completed - 5, completed: completed, usage: shared)
    try copy.generation(1, steps: [2], usage: own)
    try copy.step(2, created: completed - 2, completed: completed, usage: own)

    let both = [f.root, second]
    #expect(try await f.store.ingestAntigravity(roots: both).recordsAdded == 2)
    #expect(try await f.rows().map(\.tokens.total).reduce(0, +) == 110 + 220)

    let later = Usage(input: 300, output: 30, response: "later")
    try copy.generation(2, steps: [3], usage: later)
    try copy.step(3, created: completed - 1, completed: completed, usage: later)
    #expect(try await f.store.ingestAll(only: [copy.url.path + "-wal"], claudeRoots: [], antigravityRoots: both).recordsAdded == 1)
}

@Test func aMissingDefaultAntigravityFolderIsNotALogRoot() throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let home = f.dir.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    #expect(AntigravityHistory.conversationsRoots(home: home).isEmpty)
    let convs = home.appendingPathComponent(".gemini/antigravity-cli/conversations")
    try FileManager.default.createDirectory(at: convs, withIntermediateDirectories: true)
    #expect(AntigravityHistory.conversationsRoots(home: home) == [convs.resolvingSymlinksInPath()])
}

@Test func antigravitySkipsAGenerationAtTheLastIndexWithoutTrapping() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let usage = Usage(input: 100, output: 10, response: "r1")
    try c.generation(Int(Int64.max), steps: [1], usage: usage)
    try c.step(1, created: completed - 5, completed: completed, usage: usage)
    #expect(try await f.ingest().recordsAdded == 0)
}

@Test func antigravityPassesOverAnImpossibleCompletionTime() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let corrupt = Usage(input: 100, output: 10, response: "r1")
    try c.generation(0, steps: [1], usage: corrupt)
    try c.step(1, created: completed - 5, completed: 1 << 62, usage: corrupt)
    #expect(try await f.ingest().recordsAdded == 0)
    #expect(try await f.rows().isEmpty)
}

@Test func antigravityCountsAReplyInTheLastNanosecondOfADayOnThatDay() async throws {
    let f = try AntigravityFixture()
    defer { f.remove() }
    let c = try f.conversation("c1")
    let usage = Usage(input: 100, output: 10, response: "r1")
    let lastSecond = Int64(Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double(completed))).timeIntervalSince1970) - 1
    try c.generation(0, steps: [1], usage: usage)
    try c.step(1, created: lastSecond - 5, completed: lastSecond, nanos: 999_999_999, usage: usage)
    #expect(try await f.ingest().recordsAdded == 1)
    #expect(try await f.rows().map(\.day) == [DayKey.string(for: Date(timeIntervalSince1970: Double(lastSecond)))])
}

@Test func aMessageWithAnInvalidFieldNumberIsRejected() {
    #expect(Proto(PB.int(1, 5))?.varint(1) == 5)
    #expect(Proto([UInt8](repeating: 0, count: 4096)) == nil)
    #expect(Proto(PB.varint(1 << 32) + PB.varint(5)) == nil)
}

@Test func aVarintPastSixtyFourBitsIsRejected() {
    #expect(Proto.varint([UInt8](repeating: 0xFF, count: 9) + [0x01]) == .max)
    #expect(Proto.varint([UInt8](repeating: 0x80, count: 9) + [0x02]) == nil)
    #expect(Proto.varint([UInt8](repeating: 0x80, count: 10) + [0x00]) == nil)
}
