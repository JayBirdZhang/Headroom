import Foundation
import Testing
@testable import UsageCore

// MARK: - Helpers

private func makeTempDir(_ prefix: String = "headroom-hbl") throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func assistantJSON(
    id: String,
    ts: String = "2026-10-15T10:00:00.000Z",
    model: String = "claude-opus-4-5",
    input: Int64 = 100,
    output: Int64 = 50,
    cw: Int64 = 0,
    cw1h: Int64 = 0,
    cr: Int64 = 0,
    advisors: [(model: String, input: Int64, output: Int64, cr: Int64)] = [],
    tools: [(id: String, name: String)] = []
) -> String {
    let cwField = cw1h > 0
        ? #","cache_creation_input_tokens":\#(cw + cw1h),"cache_creation":{"ephemeral_1h_input_tokens":\#(cw1h)}"#
        : (cw > 0 ? #","cache_creation_input_tokens":\#(cw)"# : "")
    let iterField: String
    if advisors.isEmpty {
        iterField = ""
    } else {
        let items = advisors.map { adv in
            #"{"type":"advisor_message","model":"\#(adv.model)","input_tokens":\#(adv.input),"output_tokens":\#(adv.output),"cache_read_input_tokens":\#(adv.cr)}"#
        }.joined(separator: ",")
        iterField = #","iterations":[\#(items)]"#
    }
    let contentField: String
    if tools.isEmpty {
        contentField = ""
    } else {
        let blocks = tools.map { t in
            #"{"type":"tool_use","id":"\#(t.id)","name":"\#(t.name)","input":{}}"#
        }.joined(separator: ",")
        contentField = #","content":[\#(blocks)]"#
    }
    return #"{"type":"assistant","timestamp":"\#(ts)","message":{"id":"\#(id)","model":"\#(model)"\#(contentField),"usage":{"input_tokens":\#(input),"output_tokens":\#(output),"cache_read_input_tokens":\#(cr)\#(cwField)\#(iterField)}}}"#
}

// MARK: - 1. getattrlistbulk walkJSONL parity

@Test func walkJSONLMatchesStatExactlyAndFiltersHiddenNonJSONLAndSymlinks() throws {
    let root = try makeTempDir("walk")
    defer { try? FileManager.default.removeItem(at: root) }

    let fm = FileManager.default
    let nested = root.appendingPathComponent("projA/sub/deep", isDirectory: true)
    let hiddenDir = root.appendingPathComponent(".hidden", isDirectory: true)
    let nestedHiddenDir = root.appendingPathComponent("projA/.dotdir", isDirectory: true)
    let externalDir = try makeTempDir("walk-ext")
    defer { try? fm.removeItem(at: externalDir) }

    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    try fm.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: nestedHiddenDir, withIntermediateDirectories: true)

    let expectedFiles = [
        root.appendingPathComponent("top.jsonl"),
        root.appendingPathComponent(".dotfile.jsonl"),
        root.appendingPathComponent("projA/session.jsonl"),
        nested.appendingPathComponent("leaf.jsonl"),
    ]
    let ignoredFiles = [
        root.appendingPathComponent("notes.json"),
        root.appendingPathComponent("session.jsonl.bak"),
        root.appendingPathComponent("jsonl"),
        root.appendingPathComponent("a"),
        hiddenDir.appendingPathComponent("secret.jsonl"),
        nestedHiddenDir.appendingPathComponent("hidden.jsonl"),
    ]
    let externalFile = externalDir.appendingPathComponent("linked.jsonl")
    try Data("{\"external\":true}\n".utf8).write(to: externalFile)

    for (i, url) in expectedFiles.enumerated() {
        try Data(String(repeating: "x", count: (i + 1) * 37).utf8).write(to: url)
    }
    for url in ignoredFiles {
        try Data("ignored\n".utf8).write(to: url)
    }

    // Symlinks to both a regular .jsonl file and a directory must be skipped (matching FTS_PHYSICAL).
    try fm.createSymbolicLink(at: root.appendingPathComponent("link-file.jsonl"), withDestinationURL: externalFile)
    try fm.createSymbolicLink(at: root.appendingPathComponent("link-dir"), withDestinationURL: externalDir)

    var visited: [String: UsageStore.FileStamp] = [:]
    try UsageStore.walkJSONL(root.path + "/") { path, stamp in
        #expect(visited[path] == nil, "visited duplicate path \(path)")
        visited[path] = stamp
    }

    let expectedPaths = Set(expectedFiles.map(\.path))
    #expect(Set(visited.keys) == expectedPaths)
    for path in expectedPaths {
        let viaStat = try #require(UsageStore.stamp(path))
        #expect(visited[path] == viaStat, "FileStamp mismatch for \(path)")
    }

    // Nonexistent root and single-file root edge cases.
    var missingCount = 0
    try UsageStore.walkJSONL(root.appendingPathComponent("does-not-exist").path) { _, _ in missingCount += 1 }
    #expect(missingCount == 0)

    var singleVisited: [(String, UsageStore.FileStamp)] = []
    try UsageStore.walkJSONL(expectedFiles[0].path) { p, s in singleVisited.append((p, s)) }
    #expect(singleVisited.count == 1)
    #expect(singleVisited[0].0 == expectedFiles[0].path)
    #expect(singleVisited[0].1 == UsageStore.stamp(expectedFiles[0].path))
}

@Test func walkJSONLHandlesMultiple64KChunks() throws {
    let root = try makeTempDir("walk-multi")
    defer { try? FileManager.default.removeItem(at: root) }

    // 450 files with ~120-byte names exceed a single 64 KB getattrlistbulk buffer.
    let total = 450
    var expected: [String: UsageStore.FileStamp] = [:]
    let pad = String(repeating: "a", count: 96)
    for i in 0..<total {
        let file = root.appendingPathComponent(String(format: "session_%04d_%@.jsonl", i, pad))
        try Data("\(i)\n".utf8).write(to: file)
        let stamp = try #require(UsageStore.stamp(file.path))
        expected[file.path] = stamp
    }

    var visited: [String: UsageStore.FileStamp] = [:]
    try UsageStore.walkJSONL(root.path) { path, stamp in
        visited[path] = stamp
    }
    #expect(visited.count == total)
    #expect(visited == expected)
}

// MARK: - 2. Batch ingestion, negative deltas, read-only open, stats SQL filter

@Test func batchIngestMatchesSingleFileAcross200FileBoundaryAndDuplicates() async throws {
    let root = try makeTempDir("batch-200")
    defer { try? FileManager.default.removeItem(at: root) }
    let projects = root.appendingPathComponent("projects", isDirectory: true)
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)

    // 225 files spans 2 batches (200 + 25), with duplicates and streaming revisions across batches.
    let fileCount = 225
    for i in 0..<fileCount {
        let day = i % 2 == 0 ? "2026-10-14" : "2026-10-15"
        let model = i % 3 == 0 ? "claude-opus-4-5" : "claude-sonnet-4-5"
        let msgID = "m-\(i)"
        var lines = [
            assistantJSON(id: msgID, ts: "\(day)T10:00:00.000Z", model: model, input: 100, output: 10, cr: 1000, tools: [("t-\(i)-1", "Read")]),
            assistantJSON(id: msgID, ts: "\(day)T10:00:02.000Z", model: model, input: 100, output: 50, cr: 1000, tools: [("t-\(i)-2", "Edit")]),
        ]
        // Every 50th file re-emits an earlier message as a resumed copy (with equal or higher output).
        if i >= 50 && i % 50 == 0 {
            let prev = i - 50
            let prevDay = prev % 2 == 0 ? "2026-10-14" : "2026-10-15"
            let prevModel = prev % 3 == 0 ? "claude-opus-4-5" : "claude-sonnet-4-5"
            lines.append(assistantJSON(id: "m-\(prev)", ts: "\(prevDay)T10:00:05.000Z", model: prevModel, input: 100, output: 80, cr: 1000))
        }
        let url = projects.appendingPathComponent(String(format: "f_%03d.jsonl", i))
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_000 + Double(i))], ofItemAtPath: url.path)
    }

    let store = try UsageStore(path: root.appendingPathComponent("usage.sqlite"))
    let first = try await store.ingestClaude(roots: [projects])
    #expect(first.filesScanned == fileCount)
    #expect(first.recordsAdded == fileCount)

    // Incremental no-change run must scan 0 files.
    let second = try await store.ingestClaude(roots: [projects])
    #expect(second.filesScanned == 0)
    #expect(second.bytesRead == 0)
    #expect(second.recordsAdded == 0)

    // Verify totals: 225 messages, 4 of them upgraded from output 50 -> 80 (+30 each).
    let daily = try await store.daily(since: "0000")
    let totalOutput = daily.reduce(Int64(0)) { $0 + $1.tokens.output }
    let totalInput = daily.reduce(Int64(0)) { $0 + $1.tokens.input }
    #expect(totalInput == Int64(fileCount) * 100)
    #expect(totalOutput == Int64(fileCount) * 50 + 4 * 30)

    let allStats = try await store.stats(since: "0000")
    let totalResponses = allStats.filter { $0.key == StatKey.responses }.reduce(Int64(0)) { $0 + $1.value }
    let totalParallel = allStats.filter { $0.key == StatKey.parallel }.reduce(Int64(0)) { $0 + $1.value }
    #expect(totalResponses == Int64(fileCount))
    #expect(totalParallel == Int64(fileCount))

    // Verify SQL-filtered stats(since:provider:keyPrefix:) matches in-memory filter identically.
    for prefix in [StatKey.toolPrefix, StatKey.hourPrefix, StatKey.hourTokensPrefix, "parallel", ""] {
        let sqlFiltered = try await store.stats(since: "2026-10-14", provider: .claude, keyPrefix: prefix)
        let memFiltered = allStats.filter {
            $0.day >= "2026-10-14" && $0.provider == .claude && (prefix.isEmpty || $0.key.hasPrefix(prefix))
        }
        #expect(sqlFiltered == memFiltered)
    }
    #expect(try await store.stats(since: "0000", provider: .antigravity).isEmpty)
    #expect(try await store.stats(since: "0000", keyPrefix: "zzz.none").isEmpty)
}

@Test func negativeDeltasContextPeakDropAndZeroRowCleanupInSameBatch() async throws {
    let root = try makeTempDir("neg-delta")
    defer { try? FileManager.default.removeItem(at: root) }
    let projects = root.appendingPathComponent("projects", isDirectory: true)
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)

    // File 1: preliminary message m1 with high context (250k -> 200k band!) and an advisor call on opus.
    // File 2 (in the SAME batch!): final copy of m1 with LOWER context (150k -> 100k band!) and NO advisor call.
    // File 3: another message m2 with context 180k (so m1's drop should leave context.max = 180k, NOT 250k!).
    let f1 = projects.appendingPathComponent("01.jsonl")
    let f2 = projects.appendingPathComponent("02.jsonl")
    let f3 = projects.appendingPathComponent("03.jsonl")

    let line1 = assistantJSON(
        id: "m1", ts: "2026-10-15T10:00:00.000Z", model: "claude-sonnet-4-5",
        input: 50_000, output: 1, cr: 200_000,
        advisors: [("claude-opus-4-5", 10_000, 200, 200_000)])
    let line2 = assistantJSON(
        id: "m2", ts: "2026-10-15T10:01:00.000Z", model: "claude-sonnet-4-5",
        input: 30_000, output: 20, cr: 150_000)
    let line3 = assistantJSON(
        id: "m1", ts: "2026-10-15T10:00:05.000Z", model: "claude-sonnet-4-5",
        input: 20_000, output: 500, cr: 130_000,
        advisors: [])

    try (line1 + "\n").write(to: f1, atomically: true, encoding: .utf8)
    try (line2 + "\n").write(to: f2, atomically: true, encoding: .utf8)
    try (line3 + "\n").write(to: f3, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_001)], ofItemAtPath: f1.path)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_002)], ofItemAtPath: f2.path)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_003)], ofItemAtPath: f3.path)

    let store = try UsageStore(path: root.appendingPathComponent("usage.sqlite"))
    try await store.ingestClaude(roots: [projects])

    let daily = try await store.daily(since: "0000")
    // Removed advisor's zero-token claude-opus-4-5 row must have been cleaned up!
    #expect(daily.count == 1)
    let row = try #require(daily.first)
    #expect(row.model == "claude-sonnet-4-5")
    #expect(row.tokens == TokenCounts(input: 50_000, output: 520, cacheRead: 280_000))
    // 200k band row must be cleaned up (only 100k band remains for m1=150k and m2=180k).
    #expect(row.long[200_000] == nil)
    #expect(row.long[100_000] == TokenCounts(input: 50_000, output: 520, cacheRead: 280_000))

    let ctxMax = try await store.stats(since: "0000").first { $0.key == StatKey.contextMax }?.value
    #expect(ctxMax == 180_000)
}

@Test func readOnlyOpenDoesNotBlockOnConcurrentWriterAndPreservesWAL() throws {
    let dir = try makeTempDir("ro-open")
    defer { try? FileManager.default.removeItem(at: dir) }
    let dbURL = dir.appendingPathComponent("usage.sqlite")

    _ = try UsageStore(path: dbURL)

    // Hold a write lock indefinitely while opening a second UsageStore on the initialized DB.
    let writer = try SQLiteDB(path: dbURL.path)
    try writer.exec("BEGIN IMMEDIATE")
    defer { try? writer.exec("ROLLBACK") }

    let start = Date()
    let reader = try UsageStore(path: dbURL)
    let elapsed = Date().timeIntervalSince(start)
    // Must not wait for the 5s busy_timeout because journal_mode is already WAL and user_version is current.
    #expect(elapsed < 1.0)
    _ = reader

    let mode = try writer.queryOne("PRAGMA journal_mode") { SQLiteDB.columnText($0, 0) }
    let version = try writer.queryOne("PRAGMA user_version") { SQLiteDB.columnInt($0, 0) }
    #expect(mode?.lowercased() == "wal")
    #expect(version == 3)
}

// MARK: - 3. MessageStats & ClaudeLogParser.Session fast JSON parity

@Test func messageStatsFastJSONMatchesFoundationBothDirections() throws {
    let samples: [MessageStats] = [
        MessageStats(t: [:], s: 0, e: 0, r: nil, p: nil, h: nil),
        MessageStats(
            t: [
                "tool_\"quote\"\\slash": "Bash",
                "line\nbreak\t\r\u{0008}\u{000C}\u{0001}": "MCP",
                "unicode-日本語-🚀": "Edit",
            ],
            s: 1_790_000_000_123,
            e: 1_790_000_012_456,
            r: 1_790_000_000_000,
            p: -500,
            h: 23),
        MessageStats(t: ["a": "Read"], s: Int64.min, e: Int64.max, r: 0, p: nil, h: 0),
    ]

    for sample in samples {
        // Fast encode -> valid JSON object -> Fast decode
        let fastEncoded = sample.encoded
        let fastData = Data(fastEncoded.utf8)
        let jsonObj = try #require(try JSONSerialization.jsonObject(with: fastData) as? [String: Any])
        #expect(jsonObj["t"] as? [String: String] == sample.t)
        #expect((jsonObj["s"] as? NSNumber)?.int64Value == sample.s)
        #expect((jsonObj["e"] as? NSNumber)?.int64Value == sample.e)
        #expect((jsonObj["r"] as? NSNumber)?.int64Value == sample.r)
        #expect((jsonObj["p"] as? NSNumber)?.int64Value == sample.p)
        #expect((jsonObj["h"] as? NSNumber)?.intValue == sample.h)

        let roundTrip = fastData.withUnsafeBytes { MessageStats.decode(from: $0) }
        #expect(roundTrip == sample)
    }

    // Explicit nulls for optionals + unknown extra fields must decode cleanly.
    let withNulls = #"{"t":{"k":"v"},"s":10,"e":20,"r":null,"p":null,"h":null,"extra":[1,2,3]}"#
    let decodedNulls = Data(withNulls.utf8).withUnsafeBytes { MessageStats.decode(from: $0) }
    #expect(decodedNulls == MessageStats(t: ["k": "v"], s: 10, e: 20, r: nil, p: nil, h: nil))

    // Invalid / missing required fields / wrong types must return nil.
    let badInputs = [
        "",
        "[]",
        #"{"s":1,"e":2}"#,
        #"{"t":{},"s":1}"#,
        #"{"t":{"a":1},"s":1,"e":2}"#,
        #"{"t":{},"s":true,"e":2}"#,
        #"{"t":{},"s":1.5,"e":2}"#,
        #"{"t":{},"s":1,"e":2,"r":"bad"}"#,
    ]
    for bad in badInputs {
        #expect(Data(bad.utf8).withUnsafeBytes { MessageStats.decode(from: $0) } == nil)
    }
}

@Test func sessionFastJSONMatchesFoundationBothDirections() throws {
    var populated = ClaudeLogParser.Session(subagentFile: true)
    populated.lastUser = Date(timeIntervalSinceReferenceDate: 812_345_678.125)
    populated.lastUserWasPrompt = true
    populated.lastAssistant = Date(timeIntervalSinceReferenceDate: 812_345_680.5)
    populated.current = #"msg_"quoted"\id"#
    populated.currentRequest = Date(timeIntervalSinceReferenceDate: 812_345_678.125)
    populated.currentStepStart = Date(timeIntervalSinceReferenceDate: 812_345_670.0)
    populated.model = "claude-opus-4-5"
    populated.unanswered = ClaudeLogParser.Session.Prompt(
        id: "prompt\nline\"1\"",
        at: Date(timeIntervalSinceReferenceDate: 812_345_690.25))
    populated.pendingEdits = ["call\\1": "claude-opus-4-5", "call\"2\"": "claude-sonnet-4-5"]

    let samples: [ClaudeLogParser.Session] = [
        ClaudeLogParser.Session(subagentFile: false),
        ClaudeLogParser.Session(subagentFile: true),
        populated,
    ]

    for sample in samples {
        let fastJSON = sample.encodeJSON()
        let fastData = Data(fastJSON.utf8)
        let jsonObj = try #require(try JSONSerialization.jsonObject(with: fastData) as? [String: Any])
        #expect(jsonObj["subagentFile"] as? Bool == sample.subagentFile)
        #expect(jsonObj["lastUserWasPrompt"] as? Bool == sample.lastUserWasPrompt)
        #expect(jsonObj["current"] as? String == sample.current)
        #expect(jsonObj["model"] as? String == sample.model)
        #expect(jsonObj["pendingEdits"] as? [String: String] == sample.pendingEdits)

        let fastRoundTrip = fastData.withUnsafeBytes { ClaudeLogParser.Session.decodeJSON($0) }
        #expect(fastRoundTrip == sample)
    }

    // Missing required Bool fields or wrong types must fail decoding.
    let invalid = [
        "{}",
        #"{"lastUserWasPrompt":false}"#,
        #"{"subagentFile":false}"#,
        #"{"lastUserWasPrompt":"no","subagentFile":false}"#,
        #"{"lastUserWasPrompt":false,"subagentFile":false,"unanswered":{"id":"x"}}"#,
        #"{"lastUserWasPrompt":false,"subagentFile":false,"pendingEdits":{"a":123}}"#,
    ]
    for bad in invalid {
        #expect(Data(bad.utf8).withUnsafeBytes { ClaudeLogParser.Session.decodeJSON($0) } == nil)
    }
}

// MARK: - 4. PriceTable.parse streaming JSONScanner parity

@Test func streamingPriceTableParsesLargeMultiProviderFeedAndEdgeCases() throws {
    // Build a 60-provider feed (~1.5 MB) with 58 unrelated providers that must be skipped cleanly.
    var parts: [String] = ["{"]
    let junkModel = #"{"name":"Model","attachment":true,"reasoning":false,"limit":{"context":128000,"output":8192},"cost":{"input":1.5,"output":6.0}}"#
    let junkModels = (0..<160).map { j in #""m\#(j)":\#(junkModel)"# }.joined(separator: ",")
    for i in 0..<58 {
        parts.append(#""other-provider-\#(i)":{"id":"p\#(i)","name":"Provider \#(i)","models":{\#(junkModels)},"arr":[1,2,"str\"esc",{"nested":true}]},"#)
    }
    parts.append("""
    "anthropic":{"name":"Anthropic","models":{
      "claude-opus-4-6":{"name":"Opus","cost":{"input":15,"output":75,"cache_read":1.5,"cache_write":18.75,
        "tiers":[
          {"tier":{"type":"batch","size":"ignored-for-non-context"},"input":"ignored"},
          {"tier":{"type":"context","size":400000},"input":30,"output":150,"cache_read":3.0,"cache_write":null},
          {"tier":{"type":"context","size":200000.0},"input":20,"output":100}
        ],
        "context_over_200k":"ignored-when-tiers-present"}},
      "claude-sonnet-4":{"cost":{"input":3,"output":15,"tiers":[{"tier":{"type":"batch"}}],"context_over_200k":{"input":6,"output":22.5,"cache_read":0.6}}},
      "claude-dup":{"cost":{"input":"bad","input":2.5,"output":10}},
      "claude-null-cache":{"cost":{"input":1,"output":2,"cache_read":null,"cache_write":null}},
      "claude-bad-tier":{"cost":{"input":1,"output":2,"tiers":null}},
      "claude-bad-over":{"cost":{"input":1,"output":2,"context_over_200k":null}},
      "claude-no-cost":{"name":"Free"}
    }},
    "google":{"models":{
      "Gemini-4-Neon":{"cost":{"input":0.001,"output":0.002,"cache_read":0.0001}},
      "bad-model":{"cost":{"input":true,"output":5}}
    }}
    }
    """)
    let data = Data(parts.joined().utf8)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let table = try PriceTable.parse(data, fetchedAt: now)

    #expect(table.fetchedAt == now)
    let opus = try #require(table.price(provider: .claude, model: "claude-opus-4-6"))
    #expect(opus.input == 15)
    #expect(opus.output == 75)
    #expect(opus.cacheRead == 1.5)
    #expect(opus.cacheWrite == 18.75)
    // Tiers must be sorted smallest size first!
    #expect(opus.tiers?.map(\.size) == [200_000, 400_000])
    #expect(opus.tiers?[0].price == ModelPrice(input: 20, output: 100))
    #expect(opus.tiers?[1].price == ModelPrice(input: 30, output: 150, cacheRead: 3.0, cacheWrite: nil))

    let sonnet = try #require(table.price(provider: .claude, model: "claude-sonnet-4"))
    #expect(sonnet.tiers?.count == 1)
    #expect(sonnet.tiers?[0].size == 200_000)
    #expect(sonnet.tiers?[0].price == ModelPrice(input: 6, output: 22.5, cacheRead: 0.6))

    #expect(table.price(provider: .claude, model: "claude-dup")?.input == 2.5)
    #expect(table.price(provider: .claude, model: "claude-null-cache") == ModelPrice(input: 1, output: 2))
    #expect(table.price(provider: .claude, model: "claude-bad-tier") == nil)
    #expect(table.price(provider: .claude, model: "claude-bad-over") == nil)
    #expect(table.price(provider: .claude, model: "claude-no-cost") == nil)

    let gemini = try #require(table.price(provider: .antigravity, model: "gemini-4-neon"))
    #expect(abs(gemini.input - 0.001) < 1e-12)
    #expect(abs(gemini.output - 0.002) < 1e-12)
    #expect(table.price(provider: .antigravity, model: "bad-model") == nil)

    // Trailing garbage or non-object root must throw.
    #expect(throws: ProviderError.self) { try PriceTable.parse(Data("[]".utf8), fetchedAt: nil) }
    #expect(throws: ProviderError.self) { try PriceTable.parse(Data(#"{"anthropic":{"models":{"m":{"cost":{"input":1,"output":2}}}}} trailing"#.utf8), fetchedAt: nil) }
}

// MARK: - 5. Limits API streaming parsers parity

@Test func claudeDecodeUsageHandlesLossyAndValidPayloads() throws {
    let now = Date(timeIntervalSince1970: 1_790_000_000)

    let valid = try ClaudeUsageAPI.decodeUsage(Data(#"""
    {"five_hour":{"utilization":12.5,"resets_at":"2025-12-25T12:00:00.000Z"},
     "seven_day":{"utilization":30,"resets_at":"2025-12-31T00:00:00.000Z"},
     "seven_day_sonnet":{"utilization":5},
     "extra_usage":{"is_enabled":true,"monthly_limit":2050,"used_credits":325,"currency":"EUR"}}
    """#.utf8))
    let validSnap = ClaudeUsageAPI.snapshot(from: valid, plan: "Max", now: now)
    #expect(valid.hasKnownField)
    #expect(validSnap.windows.map(\.id) == ["session", "weekly", "sonnet-weekly"])
    #expect(validSnap.windows.map(\.usedPercent) == [12.5, 30, 5])
    #expect(validSnap.extraUsage == ExtraUsageSpend(used: 3.25, limit: 20.5, currency: "EUR"))

    let lossy = try ClaudeUsageAPI.decodeUsage(Data(#"""
    {"five_hour":{"utilization":"wrong-type"},
     "seven_day":null,
     "seven_day_opus":{"utilization":42.25,"resets_at":"2026-11-04T20:59:00Z"},
     "extra_usage":{"is_enabled":"yes","used_credits":100},
     "limits":[
       {"kind":"weekly_scoped","percent":33,"resets_at":"2026-11-04T20:59:00Z","scope":{"model":{"id":null,"display_name":"Fable"}}},
       {"kind":"weekly_scoped","percent":"not-a-number","scope":{"model":{"display_name":"Broken"}}},
       42,
       {"kind":"weekly_scoped","percent":10,"scope":{"model":{"id":"all-models","display_name":"All models"}}},
       {"kind":"weekly_scoped","percent":77.5,"scope":{"model":{"id":"sonnet-4","display_name":"  "}}}
     ],
     "unknown_extra":{"nested":[1,true,null]}}
    """#.utf8))
    let lossySnap = ClaudeUsageAPI.snapshot(from: lossy, plan: "Max", now: now)
    #expect(lossy.hasKnownField)
    #expect(lossy.fiveHour == nil)
    #expect(lossy.extraUsage == nil)
    #expect(lossySnap.windows.map(\.id) == ["fable-weekly", "sonnet-4-weekly"])
    #expect(lossySnap.windows.map(\.usedPercent) == [33, 77.5])
    #expect(lossySnap.extraUsage == nil)

    let badTypes = try ClaudeUsageAPI.decodeUsage(Data(#"{"limits":"not-an-array","five_hour":123}"#.utf8))
    #expect(badTypes.hasKnownField)
    #expect(badTypes.fiveHour == nil)
    #expect(badTypes.limits == nil)
    #expect(ClaudeUsageAPI.snapshot(from: badTypes, plan: "Max", now: now).windows.isEmpty)

    for malformed in ["", "[]", #"{"five_hour":}"#, #"{"five_hour":{}} extra"#] {
        #expect(throws: ProviderError.self) { try ClaudeUsageAPI.decodeUsage(Data(malformed.utf8)) }
    }
}

@Test func antigravityStreamingSnapshotHandlesEdgeCasesAndErrors() throws {
    let valid = #"""
    {"status":"SUCCESS","response":"ok","extra":[1,2,3],"command":{"name":"usage","data":{"groups":[
      {"name":"Claude and GPT models","buckets":[
        {"id":"3p-5h","window":"5h","remaining_fraction":0.4,"reset_time":"2026-09-30T16:50:26Z"},
        {"id":"skip-no-fraction","window":"weekly"}
      ]},
      {"name":"Gemini Models","buckets":[
        {"id":"g-custom","window":"custom","remaining_fraction":0.1},
        {"id":"g-5h","window":"5h","remaining_fraction":0.75,"reset_time":null}
      ]}
    ]}}}
    """#
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let snap = try AntigravityCLI.snapshot(fromUsageReport: Data(valid.utf8), now: now)
    #expect(snap.windows.map(\.id) == ["session", "g-custom", "third-party-session"])
    #expect(snap.windows[0].usedPercent == 25)
    #expect(snap.windows[1].usedPercent == 90)
    #expect(snap.windows[2].usedPercent == 60)

    // Missing required group.name or wrong types must fail like JSONDecoder.
    let missingGroupName = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[]}]}}}"#
    #expect(throws: ProviderError.self) { try AntigravityCLI.snapshot(fromUsageReport: Data(missingGroupName.utf8)) }

    let wrongType = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini","buckets":[{"remaining_fraction":true}]}]}}}"#
    #expect(throws: ProviderError.self) { try AntigravityCLI.snapshot(fromUsageReport: Data(wrongType.utf8)) }

    let authError = #"{"status":"FAILED","response":"Invalid credential; please log in again"}"#
    #expect(throws: ProviderError.loginExpired) { try AntigravityCLI.snapshot(fromUsageReport: Data(authError.utf8)) }
}

@Test func geminiAppStreamingWindowsHandlesPrecedenceMultiChunkAndErrors() throws {
    // `if_can_see_usage_limits` must win over `rpcs` even when `rpcs` appears earlier in the JSON object.
    let precedence = """
    )]}'
    [{"hasNext":true},{"data":{"viewer":{
      "rpcs":{"getUsageInfo":{"pools":[{"poolType":"GXU_WEEKLY","percentageUsed":0.99}]}},
      "if_can_see_usage_limits":{"rpcs":{"getUsageInfo":{"pools":[
        {"poolType":"GXU_WEEKLY","percentageUsed":0.25,"gxu":{"windowRefreshesAt":"2026-01-08T00:00:00Z"}},
        {"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.5}
      ]}}}
    }}}]
    """
    let wins = try #require(try GeminiAppAPI.windows(from: Data(precedence.utf8)))
    #expect(wins.map(\.id) == ["session", "weekly"])
    #expect(wins.map(\.usedPercent) == [50, 25])
    #expect(wins[1].resetsAt == parseISODate("2026-01-08T00:00:00Z"))

    // Signed-out HTML with leading whitespace after XSSI prefix returns nil.
    #expect(try GeminiAppAPI.windows(from: Data(")]}'\n   \t <html>login</html>".utf8)) == nil)

    // Non-object chunk in root array or non-array pools or trailing garbage must throw.
    #expect(throws: ProviderError.self) { try GeminiAppAPI.windows(from: Data(#"[123]"#.utf8)) }
    #expect(throws: ProviderError.self) { try GeminiAppAPI.windows(from: Data(#"[{"data":{"viewer":{"rpcs":{"getUsageInfo":{"pools":"bad"}}}}}]"#.utf8)) }
    #expect(throws: ProviderError.self) { try GeminiAppAPI.windows(from: Data(#"[{"data":{"viewer":{}}}] trailing"#.utf8)) }
}

@Test func streamingParsersAcceptLeadingUTF8BOM() throws {
    let bom = Data([0xEF, 0xBB, 0xBF])
    let now = Date(timeIntervalSince1970: 1_790_000_000)

    let claude = bom + Data(#"{"five_hour":{"utilization":42.5,"resets_at":"2026-09-30T16:50:26Z"}}"#.utf8)
    let claudeResp = try ClaudeUsageAPI.decodeUsage(claude)
    #expect(claudeResp.fiveHour?.utilization == 42.5)

    let agy = bom + Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":0.8}]}]}}}"#.utf8)
    let agySnap = try AntigravityCLI.snapshot(fromUsageReport: agy, now: now)
    #expect(agySnap.windows.count == 1)

    let prices = bom + Data(#"{"anthropic":{"models":{"claude-opus-4-6":{"cost":{"input":5,"output":25}}}}}"#.utf8)
    let table = try PriceTable.parse(prices, fetchedAt: now)
    #expect(table.prices[.claude]?["claude-opus-4-6"]?.input == 5)

    let gemini = bom + Data(#"[{"data":{"viewer":{"rpcs":{"getUsageInfo":{"pools":[{"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.4}]}}}}}]"#.utf8)
    let gWins = try #require(try GeminiAppAPI.windows(from: gemini))
    #expect(gWins.count == 1 && gWins[0].usedPercent == 40)
}

@Test func walkJSONLDoesNotFollowSymlinkedRoot() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("headroom-symlink-root-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: base) }
    let realDir = base.appendingPathComponent("real")
    let linkDir = base.appendingPathComponent("link")
    try fm.createDirectory(at: realDir, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: realDir.appendingPathComponent("a.jsonl"))
    try fm.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

    var visited: [String] = []
    try UsageStore.walkJSONL(linkDir.path) { path, _ in visited.append(path) }
    #expect(visited.isEmpty)
}

@Test func statBatchAddNewMessageMatchesContributionsExactly() {
    let stats = MessageStats(
        t: ["t1": "Read", "t2": "Bash", "t3": "Read"],
        s: 1_790_000_000_000,
        e: 1_790_000_004_000,
        r: 1_790_000_001_000,
        p: 1_790_000_002_000,
        h: 14
    )
    let tokens = TokenCounts(input: 500, output: 120, cacheWrite: 200, cacheRead: 1000)

    var batch = StatBatch()
    batch.addNewMessage(day: "2026-09-25", provider: .claude, model: "claude-opus-4-6", stats: stats, tokens: tokens)

    let ref = stats.contributions(tokens: tokens)
    let gotSums = Dictionary(uniqueKeysWithValues: batch.sums.map { ($0.key.key, $0.value) })
    #expect(gotSums == ref)
    let maxSlot = StatBatch.Slot(day: "2026-09-25", provider: .claude, model: "claude-opus-4-6", key: StatKey.contextMax)
    #expect(batch.maxima[maxSlot] == tokens.context)
}

@Test func iterativeSkipValueValidatesContainersTrailingCommasAndMaxDepth() {
    let valid: [String] = [
        "{}",
        "[]",
        #"{"a":1,"b":[true,false,null,{"c":"hello\"world","d":[{},[]]}]}"#,
        String(repeating: "[", count: JSONScanner.maxDepth - 1) + "42" + String(repeating: "]", count: JSONScanner.maxDepth - 1),
    ]
    for s in valid {
        let data = Data(s.utf8)
        let ok = data.withUnsafeBytes { buf -> Bool in
            guard var sc = JSONScanner(buf) else { return false }
            return sc.skipValue(depth: 0) && sc.isAtEndAfterWhitespace()
        }
        #expect(ok, "Expected valid JSON to skip: \(s)")
    }

    let invalid: [String] = [
        "{,}",
        "[,]",
        #"{"a":1,}"#,
        "[1,]",
        #"{"a" 1}"#,
        #"{"a":}"#,
        "[1, 2}",
        #"{"a": [1, 2]}"# + "!",
        String(repeating: "[", count: JSONScanner.maxDepth) + String(repeating: "]", count: JSONScanner.maxDepth),
    ]
    for s in invalid {
        let data = Data(s.utf8)
        let ok = data.withUnsafeBytes { buf -> Bool in
            guard var sc = JSONScanner(buf) else { return false }
            return sc.skipValue(depth: 0) && sc.isAtEndAfterWhitespace()
        }
        #expect(!ok, "Expected invalid JSON to fail skip: \(s)")
    }
}
