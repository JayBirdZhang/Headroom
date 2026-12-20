import Foundation
import Testing
@testable import UsageCore

/// Updates as the signed Grok CLI 1.0.96 writes them against a local mock of its backend. Session and
/// prompt ids are shortened, and fields ingestion doesn't read are left out.
private enum GrokLog {
    static let spawn = #"{"timestamp":1796074881,"timestamp_us":1796074881672695,"method":"_x.ai/session/update","params":{"sessionId":"parent","update":{"sessionUpdate":"subagent_spawned","parent_prompt_id":"spawn","child_session_id":"child","subagent_type":"general-purpose","effective_context_source":"new","model":"grok-4.5"},"_meta":{"agentTimestampMs":1796074881631}}}"#
    static let finish = #"{"timestamp":1796074881,"timestamp_us":1796074881965794,"method":"_x.ai/session/update","params":{"sessionId":"parent","update":{"sessionUpdate":"subagent_finished","child_session_id":"child","status":"completed","turns":1,"tokens_used":450,"will_wake":false},"_meta":{"agentTimestampMs":1796074881965}}}"#
    static let parentTurn = #"{"timestamp":1796074882,"timestamp_us":1796074882062963,"method":"_x.ai/session/update","params":{"sessionId":"parent","update":{"sessionUpdate":"turn_completed","prompt_id":"spawn","stop_reason":"end_turn","usage":{"inputTokens":2900,"outputTokens":430,"cachedReadTokens":1900,"cacheCreationTokens":0,"reasoningTokens":300,"costUsdTicks":37000000000,"modelUsage":{"grok-4.6-served":{"inputTokens":2500,"outputTokens":380,"cachedReadTokens":1800,"cacheCreationTokens":0,"reasoningTokens":280,"costUsdTicks":35000000000},"grok-4.5-served":{"inputTokens":400,"outputTokens":50,"cachedReadTokens":100,"cacheCreationTokens":0,"reasoningTokens":20,"costUsdTicks":2000000000}}}},"_meta":{"agentTimestampMs":1796074882062}}}"#
    static let resume = #"{"timestamp":1796074882,"timestamp_us":1796074882350778,"method":"_x.ai/session/update","params":{"sessionId":"parent","update":{"sessionUpdate":"turn_completed","prompt_id":"resume","stop_reason":"end_turn","usage":{"inputTokens":2000,"outputTokens":40,"cachedReadTokens":1800,"cacheCreationTokens":0,"reasoningTokens":0,"costUsdTicks":7000000000,"modelUsage":{"grok-4.6-served":{"inputTokens":2000,"outputTokens":40,"cachedReadTokens":1800,"cacheCreationTokens":0,"reasoningTokens":0,"costUsdTicks":7000000000}}}},"_meta":{"agentTimestampMs":1796074882350}}}"#
    static let childTurn = #"{"timestamp":1796074881,"timestamp_us":1796074881912976,"method":"_x.ai/session/update","params":{"sessionId":"child","update":{"sessionUpdate":"turn_completed","prompt_id":"childTurn","stop_reason":"end_turn","usage":{"inputTokens":400,"outputTokens":50,"cachedReadTokens":100,"cacheCreationTokens":0,"reasoningTokens":20,"costUsdTicks":2000000000,"modelUsage":{"grok-4.5-served":{"inputTokens":400,"outputTokens":50,"cachedReadTokens":100,"cacheCreationTokens":0,"reasoningTokens":20,"costUsdTicks":2000000000}}}},"_meta":{"agentTimestampMs":1796074881912}}}"#
    static let newForkTurn = #"{"timestamp":1796074882,"timestamp_us":1796074882713064,"method":"_x.ai/session/update","params":{"sessionId":"fork","update":{"sessionUpdate":"turn_completed","prompt_id":"newForkTurn","stop_reason":"end_turn","usage":{"inputTokens":2500,"outputTokens":60,"cachedReadTokens":2000,"cacheCreationTokens":0,"reasoningTokens":10,"costUsdTicks":9000000000,"modelUsage":{"grok-4.6-served":{"inputTokens":2500,"outputTokens":60,"cachedReadTokens":2000,"cacheCreationTokens":0,"reasoningTokens":10,"costUsdTicks":9000000000}}}},"_meta":{"agentTimestampMs":1796074882713}}}"#
    static let backgroundSpawn = #"{"timestamp":1796074883,"timestamp_us":1796074883116921,"method":"_x.ai/session/update","params":{"sessionId":"background","update":{"sessionUpdate":"subagent_spawned","parent_prompt_id":"backgroundSpawn","child_session_id":"backgroundChild","subagent_type":"general-purpose","effective_context_source":"new","model":"grok-4.5"},"_meta":{"agentTimestampMs":1796074883051}}}"#
    static let incomplete = #"{"timestamp":1796074883,"timestamp_us":1796074883238152,"method":"_x.ai/session/update","params":{"sessionId":"background","update":{"sessionUpdate":"turn_completed","prompt_id":"backgroundSpawn","stop_reason":"end_turn","usage":{"inputTokens":2600,"outputTokens":390,"cachedReadTokens":1900,"cacheCreationTokens":0,"reasoningTokens":290,"modelUsage":{"grok-4.6-served":{"inputTokens":2600,"outputTokens":390,"cachedReadTokens":1900,"cacheCreationTokens":0,"reasoningTokens":290}},"usageIsIncomplete":true}},"_meta":{"agentTimestampMs":1796074883238}}}"#
    static let backgroundFinish = #"{"timestamp":1796074883,"timestamp_us":1796074883389567,"method":"_x.ai/session/update","params":{"sessionId":"background","update":{"sessionUpdate":"subagent_finished","child_session_id":"backgroundChild","status":"completed","turns":1,"tokens_used":450,"will_wake":true},"_meta":{"agentTimestampMs":1796074883389}}}"#
    static let backgroundChildTurn = #"{"timestamp":1796074883,"timestamp_us":1796074883344255,"method":"_x.ai/session/update","params":{"sessionId":"backgroundChild","update":{"sessionUpdate":"turn_completed","prompt_id":"backgroundChildTurn","stop_reason":"end_turn","usage":{"inputTokens":400,"outputTokens":50,"cachedReadTokens":100,"cacheCreationTokens":0,"reasoningTokens":20,"costUsdTicks":2000000000,"modelUsage":{"grok-4.5-served":{"inputTokens":400,"outputTokens":50,"cachedReadTokens":100,"cacheCreationTokens":0,"reasoningTokens":20,"costUsdTicks":2000000000}}}},"_meta":{"agentTimestampMs":1796074883344}}}"#
    static let free = #"{"timestamp":1796074883,"timestamp_us":1796074883909077,"method":"_x.ai/session/update","params":{"sessionId":"long","update":{"sessionUpdate":"turn_completed","prompt_id":"free","stop_reason":"end_turn","usage":{"inputTokens":300,"outputTokens":20,"cachedReadTokens":0,"cacheCreationTokens":0,"reasoningTokens":0,"modelUsage":{"grok-4.6-served":{"inputTokens":300,"outputTokens":20,"cachedReadTokens":0,"cacheCreationTokens":0,"reasoningTokens":0}}}},"_meta":{"agentTimestampMs":1796074883909}}}"#

    /// A turn of made-up size, for what the CLI's mock doesn't cover.
    static func turn(
        session: String, prompt: String, millis: Int64, model: String = "grok-4.6-served",
        input: Int, output: Int = 10, cached: Int = 0, ticks: Int64? = nil
    ) -> String {
        let usage = #""inputTokens":\#(input),"outputTokens":\#(output),"cachedReadTokens":\#(cached),"cacheCreationTokens":0"#
            + (ticks.map { #","costUsdTicks":\#($0)"# } ?? "")
        return #"{"timestamp":\#(millis / 1000),"method":"_x.ai/session/update","params":{"sessionId":"\#(session)","update":{"sessionUpdate":"turn_completed","prompt_id":"\#(prompt)","usage":{\#(usage),"modelUsage":{"\#(model)":{\#(usage)}}}},"_meta":{"agentTimestampMs":\#(millis)}}}"#
    }

    static func spawn(session: String, prompt: String, child: String, millis: Int64) -> String {
        #"{"timestamp":\#(millis / 1000),"method":"_x.ai/session/update","params":{"sessionId":"\#(session)","update":{"sessionUpdate":"subagent_spawned","parent_prompt_id":"\#(prompt)","child_session_id":"\#(child)"},"_meta":{"agentTimestampMs":\#(millis)}}}"#
    }

    static func finish(session: String, child: String, millis: Int64) -> String {
        #"{"timestamp":\#(millis / 1000),"method":"_x.ai/session/update","params":{"sessionId":"\#(session)","update":{"sessionUpdate":"subagent_finished","child_session_id":"\#(child)"},"_meta":{"agentTimestampMs":\#(millis)}}}"#
    }
}

private struct GrokHistoryFixture {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grok-history-\(UUID().uuidString)")
    let store: UsageStore
    var root: URL { dir.appendingPathComponent("sessions") }

    init() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = try UsageStore(path: dir.appendingPathComponent("usage.sqlite"))
    }

    /// Appends to the session's log, or replaces it.
    @discardableResult
    func write(_ lines: [String], session: String, folder: String = "%2FUsers%2Fme%2Fproj", replacing: Bool = false) throws -> URL {
        let sessionDir = root.appendingPathComponent(folder).appendingPathComponent(session)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let url = sessionDir.appendingPathComponent("updates.jsonl")
        let content = lines.map { $0 + "\n" }.joined()
        if replacing || !FileManager.default.fileExists(atPath: url.path) {
            try content.write(to: url, atomically: true, encoding: .utf8)
        } else {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(content.utf8))
        }
        return url
    }

    @discardableResult
    func ingest(only: Set<String>? = nil) async throws -> UsageStore.IngestResult {
        try await store.ingestGrok(roots: [root], only: only)
    }

    func rows() async throws -> [DailyUsage] {
        try await store.daily(since: "0000", provider: .grok)
    }

    /// Tokens by model, over every day.
    func totals() async throws -> [String: Int64] {
        try await rows().reduce(into: [:]) { $0[$1.model, default: 0] += $1.tokens.total }
    }

    /// The hourly token counters, over every day and model.
    func hourlyTotal() async throws -> Int64 {
        try await store.stats(since: "0000", provider: .grok, keyPrefix: StatKey.hourTokensPrefix).reduce(0) { $0 + $1.value }
    }

    /// Reported costs by model, over every day.
    func costs() async throws -> [String: (known: Double?, partial: Bool)] {
        var byModel: [String: (known: Double?, partial: Bool)] = [:]
        for (key, cost) in try await store.grokReportedCosts(since: "0000") {
            let before = byModel[key.model]
            let known: Double? = switch (before?.known, cost.known) {
            case let (a?, b?): a + b
            case let (a, b): a ?? b
            }
            byModel[key.model] = (known, (before?.partial ?? false) || cost.partial)
        }
        return byModel
    }

    func remove() { try? FileManager.default.removeItem(at: dir) }
}

private func near(_ a: Double?, _ b: Double) -> Bool {
    a.map { abs($0 - b) < 1e-9 } ?? false
}

@Suite struct GrokHistoryIngestTests {
    @Test func inputIncludesItsCachedTokensAndOutputItsReasoning() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        // The real backend writes no cache; the Messages bucket is exercised anyway.
        let line = GrokLog.childTurn.replacingOccurrences(of: #""cacheCreationTokens":0"#, with: #""cacheCreationTokens":40"#)
        try f.write([line], session: "child")
        #expect(try await f.ingest().recordsAdded == 1)
        let rows = try await f.rows()
        let row = try #require(rows.first)
        #expect(rows.count == 1)
        #expect(row.model == "grok-4.5-served")
        #expect(row.tokens == TokenCounts(input: 260, output: 50, cacheWrite: 40, cacheRead: 100))
        let cost = try #require(try await f.costs()["grok-4.5-served"])
        #expect(near(cost.known, 0.2) && !cost.partial)
    }

    @Test func noRootsDoNothing() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        try f.write([GrokLog.resume], session: "parent")
        let result = try await f.store.ingestGrok(roots: [])
        #expect(result.filesScanned == 0 && result.recordsAdded == 0)
        #expect(try await f.rows().isEmpty)
    }

    /// Each copy of a model's name is one row, as prices and colors look them up.
    @Test func modelNamesAreNormalized() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        let usage = #""inputTokens":100,"outputTokens":10,"cachedReadTokens":0,"cacheCreationTokens":0,"costUsdTicks":1000000000"#
        let line = #"{"timestamp":1796074882,"method":"_x.ai/session/update","params":{"sessionId":"s","update":{"sessionUpdate":"turn_completed","prompt_id":"p","usage":{\#(usage),"modelUsage":{"xai/Grok-4.6-Served":{\#(usage)},"grok-4.6-served":{\#(usage)}}}},"_meta":{"agentTimestampMs":1796074882000}}}"#
        let bare = GrokLog.turn(session: "s", prompt: "q", millis: 1_796_074_883_000, input: 50)
            .replacingOccurrences(of: #","modelUsage":{"grok-4.6-served":{"inputTokens":50,"outputTokens":10,"cachedReadTokens":0,"cacheCreationTokens":0}}"#, with: "")
        try f.write([line, bare], session: "s")
        try await f.ingest()
        #expect(try await f.totals() == ["grok-4.6-served": 220, "grok": 60])
        #expect(near(try await f.costs()["grok-4.6-served"]?.known, 0.2))
    }

    @Test func aForkKeepsThePromptAndTimeAndAddsOnlyNewTurns() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        try f.write([GrokLog.resume], session: "parent")
        #expect(try await f.ingest().recordsAdded == 1)
        let copy = GrokLog.resume.replacingOccurrences(of: #""sessionId":"parent""#, with: #""sessionId":"fork""#)
        try f.write([copy], session: "fork")
        #expect(try await f.ingest().recordsAdded == 0)
        try f.write([GrokLog.newForkTurn], session: "fork")
        #expect(try await f.ingest().recordsAdded == 1)
        #expect(try await f.totals() == ["grok-4.6-served": 4600])
        #expect(try await f.hourlyTotal() == 4600)
        let cost = try #require(try await f.costs()["grok-4.6-served"])
        #expect(near(cost.known, 1.6) && !cost.partial)
    }

    @Test func reusedPromptIDsAndReplacedLogs() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        let reused = GrokLog.free.replacingOccurrences(of: #""prompt_id":"free""#, with: #""prompt_id":"resume""#)
        let file = try f.write([GrokLog.resume, reused], session: "parent")
        #expect(try await f.ingest().recordsAdded == 2)
        // Truncated in place: the inode stays and the read starts again from zero.
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(GrokLog.resume.utf8.count + 1))
        try handle.close()
        let shrunk = try await f.ingest()
        #expect(shrunk.bytesRead == Int64(GrokLog.resume.utf8.count + 1))
        #expect(shrunk.recordsAdded == 0)
        try f.write([GrokLog.resume, GrokLog.newForkTurn], session: "parent", replacing: true)
        #expect(try await f.ingest().recordsAdded == 1)
        #expect(try await f.ingest().filesScanned == 0)
        #expect(try await f.totals() == ["grok-4.6-served": Int64(2040 + 320 + 2560)])
        #expect(try await f.hourlyTotal() == 2040 + 320 + 2560)
    }

    /// A foreground child, a resume, a fork of the parent and a background child, read a bit at a time.
    @Test func subagentsCountFromTheirOwnSessionsAcrossIncrementalReads() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        try f.write([GrokLog.spawn], session: "parent")
        try await f.ingest()
        let child = try f.write([GrokLog.childTurn], session: "child")
        try f.write([GrokLog.finish], session: "parent")
        try await f.ingest()
        try FileManager.default.removeItem(at: child)
        try f.write([GrokLog.parentTurn], session: "parent")
        try await f.ingest()
        let fork = [GrokLog.spawn, GrokLog.finish, GrokLog.parentTurn].map {
            $0.replacingOccurrences(of: #""sessionId":"parent""#, with: #""sessionId":"fork""#)
        }
        try f.write(fork, session: "fork")
        #expect(try await f.ingest().recordsAdded == 0)

        try f.write([GrokLog.backgroundSpawn, GrokLog.incomplete], session: "background")
        try await f.ingest()
        try f.write([GrokLog.backgroundChildTurn], session: "backgroundChild")
        try f.write([GrokLog.backgroundFinish], session: "background")
        try await f.ingest()

        // The foreground child is taken out of its parent's turn. The background one finished after
        // its parent's turn, so the parent never included it.
        #expect(try await f.totals() == ["grok-4.5-served": 900, "grok-4.6-served": Int64(2880 + 2990)])
        #expect(try await f.hourlyTotal() == 900 + 2880 + 2990)
        let costs = try await f.costs()
        let helper = try #require(costs["grok-4.5-served"])
        #expect(near(helper.known, 0.4) && !helper.partial)
        let parent = try #require(costs["grok-4.6-served"])
        #expect(near(parent.known, 3.5) && parent.partial, "the incomplete turn reported no cost")
    }

    /// No turn reported a cost: nothing is known, all of it is unpriced.
    @Test func unpricedTurns() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        try f.write([GrokLog.free], session: "long", folder: "repo-81340af76502e848")
        try await f.ingest()
        #expect(try await f.totals() == ["grok-4.6-served": 320])
        let cost = try #require(try await f.costs()["grok-4.6-served"])
        #expect(cost.known == nil && cost.partial)
    }

    @Test func onlyChecksThePathsItIsGiven() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        let first = try f.write([GrokLog.resume], session: "parent")
        let other = try f.write([GrokLog.free], session: "long")
        #expect(try await f.ingest(only: []).filesScanned == 0)
        let outside = f.dir.appendingPathComponent("elsewhere.jsonl")
        try GrokLog.free.write(to: outside, atomically: true, encoding: .utf8)
        #expect(try await f.ingest(only: [outside.path]).filesScanned == 0)
        #expect(try await f.ingest(only: [first.path]).filesScanned == 1)
        #expect(try await f.totals() == ["grok-4.6-served": 2040])
        #expect(try await f.ingest(only: [other.path]).recordsAdded == 1)
        #expect(try await f.ingest(only: [first.path, other.path]).filesScanned == 0, "nothing changed")
    }

    /// Only `sessions/<folder>/<session>/updates.jsonl` is a session log.
    @Test func readsOnlySessionLogs() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        let stray = f.root.appendingPathComponent("proj/s/other.jsonl")
        try FileManager.default.createDirectory(at: stray.deletingLastPathComponent(), withIntermediateDirectories: true)
        try GrokLog.resume.write(to: stray, atomically: true, encoding: .utf8)
        let deep = f.root.appendingPathComponent("proj/s/deeper/updates.jsonl")
        try FileManager.default.createDirectory(at: deep.deletingLastPathComponent(), withIntermediateDirectories: true)
        try GrokLog.resume.write(to: deep, atomically: true, encoding: .utf8)
        #expect(try await f.ingest().filesScanned == 0)
        #expect(try await f.rows().isEmpty)
    }

    @Test func aChildReadLaterRevisesItsParentOnlyOnce() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        let parent = try f.write([GrokLog.spawn, GrokLog.finish, GrokLog.parentTurn], session: "parent")
        try await f.ingest(only: [parent.path])
        #expect(try await f.totals() == ["grok-4.5-served": 450, "grok-4.6-served": 2880])
        #expect(try await f.hourlyTotal() == 3330)

        // The child's log arrives later, from another checkout.
        let child = try f.write([GrokLog.childTurn], session: "child", folder: "%2FUsers%2Fme%2Fhelper")
        try await f.ingest(only: [child.path])
        let rows = try await f.rows()
        #expect(try await f.totals() == ["grok-4.5-served": 450, "grok-4.6-served": 2880], "the child, no longer its parent's share")
        #expect(try await f.hourlyTotal() == 3330)
        let costs = try await f.costs()
        #expect(near(costs["grok-4.5-served"]?.known, 0.2))
        #expect(near(costs["grok-4.6-served"]?.known, 3.5))

        // A newer partial copy of the child can't replace its saved usage for the parent's sake.
        let partial = try f.write(["{}"], session: "child", folder: "%2FUsers%2Fme%2Fhelper")
        try await f.ingest(only: [partial.path])
        let fork = try f.write([GrokLog.spawn, GrokLog.finish, GrokLog.parentTurn].map {
            $0.replacingOccurrences(of: #""sessionId":"parent""#, with: #""sessionId":"fork""#)
        }, session: "fork")
        #expect(try await f.ingest(only: [fork.path]).recordsAdded == 0)
        #expect(try await f.rows() == rows)
        #expect(try await f.hourlyTotal() == 3330)
    }

    /// Read in the other order, a child counts once and its parent's share goes from the hour it was in.
    @Test func hourlyTokensFollowEachRecord() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        // Hours apart, so each lands in its own hour.
        let spawned: Int64 = 1_796_000_000_000
        let childAt = spawned + 3 * 3_600_000
        let parentAt = childAt + 3 * 3_600_000
        try f.write([
            GrokLog.spawn(session: "p", prompt: "go", child: "c", millis: spawned),
            GrokLog.finish(session: "p", child: "c", millis: childAt + 1000),
            GrokLog.turn(session: "p", prompt: "go", millis: parentAt, model: "grok-4.5-served", input: 5000, output: 100, ticks: 30_000_000_000),
        ], session: "p")
        try await f.ingest()
        let parentMoment = DayKey.dayAndHour(for: Date(timeIntervalSince1970: Double(parentAt) / 1000))
        let childMoment = DayKey.dayAndHour(for: Date(timeIntervalSince1970: Double(childAt) / 1000))
        func hourly() async throws -> [String: Int64] {
            try await f.store.stats(since: "0000", provider: .grok, keyPrefix: StatKey.hourTokensPrefix)
                .reduce(into: [:]) { $0[$1.day + " " + $1.key, default: 0] += $1.value }
        }
        let parentKey = parentMoment.day + " " + StatKey.hourTokens(parentMoment.hour)
        let childKey = childMoment.day + " " + StatKey.hourTokens(childMoment.hour)
        #expect(try await hourly() == [parentKey: 5100])

        try f.write([GrokLog.turn(session: "c", prompt: "work", millis: childAt, model: "grok-4.5-served", input: 2000, output: 40, ticks: 10_000_000_000)], session: "c")
        try await f.ingest()
        let after = try await hourly()
        #expect(after[parentKey] == Int64(5100 - 2040))
        #expect(after[childKey] == Int64(2040))
        #expect(try await f.totals() == ["grok-4.5-served": 5100])
        let costs = try await f.store.grokReportedCosts(since: "0000")
        if parentMoment.day == childMoment.day {
            #expect(near(costs[.init(day: parentMoment.day, model: "grok-4.5-served")]?.known, 3.0))
        } else {
            #expect(near(costs[.init(day: parentMoment.day, model: "grok-4.5-served")]?.known, 2.0))
            #expect(near(costs[.init(day: childMoment.day, model: "grok-4.5-served")]?.known, 1.0))
        }
    }

    /// A long request is filed in its Context Band, and leaves it when a child is taken out of it.
    @Test func longContextFollowsTheNetTokens() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        let at: Int64 = 1_796_074_882_000
        try f.write([
            GrokLog.spawn(session: "p", prompt: "go", child: "c", millis: at - 3000),
            GrokLog.finish(session: "p", child: "c", millis: at - 1000),
            GrokLog.turn(session: "p", prompt: "go", millis: at, model: "grok-4.7", input: 250_000, cached: 100_000),
        ], session: "p")
        try await f.ingest()
        let before = try #require(try await f.rows().first)
        #expect(before.long == [200_000: TokenCounts(input: 150_000, output: 10, cacheRead: 100_000)])

        // The child used most of it, so the parent's own share is short.
        try f.write([GrokLog.turn(session: "c", prompt: "work", millis: at - 2000, model: "grok-4.7", input: 160_000, cached: 100_000)], session: "c")
        try await f.ingest()
        let rows = try await f.rows()
        #expect(rows.reduce(0) { $0 + $1.tokens.total } == 250_010)
        let long = rows.reduce(into: [Int64: TokenCounts]()) { all, row in
            for (band, tokens) in row.long { all[band, default: TokenCounts()] += tokens }
        }
        #expect(long == [100_000: TokenCounts(input: 60_000, output: 10, cacheRead: 100_000)], "the parent's 90,000 is no long request")
    }

    @Test func aParentFullyFoldedIntoItsChildLeavesNoRow() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        // Different days, so the parent's row can't be kept alive by the child's.
        let at: Int64 = 1_796_074_882_000
        let childAt = at - 3 * 86_400_000
        try f.write([
            GrokLog.spawn(session: "p", prompt: "go", child: "c", millis: childAt - 1000),
            GrokLog.finish(session: "p", child: "c", millis: childAt + 1000),
            GrokLog.turn(session: "p", prompt: "go", millis: at, input: 1000, ticks: 5_000_000_000),
        ], session: "p")
        try await f.ingest()
        #expect(try await f.rows().count == 1)
        try f.write([GrokLog.turn(session: "c", prompt: "work", millis: childAt, input: 1000, ticks: 5_000_000_000)], session: "c")
        try await f.ingest()
        let rows = try await f.rows()
        #expect(rows.count == 1)
        #expect(rows.first?.day == DayKey.string(for: Date(timeIntervalSince1970: Double(childAt) / 1000)))
        #expect(rows.first?.tokens.total == 1010)
        #expect(try await f.store.grokReportedCosts(since: "0000").count == 1, "a turn left with no tokens has no cost to show")
        #expect(try await f.hourlyTotal() == 1010)
    }

    @Test func aSecondsOnlyFinishIncludesAChildWithinTheSameSecond() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        // The child's turn is at 1796074881912 ms, within the finish's second.
        let finish = GrokLog.finish
            .replacingOccurrences(of: #","timestamp_us":1796074881965794"#, with: "")
            .replacingOccurrences(of: #","_meta":{"agentTimestampMs":1796074881965}"#, with: "")
        try f.write([GrokLog.spawn, finish, GrokLog.parentTurn], session: "parent")
        try f.write([GrokLog.childTurn], session: "child")
        try await f.ingest()
        #expect(try await f.totals().values.reduce(0, +) == 3330)
        let known = try await f.costs().values.compactMap(\.known).reduce(0, +)
        #expect(near(known, 3.7))
    }

    @Test func usesMicrosecondsBeforeSecondsAndRequiresAPromptID() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        // A real fork writes the top-level timestamp again. The microseconds are kept, to test the
        // fallback when there's no agent timestamp.
        let parent = GrokLog.resume.replacingOccurrences(of: #","_meta":{"agentTimestampMs":1796074882350}"#, with: "")
        let copy = parent.replacingOccurrences(of: #""timestamp":1796074882"#, with: #""timestamp":1796074999"#)
        let noPrompt = GrokLog.free.replacingOccurrences(of: #","prompt_id":"free""#, with: "")
        try f.write([parent, noPrompt], session: "parent")
        try f.write([copy], session: "fork")
        try await f.ingest()
        #expect(try await f.totals() == ["grok-4.6-served": 2040])
    }

    /// A fork's event ids carry its origin, so a child found only through a fork still folds.
    @Test func eventIDsNameTheOriginalSession() throws {
        let origin = "0b9c3f0e-1b2a-4c3d-8e9f-0a1b2c3d4e5f"
        let line = GrokLog.childTurn.replacingOccurrences(
            of: #""agentTimestampMs":1796074881912"#, with: #""agentTimestampMs":1796074881912,"eventId":"\#(origin)-12""#)
        let event = Array(line.utf8).withUnsafeBytes { GrokHistory.event($0) }
        guard case let .turn(turn) = event else {
            Issue.record("not a turn")
            return
        }
        #expect(turn.origin == origin)
        #expect(turn.millis == 1_796_074_881_912)
        let plain = Array(GrokLog.childTurn.utf8).withUnsafeBytes { GrokHistory.event($0) }
        guard case let .turn(other) = plain else {
            Issue.record("not a turn")
            return
        }
        #expect(other.origin == nil)
    }

    @Test func foldedChildWithPricedAndUnpricedTurnsStillDeductsPricedCost() async throws {
        let f = try GrokHistoryFixture()
        defer { f.remove() }
        let at: Int64 = 1_796_074_882_000
        try f.write([
            GrokLog.turn(session: "c", prompt: "t1", millis: at - 2000, input: 100, ticks: 3_000_000_000),
            GrokLog.turn(session: "c", prompt: "t2", millis: at - 1000, input: 100, ticks: nil),
        ], session: "c")
        try f.write([
            GrokLog.spawn(session: "p", prompt: "go", child: "c", millis: at - 3000),
            GrokLog.finish(session: "p", child: "c", millis: at - 500),
            GrokLog.turn(session: "p", prompt: "go", millis: at, input: 500, ticks: 10_000_000_000),
        ], session: "p")
        try await f.ingest()
        // Child reported $0.30 across two turns (one unpriced) and parent reported $1.00 gross; net total must be $1.00, not $1.30.
        let known = try await f.costs().values.compactMap(\.known).reduce(0, +)
        #expect(near(known, 1.0))
    }

    @Test func grokGrossRoundTripsAndReadsLegacyCodableJSON() {
        let spend = GrokHistory.Spend(
            tokens: TokenCounts(input: 100, output: 20, cacheWrite: 5, cacheWrite1h: 2, cacheRead: 30),
            ticks: 1_500_000_000)
        let encoded = UsageStore.grokGrossValue(spend)
        #expect(UsageStore.grokGross(encoded) == spend)
        let legacy = SQLiteDB.Value.text(#"{"tokens":{"input":100,"output":20,"cacheWrite":5,"cacheWrite1h":2,"cacheRead":30},"ticks":1500000000}"#)
        #expect(UsageStore.grokGross(legacy) == spend)
        let noTicks = GrokHistory.Spend(tokens: TokenCounts(input: 10, output: 2), ticks: nil)
        #expect(UsageStore.grokGross(UsageStore.grokGrossValue(noTicks)) == noTicks)
        #expect(UsageStore.grokGross(.null) == nil)
    }
}
