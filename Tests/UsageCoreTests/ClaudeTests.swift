import CommonCrypto
import Foundation
@testable import UsageCore
import Testing

// MARK: Provider metadata

@Test func providerMetadataMatchesSpec() {
    #expect(ProviderID.allCases == [.claude, .codex, .gemini, .antigravity, .cursor, .copilot, .grok])
    #expect(ProviderID.claude.displayName == "Claude")
    #expect(ProviderID.claude.cliCommand == "claude")
    #expect(ProviderID.claude.hasActivity)
    #expect(ProviderID.codex.displayName == "Codex")
    #expect(ProviderID.codex.cliCommand == "codex")
    #expect(ProviderID.codex.loginHint == "run `codex` once to refresh")
    #expect(ProviderID.gemini.displayName == "Gemini")
    #expect(ProviderID.gemini.cliCommand == nil)
    #expect(ProviderID.gemini.loginHint == "sign in at gemini.google.com")
    #expect(!ProviderID.gemini.hasActivity)
    #expect(ProviderID.antigravity.displayName == "Antigravity")
    #expect(ProviderID.antigravity.cliCommand == "agy")
    #expect(!ProviderID.antigravity.hasActivity)
    #expect(ProviderID.cursor.displayName == "Grok Build")
    #expect(ProviderID.cursor.cliCommand == nil)
    #expect(ProviderID.cursor.signInCommand == nil)
    #expect(ProviderID.cursor.loginHint == "open Grok Build or sign in at cursor.com")
    #expect(!ProviderID.cursor.hasActivity)
    #expect(ProviderID.copilot.displayName == "Copilot")
    #expect(ProviderID.copilot.cliCommand == "copilot")
    #expect(ProviderID.copilot.loginHint == "run `copilot login` or `gh auth login`")
    #expect(!ProviderID.copilot.hasActivity)
    #expect(ProviderID.grok.displayName == "Grok Build")
    #expect(ProviderID.grok.cliCommand == "grok")
    #expect(ProviderID.grok.loginHint == "run `grok` once to refresh, or `grok login`")
    #expect(!ProviderID.grok.hasActivity)
}

// MARK: Claude transcripts

private func assistant(id: String, ts: String = "2026-09-25T10:00:00.000Z", model: String = "claude-opus-5",
                       input: Int, output: Int, cw: Int = 0, cr: Int = 0) -> String
{
    """
    {"type":"assistant","timestamp":"\(ts)","message":{"id":"\(id)","model":"\(model)","usage":{"input_tokens":\(input),"output_tokens":\(output),"cache_creation_input_tokens":\(cw),"cache_read_input_tokens":\(cr)}}}
    """
}

@Test func parsesAssistantUsage() {
    let line = assistant(id: "msg_1", input: 10, output: 20, cw: 30, cr: 40)
    let entry = Data(line.utf8).withUnsafeBytes { ClaudeLogParser.parse(line: $0) }
    #expect(entry?.messageID == "msg_1")
    #expect(entry?.record.tokens == TokenCounts(input: 10, output: 20, cacheWrite: 30, cacheRead: 40))
}

@Test func skipsSyntheticAndNonAssistant() {
    let synthetic = assistant(id: "m", model: "<synthetic>", input: 0, output: 0)
    let user = #"{"type":"user","message":{"id":"u"}}"#
    for line in [synthetic, user] {
        #expect(Data(line.utf8).withUnsafeBytes { ClaudeLogParser.parse(line: $0) } == nil)
    }
}

@Test func stringFieldUnescapes() {
    let data = Data(#"{"cwd":"/Users/a \"b\"/c","model":"x"}"#.utf8)
    #expect(ClaudeLogParser.stringField("cwd", in: data) == #"/Users/a "b"/c"#)
}

private func tempRoot() throws -> (URL, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let projects = dir.appendingPathComponent("projects/p")
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
    return (dir, projects)
}

@Test func streamingCopiesCountOnceWithFinalUsage() async throws {
    let (dir, projects) = try tempRoot()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = projects.appendingPathComponent("s1.jsonl")
    // Three streamed copies of one message: zero, partial, final.
    try [assistant(id: "msg_a", input: 0, output: 0),
         assistant(id: "msg_a", input: 5, output: 1, cr: 100),
         assistant(id: "msg_a", input: 5, output: 42, cr: 100)].joined(separator: "\n").appending("\n")
        .write(to: file, atomically: true, encoding: .utf8)

    let store = try UsageStore(path: dir.appendingPathComponent("db.sqlite"))
    try await store.ingestClaude(roots: [dir.appendingPathComponent("projects")])
    let rows = try await store.daily(since: "2026-01-01")
    #expect(rows.count == 1)
    #expect(rows[0].tokens == TokenCounts(input: 5, output: 42, cacheWrite: 0, cacheRead: 100))
}

@Test func duplicateAcrossFilesAndLaterGrowthReplaces() async throws {
    let (dir, projects) = try tempRoot()
    defer { try? FileManager.default.removeItem(at: dir) }
    let a = projects.appendingPathComponent("a.jsonl")
    let b = projects.appendingPathComponent("b.jsonl")
    try (assistant(id: "msg_x", input: 5, output: 10) + "\n").write(to: a, atomically: true, encoding: .utf8)
    // A resumed session copies the message into another transcript.
    try (assistant(id: "msg_x", input: 5, output: 10) + "\n").write(to: b, atomically: true, encoding: .utf8)

    let store = try UsageStore(path: dir.appendingPathComponent("db.sqlite"))
    let root = dir.appendingPathComponent("projects")
    try await store.ingestClaude(roots: [root])
    var rows = try await store.daily(since: "2026-01-01")
    #expect(rows.map(\.tokens.output) == [10])

    // The streamed message finishes in a later ingest: its count is replaced, not added.
    let h = try FileHandle(forWritingTo: a)
    try h.seekToEnd()
    try h.write(contentsOf: Data((assistant(id: "msg_x", input: 5, output: 99) + "\n").utf8))
    try h.close()
    try await store.ingestClaude(roots: [root])
    rows = try await store.daily(since: "2026-01-01")
    #expect(rows.map(\.tokens.output) == [99])
    #expect(rows.map(\.tokens.input) == [5])
}

@Test func pruningDropsOldMessageIDsButKeepsTotals() async throws {
    let (dir, projects) = try tempRoot()
    defer { try? FileManager.default.removeItem(at: dir) }
    try [assistant(id: "msg_old", ts: "2026-01-10T10:00:00.000Z", input: 1, output: 7),
         assistant(id: "msg_new", ts: "2026-09-25T10:00:00.000Z", input: 1, output: 3)].joined(separator: "\n").appending("\n")
        .write(to: projects.appendingPathComponent("s.jsonl"), atomically: true, encoding: .utf8)

    let store = try UsageStore(path: dir.appendingPathComponent("db.sqlite"))
    try await store.ingestClaude(roots: [projects])
    let before = try await store.daily(since: "2026-01-01").map(\.tokens.output).sorted()

    let now = ISO8601DateFormatter().date(from: "2026-10-01T12:00:00Z")!
    #expect(try await store.pruneClaudeMessages(now: now) == 1)
    #expect(try await store.pruneClaudeMessages(now: now) == 0)
    #expect(try await store.daily(since: "2026-01-01").map(\.tokens.output).sorted() == before)
}

// MARK: Claude API mapping

@Test func mapsClaudeUsage() throws {
    let json = Data(#"""
    {"five_hour":{"utilization":12.5,"resets_at":"2025-12-25T12:00:00.000Z"},
     "seven_day":{"utilization":30,"resets_at":"2025-12-31T00:00:00.000Z"},
     "seven_day_sonnet":{"utilization":5},
     "extra_usage":{"is_enabled":true,"monthly_limit":2050,"used_credits":325}}
    """#.utf8)
    let usage = try ClaudeUsageAPI.decodeUsage(json)
    let s = ClaudeUsageAPI.snapshot(from: usage, plan: "Max 5x")
    #expect(s.windows.map(\.id) == ["session", "weekly", "sonnet-weekly"])
    #expect(s.windows[0].remainingPercent == 87.5)
    #expect(s.windows[0].kind == .session)
    #expect(s.windows[2].isModelSpecific)
    #expect(s.extraUsage == ExtraUsageSpend(used: 3.25, limit: 20.5, currency: "USD"))
}

@Test func mapsScopedLimits() throws {
    let json = Data(#"""
    {"five_hour":{"utilization":1,"resets_at":"2025-12-25T12:00:00Z"},
     "seven_day_opus":{"utilization":50},
     "limits":[{"kind":"weekly_scoped","group":"weekly","percent":40,"resets_at":"2025-12-31T00:00:00Z","scope":{"model":{"display_name":"Fable"}}}]}
    """#.utf8)
    let usage = try ClaudeUsageAPI.decodeUsage(json)
    let s = ClaudeUsageAPI.snapshot(from: usage, plan: nil)
    #expect(s.windows.map(\.title) == ["5-hour", "Fable Weekly"])
}

@Test func keepsScopedLimitsReportedInactive() throws {
    let json = Data(#"""
    {"five_hour":{"utilization":39,"resets_at":"2026-11-04T13:09:00Z"},
     "seven_day_opus":null, "seven_day_sonnet":null,
     "limits":[
      {"kind":"session","group":"session","percent":39,"resets_at":"2026-11-04T13:09:00Z","scope":null,"is_active":true},
      {"kind":"weekly_scoped","group":"weekly","percent":12,"resets_at":"2026-11-04T20:59:00Z",
       "scope":{"model":{"id":"claude-all-models","display_name":"All models"},"surface":null},"is_active":false},
      {"kind":"weekly_scoped","group":"weekly","percent":33,"resets_at":"2026-11-04T20:59:00Z",
       "scope":{"model":{"id":null,"display_name":"Fable"},"surface":null},"is_active":false},
      {"kind":"weekly_scoped","group":"weekly","percent":34,"scope":{"model":{"display_name":"Fable"}}},
      {"kind":"daily_scoped","group":"daily","percent":50,"scope":{"model":{"display_name":"Opus"}}}]}
    """#.utf8)
    let usage = try ClaudeUsageAPI.decodeUsage(json)
    let s = ClaudeUsageAPI.snapshot(from: usage, plan: "Enterprise")
    #expect(s.windows.map(\.id) == ["session", "fable-weekly"])
    #expect(s.windows[1].usedPercent == 33)
    #expect(s.windows[1].isModelSpecific)
}

@Test func aChangedClaudeFormatIsNotABlankReading() throws {
    func windows(_ json: String) throws -> [String] {
        let usage = try ClaudeUsageAPI.decodeUsage(Data(json.utf8))
        try ClaudeUsageAPI.checkFormat(usage)
        return ClaudeUsageAPI.snapshot(from: usage, plan: nil).windows.map(\.id)
    }
    let changed = [
        #"{"five_hour":{"utilization":"42%"},"seven_day":null}"#,
        #"{"five_hour":null,"seven_day":{"utilization":30,"resets_at":5}}"#,
        #"{"five_hour":42,"seven_day":[1]}"#,
        #"{"five_hour":{"used":42},"seven_day":{"used":10}}"#,
        // The main dials would be blank.
        #"{"five_hour":{"utilization":"42%"},"seven_day":null,"seven_day_opus":{"utilization":5}}"#,
        #"{"limits":"none"}"#,
        #"{"limits":[{"kind":"weekly_scoped","percent":"5%"}]}"#,
        #"{"seven_day_opus":{"utilization":"5%"},"extra_usage":7}"#,
        #"{"something_else":1}"#,
        // Both main limits renamed, or moved to a list that isn't read for them.
        #"{"fiveHour":{"utilization":42},"sevenDay":{"utilization":10},"extra_usage":null}"#,
        #"{"seven_day_opus":null,"limits":[{"kind":"session","percent":39}]}"#,
    ]
    for json in changed {
        #expect(throws: ProviderError.unexpectedFormat("missing usage fields"), "\(json)") { try windows(json) }
    }

    // Nothing used yet.
    #expect(try windows(#"{"five_hour":null,"seven_day":null,"seven_day_opus":null,"extra_usage":null,"limits":null}"#).isEmpty)
    #expect(try windows(#"{"five_hour":{"utilization":null,"resets_at":null},"seven_day":null,"limits":[]}"#).isEmpty)
    #expect(try windows(#"{"five_hour":null,"seven_day":null,"seven_day_opus":{"utilization":"5%"}}"#).isEmpty)
    // What was read still shows.
    #expect(try windows(#"{"extra_usage":{"is_enabled":true,"used_credits":325}}"#).isEmpty)
    #expect(try windows(#"{"seven_day_opus":{"utilization":5}}"#) == ["opus-weekly"])
    #expect(try windows(#"{"five_hour":{"utilization":1},"seven_day":{"utilization":2},"seven_day_opus":{"utilization":"5%"},"limits":"none","extra_usage":7}"#) == ["session", "weekly"])
    #expect(try windows(#"{"five_hour":{"utilization":"42%"},"seven_day":{"utilization":2}}"#) == ["weekly"])
}

@Test func parsesClaudeCredentials() throws {
    let json = Data(#"{"claudeAiOauth":{"accessToken":"tok","expiresAt":4102444800000,"subscriptionType":"max","rateLimitTier":"default_claude_max_5x"}}"#.utf8)
    let c = try ClaudeCredentials.parse(json)
    #expect(c.accessToken == "tok")
    #expect(!c.isExpired)
    #expect(c.planName == "Max 5x")
    #expect(throws: ProviderError.self) { try ClaudeCredentials.parse(Data(#"{"mcpOAuth":{}}"#.utf8)) }
}

@Test func anExpiredCredentialsFileDoesNotHideAFresherKeychainLogin() {
    let stale = ClaudeCredentials(accessToken: "file", expiresAt: Date(timeIntervalSince1970: 1_000))
    let fresh = ClaudeCredentials(accessToken: "keychain", expiresAt: Date(timeIntervalSince1970: 2_000))
    #expect(ClaudeCredentials.freshest([stale, fresh])?.accessToken == "keychain")
    #expect(ClaudeCredentials.freshest([fresh, stale])?.accessToken == "keychain")
}

// MARK: Cookies

@Test func decryptsChromiumV10Cookie() throws {
    let key = Data(repeating: 7, count: 16)
    let plain = Data("sk-ant-secret".utf8)
    let iv = Data(repeating: 0x20, count: 16)
    var out = Data(count: plain.count + 16)
    var outLength = 0
    let capacity = out.count
    _ = out.withUnsafeMutableBytes { o in plain.withUnsafeBytes { p in key.withUnsafeBytes { k in iv.withUnsafeBytes { v in
        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                k.baseAddress, 16, v.baseAddress, p.baseAddress, plain.count, o.baseAddress, capacity, &outLength)
    } } } }
    out.count = outLength
    #expect(SafeStorage.aes128CBCDecrypt(out, key: key) == plain)
}

@Test func joinsChunkedCookies() {
    let cookies = ["tok.0": "abc", "tok.1": "def", "other": "x"]
    #expect(BrowserCookies.joined("tok", in: cookies) == "abcdef")
    #expect(BrowserCookies.joined("other", in: cookies) == "x")
}

// MARK: 1-hour cache writes and advisor calls

@Test func splitsAndPricesOneHourAndFiveMinuteCacheWrites() throws {
    let line = #"""
    {"type":"assistant","timestamp":"2026-09-25T10:00:00.000Z","message":{"id":"m_cache","model":"claude-sonnet-4-6","usage":{"input_tokens":100000,"output_tokens":50000,"cache_creation_input_tokens":1000000,"cache_creation":{"ephemeral_5m_input_tokens":400000,"ephemeral_1h_input_tokens":600000},"cache_read_input_tokens":200000}}}
    """#
    let entry = try #require(Data(line.utf8).withUnsafeBytes { ClaudeLogParser.parse(line: $0) })
    #expect(entry.record.tokens == TokenCounts(
        input: 100_000, output: 50_000, cacheWrite: 400_000, cacheWrite1h: 600_000, cacheRead: 200_000))
    // Total tokens must not change when splitting cache_creation_input_tokens.
    #expect(entry.record.tokens.total == 100_000 + 50_000 + 1_000_000 + 200_000)

    let price = ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75)
    // 1h cache writes cost twice input ($6/M); 5m cache writes use cacheWrite ($3.75/M).
    let costs: [Double] = [0.1 * 3, 0.05 * 15, 0.4 * 3.75, 0.6 * 6.0, 0.2 * 0.3]
    let expected = costs.reduce(0, +)
    #expect(abs(price.cost(entry.record.tokens) - expected) < 1e-9)

    // Without cache_creation breakdown, all cache writes stay 5-minute.
    let fiveMinOnly = TokenCounts(cacheWrite: 1_000_000)
    let oneHourOnly = TokenCounts(cacheWrite1h: 1_000_000)
    #expect(abs(price.cost(fiveMinOnly) - 3.75) < 1e-9)
    #expect(abs(price.cost(oneHourOnly) - 6.0) < 1e-9)
}

@Test func advisorCallCountsUnderItsOwnModelWithoutAddingActivity() async throws {
    let (dir, projects) = try tempRoot()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = projects.appendingPathComponent("s.jsonl")
    let promptLine = #"{"type":"user","uuid":"u1","timestamp":"2026-09-25T10:00:00.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"Check"}}"#
    let assistantLine = #"""
    {"type":"assistant","timestamp":"2026-09-25T10:00:10.000Z","message":{"id":"msg_adv","model":"claude-sonnet-4-6","content":[{"type":"tool_use","id":"t1","name":"Read","input":{}}],"usage":{"input_tokens":100,"output_tokens":50,"cache_creation_input_tokens":200,"cache_creation":{"ephemeral_1h_input_tokens":80},"cache_read_input_tokens":300,"iterations":[{"type":"message","model":"claude-sonnet-4-6","input_tokens":100,"output_tokens":50,"cache_creation_input_tokens":200,"cache_read_input_tokens":300},{"type":"advisor_message","model":"claude-opus-4-6","input_tokens":500,"output_tokens":200,"cache_creation_input_tokens":400,"cache_creation":{"ephemeral_1h_input_tokens":300},"cache_read_input_tokens":1000}]}}}
    """#
    try [promptLine, assistantLine].joined(separator: "\n").appending("\n")
        .write(to: file, atomically: true, encoding: .utf8)

    let store = try UsageStore(path: dir.appendingPathComponent("db.sqlite"))
    try await store.ingestClaude(roots: [dir.appendingPathComponent("projects")])

    let rows = Dictionary(uniqueKeysWithValues: try await store.daily(since: "2026-01-01").map { ($0.model, $0) })
    #expect(rows.count == 2)
    #expect(rows["claude-sonnet-4-6"]?.tokens == TokenCounts(input: 100, output: 50, cacheWrite: 120, cacheWrite1h: 80, cacheRead: 300))
    #expect(rows["claude-opus-4-6"]?.tokens == TokenCounts(input: 500, output: 200, cacheWrite: 100, cacheWrite1h: 300, cacheRead: 1000))

    let prices = PriceTable(prices: [.claude: [
        "claude-sonnet-4-6": ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75),
        "claude-opus-4-6": ModelPrice(input: 15, output: 75, cacheRead: 1.5, cacheWrite: 18.75),
    ]], fetchedAt: nil)
    let opusCost = try #require(prices.cost(rows["claude-opus-4-6"]!))
    let opusCosts: [Double] = [500 * 15, 200 * 75, 100 * 18.75, 300 * 30, 1000 * 1.5]
    let expectedOpus = opusCosts.reduce(0, +) / 1_000_000
    #expect(abs(opusCost - expectedOpus) < 1e-12)

    // Advisor calls must not add prompts, tool calls, responses or agent time.
    let stats = try await store.stats(since: "2026-01-01")
    #expect(stats.filter { $0.model == "claude-opus-4-6" }.isEmpty)
    #expect(stats.first { $0.key == StatKey.prompts }?.value == 1)
    #expect(stats.first { $0.key == StatKey.responses }?.value == 1)
    #expect(stats.first { $0.key == StatKey.tool("Read") }?.value == 1)
    #expect(stats.first { $0.key == StatKey.agentMillis }?.value == 10_000)
}

@Test func messageWithGrowingUsageAndAdvisorsReplacesAndDropsStaleEntries() async throws {
    let (dir, projects) = try tempRoot()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = projects.appendingPathComponent("s.jsonl")
    let root = dir.appendingPathComponent("projects")
    let store = try UsageStore(path: dir.appendingPathComponent("db.sqlite"))

    func line(out: Int, cw: Int, cw1h: Int, advisors: String) -> String {
        #"""
        {"type":"assistant","timestamp":"2026-09-25T10:00:00.000Z","message":{"id":"msg_grow","model":"claude-sonnet-4-6","usage":{"input_tokens":10,"output_tokens":\#(out),"cache_creation_input_tokens":\#(cw),"cache_creation":{"ephemeral_1h_input_tokens":\#(cw1h)},"iterations":[\#(advisors)]}}}
        """#
    }

    // Stream 1: initial top-level + one advisor call (growing) + a second temporary advisor call.
    let copy1 = line(
        out: 10, cw: 100, cw1h: 40,
        advisors: #"{"type":"advisor_message","model":"claude-opus-4-6","input_tokens":50,"output_tokens":20},{"type":"advisor_message","model":"claude-haiku-4-5","input_tokens":30,"output_tokens":10}"#)
    try (copy1 + "\n").write(to: file, atomically: true, encoding: .utf8)
    try await store.ingestClaude(roots: [root])

    // Stream 2: top-level grows, first advisor grows with 1h cache write, second advisor is gone.
    let copy2 = line(
        out: 80, cw: 100, cw1h: 60,
        advisors: #"{"type":"advisor_message","model":"claude-opus-4-6","input_tokens":50,"output_tokens":150,"cache_creation_input_tokens":200,"cache_creation":{"ephemeral_1h_input_tokens":120}}"#)
    let h = try FileHandle(forWritingTo: file)
    try h.seekToEnd()
    try h.write(contentsOf: Data((copy2 + "\n").utf8))
    try h.close()
    try await store.ingestClaude(roots: [root])

    let rows = Dictionary(uniqueKeysWithValues: try await store.daily(since: "2026-01-01").map { ($0.model, $0.tokens) })
    #expect(rows["claude-sonnet-4-6"] == TokenCounts(input: 10, output: 80, cacheWrite: 40, cacheWrite1h: 60))
    #expect(rows["claude-opus-4-6"] == TokenCounts(input: 50, output: 150, cacheWrite: 80, cacheWrite1h: 120))
    // Stale advisor call dropped and its zeroed daily row removed.
    #expect(rows["claude-haiku-4-5"] == nil)
}

@Test func copiedMessageAcrossFilesAndReadingFileTwiceNeverDoubleCounts() async throws {
    let (dir, projects) = try tempRoot()
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = dir.appendingPathComponent("projects")
    let a = projects.appendingPathComponent("a.jsonl")
    let b = projects.appendingPathComponent("b.jsonl")

    let finalCopy = #"""
    {"type":"assistant","timestamp":"2026-09-25T10:00:00.000Z","message":{"id":"msg_dup","model":"claude-sonnet-4-6","usage":{"input_tokens":20,"output_tokens":60,"cache_creation_input_tokens":100,"cache_creation":{"ephemeral_1h_input_tokens":70},"iterations":[{"type":"message","model":"claude-sonnet-4-6","input_tokens":20,"output_tokens":60},{"type":"advisor_message","model":"claude-opus-4-6","input_tokens":40,"output_tokens":90,"cache_creation_input_tokens":50,"cache_creation":{"ephemeral_1h_input_tokens":50}}]}}}
    """#
    let partialCopy = #"""
    {"type":"assistant","timestamp":"2026-09-25T10:00:00.000Z","message":{"id":"msg_dup","model":"claude-sonnet-4-6","usage":{"input_tokens":20,"output_tokens":5,"iterations":[]}}}
    """#

    try (finalCopy + "\n").write(to: a, atomically: true, encoding: .utf8)
    let store = try UsageStore(path: dir.appendingPathComponent("db.sqlite"))
    try await store.ingestClaude(roots: [root])

    // Reading the same file a second time (both unchanged and after rewrite with a new inode).
    try await store.ingestClaude(roots: [root])
    try (finalCopy + "\n").write(to: a, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: a.path)
    try await store.ingestClaude(roots: [root])

    // Same message copied into a second file, plus an older partial copy in a third file.
    try (finalCopy + "\n").write(to: b, atomically: true, encoding: .utf8)
    try (partialCopy + "\n").write(to: projects.appendingPathComponent("c.jsonl"), atomically: true, encoding: .utf8)
    try await store.ingestClaude(roots: [root])

    let rows = Dictionary(uniqueKeysWithValues: try await store.daily(since: "2026-01-01").map { ($0.model, $0.tokens) })
    #expect(rows["claude-sonnet-4-6"] == TokenCounts(input: 20, output: 60, cacheWrite: 30, cacheWrite1h: 70))
    #expect(rows["claude-opus-4-6"] == TokenCounts(input: 40, output: 90, cacheWrite: 0, cacheWrite1h: 50))
}
