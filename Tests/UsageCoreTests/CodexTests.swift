import Foundation
import Testing
@testable import UsageCore

private func makeJWT(payload: [String: Any]) -> String {
    let header = Data(#"{"alg":"RS256","typ":"JWT"}"#.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    let body = (try! JSONSerialization.data(withJSONObject: payload)).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    return "\(header).\(body).sig"
}

private final class CodexFixtureServer: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var headers: [String: String] = [:]
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var error: URLError?
    nonisolated(unsafe) static var lastRequest: URLRequest?
    nonisolated(unsafe) static var requestCount = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.lastRequest = request
        Self.requestCount += 1
        if let error = Self.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: Self.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized)
struct CodexTests {
    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CodexFixtureServer.self]
        CodexFixtureServer.status = 200
        CodexFixtureServer.headers = [:]
        CodexFixtureServer.body = Data()
        CodexFixtureServer.error = nil
        CodexFixtureServer.lastRequest = nil
        CodexFixtureServer.requestCount = 0
        return URLSession(configuration: config)
    }

    private func tempAuthFile(_ content: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("auth.json")
        try Data(content.utf8).write(to: file)
        return file
    }

    // MARK: Credentials & Paths

    @Test func codexHomeRespectsEnvAndDefault() {
        let home = URL(fileURLWithPath: "/Users/fixture", isDirectory: true)
        #expect(Paths.codexHome(home: home, env: [:]).path == "/Users/fixture/.codex")
        #expect(Paths.codexHome(home: home, env: ["CODEX_HOME": " /tmp/custom-codex "]).path == "/tmp/custom-codex")
    }

    @Test func parsesCodexCredentialsAndJWTClaims() throws {
        let futureExp = Date().timeIntervalSince1970 + 3600
        let idJWT = makeJWT(payload: ["https://api.openai.com/auth": ["chatgpt_account_id": "acct-jwt"]])
        let accessJWT = makeJWT(payload: ["exp": futureExp])

        // Snake case with explicit account_id winning over id_token.
        let explicit = try CodexCredentials.parse(Data(#"""
        {"tokens":{"access_token":"\#(accessJWT)","account_id":"acct-explicit","id_token":"\#(idJWT)"}}
        """#.utf8))
        #expect(explicit.accessToken == accessJWT)
        #expect(explicit.accountId == "acct-explicit")
        #expect(!explicit.isExpired)

        // CamelCase with account_id falling back to id_token JWT.
        let fromJWT = try CodexCredentials.parse(Data(#"""
        {"tokens":{"accessToken":"opaque-token","idToken":"\#(idJWT)"}}
        """#.utf8))
        #expect(fromJWT.accessToken == "opaque-token")
        #expect(fromJWT.accountId == "acct-jwt")
        #expect(fromJWT.expiresAt == nil && !fromJWT.isExpired)

        // Top-level chatgpt_account_id fallback.
        let topJWT = makeJWT(payload: ["chatgpt_account_id": "acct-top"])
        let fromTop = try CodexCredentials.parse(Data(#"{"tokens":{"access_token":"tok","id_token":"\#(topJWT)"}}"#.utf8))
        #expect(fromTop.accountId == "acct-top")

        // Expired JWT detected without making a network request.
        let expiredJWT = makeJWT(payload: ["exp": Date().timeIntervalSince1970 - 60])
        let expired = try CodexCredentials.parse(Data(#"{"tokens":{"access_token":"\#(expiredJWT)"}}"#.utf8))
        #expect(expired.isExpired)

        // API-key-only auth.json throws apiKeyOnly (distinct from missing login).
        #expect(throws: ProviderError.apiKeyOnly) {
            try CodexCredentials.parse(Data(#"{"OPENAI_API_KEY":"sk-test-only"}"#.utf8))
        }
        #expect(throws: ProviderError.apiKeyOnly) {
            try CodexCredentials.parse(Data(#"{"auth_mode":"apikey","tokens":null}"#.utf8))
        }
        #expect(throws: ProviderError.notConfigured) {
            try CodexCredentials.parse(Data(#"{"tokens":{}}"#.utf8))
        }
        // Invalid JSON and unsafe header values are rejected cleanly.
        #expect(throws: ProviderError.unexpectedFormat("invalid auth.json")) {
            try CodexCredentials.parse(Data("not json".utf8))
        }
        #expect(throws: ProviderError.unexpectedFormat("invalid access_token")) {
            try CodexCredentials.parse(Data(#"{"tokens":{"access_token":"bad\ntoken"}}"#.utf8))
        }
        let unsafeAccount = try CodexCredentials.parse(Data(#"{"tokens":{"access_token":"good","account_id":"bad\nacct"}}"#.utf8))
        #expect(unsafeAccount.accountId == nil)
    }

    @Test func apiKeyOnlyAuthIsNotDetectedAsConfiguredAndTracksFileChanges() throws {
        let file = try tempAuthFile(#"{"OPENAI_API_KEY":"sk-test-only"}"#)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let provider = CodexProvider(session: makeSession(), authFile: file)

        // API-key-only auth.json is treated as not configured (not auto-shown in the glance).
        #expect(!provider.isConfigured())
        #expect(!provider.isConfigured()) // second call hits stat cache

        // Replacing with an OAuth login updates detection once size/mtime changes.
        try Data(#"{"tokens":{"access_token":"real-oauth-token","account_id":"acct-1"}}"#.utf8).write(to: file)
        #expect(provider.isConfigured())

        // Removing the file clears detection immediately.
        try FileManager.default.removeItem(at: file)
        #expect(!provider.isConfigured())
    }

    // MARK: Plan shapes, extra fields, missing fields

    @Test func decodesEveryPlanShapeAndExtraFields() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)

        // 1. Standard Pro plan: 5h + weekly + additional model-specific limits + credits + bogus entry + extra fields.
        let proJSON = Data([0xEF, 0xBB, 0xBF]) + Data(#"""
        {"plan_type":"pro",
         "email":"user@example.com",
         "rate_limit":{
           "primary_window":{"used_percent":12.5,"reset_at":1790018000,"limit_window_seconds":18000,"extra":true},
           "secondary_window":{"used_percent":40,"reset_at":1790604800,"limit_window_seconds":604800}
         },
         "credits":{"has_credits":true,"unlimited":false,"balance":"12.5"},
         "additional_rate_limits":[
           {"limit_name":"GPT-5.3-Codex-Spark","rate_limit":{"primary_window":{"used_percent":5,"reset_at":1790018000,"limit_window_seconds":18000}}},
           {"bogus":true},
           42
         ],
         "future_field":{"nested":[1,2,3]}}
        """#.utf8)
        let pro = CodexUsageAPI.snapshot(from: try CodexUsageAPI.decodeUsage(proJSON), now: now)
        #expect(pro.provider == .codex)
        #expect(pro.plan == "Pro")
        #expect(pro.windows.map(\.id) == ["session", "weekly", "gpt-5-3-codex-spark-session"])
        #expect(pro.windows[0].usedPercent == 12.5 && pro.windows[0].kind == .session && !pro.windows[0].isModelSpecific)
        #expect(pro.windows[1].usedPercent == 40 && pro.windows[1].kind == .weekly && !pro.windows[1].isModelSpecific)
        #expect(pro.windows[2].isModelSpecific && pro.windows[2].title == "GPT-5.3-Codex-Spark 5-hour")

        // 2. Weekly-only plan (no 5-hour window).
        let weeklyOnlyJSON = Data(#"""
        {"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":65,"reset_at":1790500000,"limit_window_seconds":604800},"secondary_window":null}}
        """#.utf8)
        let weeklyOnly = CodexUsageAPI.snapshot(from: try CodexUsageAPI.decodeUsage(weeklyOnlyJSON), now: now)
        #expect(weeklyOnly.plan == "Plus")
        #expect(weeklyOnly.windows.count == 1)
        #expect(weeklyOnly.windows[0].id == "weekly" && weeklyOnly.windows[0].usedPercent == 65)

        // 3. 5-hour-only plan (no weekly window).
        let fiveHourOnlyJSON = Data(#"""
        {"plan_type":"team","rate_limit":{"primary_window":{"used_percent":22,"reset_at":1790010000,"limit_window_seconds":18000}}}
        """#.utf8)
        let fiveHourOnly = CodexUsageAPI.snapshot(from: try CodexUsageAPI.decodeUsage(fiveHourOnlyJSON), now: now)
        #expect(fiveHourOnly.plan == "Team")
        #expect(fiveHourOnly.windows.count == 1)
        #expect(fiveHourOnly.windows[0].id == "session" && fiveHourOnly.windows[0].usedPercent == 22)

        // 4. 30-day monthly window plan (neither 5-hour nor weekly).
        let monthlyJSON = Data(#"""
        {"plan_type":"free","rate_limit":{"primary_window":{"used_percent":18,"reset_at":1792592000,"limit_window_seconds":2592000}}}
        """#.utf8)
        let monthly = CodexUsageAPI.snapshot(from: try CodexUsageAPI.decodeUsage(monthlyJSON), now: now)
        #expect(monthly.plan == "Free")
        #expect(monthly.windows.count == 1)
        #expect(monthly.windows[0].id == "primary" && monthly.windows[0].title == "30-day" && monthly.windows[0].durationSeconds == 2_592_000)

        // 5. Missing optional fields (no plan_type, no reset_at, no duration) and clamped percentages.
        let minimalJSON = Data(#"""
        {"rate_limit":{"primary_window":{"used_percent":120},"secondary_window":{"used_percent":-5}}}
        """#.utf8)
        let minimal = CodexUsageAPI.snapshot(from: try CodexUsageAPI.decodeUsage(minimalJSON), now: now)
        #expect(minimal.plan == nil)
        #expect(minimal.windows.map(\.id) == ["primary", "secondary"])
        #expect(minimal.windows.map(\.usedPercent) == [100, 0])
        #expect(minimal.windows[0].resetsAt == nil && minimal.windows[0].durationSeconds == nil)

        // 6. Plan formatting across all known tiers.
        for (raw, expected) in [("pro", "Pro"), ("plus", "Plus"), ("team", "Team"), ("business", "Business"),
                                ("enterprise", "Enterprise"), ("edu", "Edu"), ("free", "Free"), ("custom", "Custom")] {
            #expect(CodexUsageAPI.formatPlan(raw) == expected)
        }
    }

    // MARK: End-to-end provider requests & error fixtures

    @Test func providerIdentifiesAsHeadroomAndHandlesAllErrorShapes() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }

        let auth = try tempAuthFile(#"{"tokens":{"access_token":"tok-123","account_id":"acct-9"}}"#)
        defer { try? FileManager.default.removeItem(at: auth.deletingLastPathComponent()) }
        let provider = CodexProvider(session: session, authFile: auth)
        #expect(provider.isConfigured())

        // Success: checks exact URL, honest Headroom User-Agent, Authorization and ChatGPT-Account-Id.
        CodexFixtureServer.body = Data(#"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":33,"reset_at":1790018000,"limit_window_seconds":18000}}}"#.utf8)
        let snap = try await provider.fetch()
        #expect(snap.plan == "Plus" && snap.windows.count == 1)
        let req = try #require(CodexFixtureServer.lastRequest)
        #expect(req.url?.absoluteString == "https://chatgpt.com/backend-api/wham/usage")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tok-123")
        #expect(req.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "acct-9")
        let ua = try #require(req.value(forHTTPHeaderField: "User-Agent"))
        #expect(ua.hasPrefix("Headroom (Mac OS ") && !ua.contains("Tinybar"))

        // 401 and 403 map to unauthorized with exact HTTP status.
        CodexFixtureServer.status = 401
        await #expect(throws: ProviderError.unauthorized(status: 401)) { _ = try await provider.fetch() }
        CodexFixtureServer.status = 403
        await #expect(throws: ProviderError.unauthorized(status: 403)) { _ = try await provider.fetch() }

        // 429 with and without Retry-After.
        CodexFixtureServer.status = 429
        CodexFixtureServer.headers = ["Retry-After": "600"]
        await #expect(throws: ProviderError.rateLimited(retryAfter: 600)) { _ = try await provider.fetch() }
        CodexFixtureServer.headers = [:]
        await #expect(throws: ProviderError.rateLimited(retryAfter: nil)) { _ = try await provider.fetch() }

        // 502 server error.
        CodexFixtureServer.status = 502
        await #expect(throws: ProviderError.httpStatus(502)) { _ = try await provider.fetch() }

        // 200 HTML instead of JSON (Cloudflare / login wall).
        CodexFixtureServer.status = 200
        CodexFixtureServer.body = Data("  <!DOCTYPE html><html><body>Just a moment...</body></html>".utf8)
        await #expect(throws: ProviderError.unexpectedFormat("HTML instead of JSON")) { _ = try await provider.fetch() }

        // 200 malformed JSON.
        CodexFixtureServer.body = Data("{truncated".utf8)
        await #expect(throws: ProviderError.unexpectedFormat("invalid JSON")) { _ = try await provider.fetch() }

        // 200 unrelated JSON object missing rate_limit.
        CodexFixtureServer.body = Data(#"{"status":"ok"}"#.utf8)
        await #expect(throws: ProviderError.unexpectedFormat("missing rate_limit")) { _ = try await provider.fetch() }

        // 200 rate_limit present but empty (no windows).
        CodexFixtureServer.body = Data(#"{"plan_type":"plus","rate_limit":{}}"#.utf8)
        await #expect(throws: ProviderError.unexpectedFormat("missing windows")) { _ = try await provider.fetch() }

        // Offline network error.
        CodexFixtureServer.error = URLError(.notConnectedToInternet)
        await #expect(throws: ProviderError.network("notConnectedToInternet")) { _ = try await provider.fetch() }
        CodexFixtureServer.error = nil

        // Expired JWT login fails locally without hitting the network.
        let expiredJWT = makeJWT(payload: ["exp": Date().timeIntervalSince1970 - 30])
        let expiredAuth = try tempAuthFile(#"{"tokens":{"access_token":"\#(expiredJWT)"}}"#)
        defer { try? FileManager.default.removeItem(at: expiredAuth.deletingLastPathComponent()) }
        let beforeCount = CodexFixtureServer.requestCount
        let expiredProvider = CodexProvider(session: session, authFile: expiredAuth)
        await #expect(throws: ProviderError.loginExpired) { _ = try await expiredProvider.fetch() }
        #expect(CodexFixtureServer.requestCount == beforeCount)

        // Missing auth.json reports not configured and isConfigured() == false.
        let missing = auth.deletingLastPathComponent().appendingPathComponent("missing.json")
        let unconfigured = CodexProvider(session: session, authFile: missing)
        #expect(!unconfigured.isConfigured())
        await #expect(throws: ProviderError.notConfigured) { _ = try await unconfigured.fetch() }
    }

    // MARK: Codex history & activity parsing

    private func tokenCountLine(_ ts: String, total: (Int, Int, Int), last: (Int, Int, Int), cacheWrite: Int = 0) -> String {
        """
        {"timestamp":"\(ts)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(total.0),"cached_input_tokens":\(total.1),"output_tokens":\(total.2)},"last_token_usage":{"input_tokens":\(last.0),"cached_input_tokens":\(last.1),"cache_write_input_tokens":\(cacheWrite),"output_tokens":\(last.2)}}}}
        """
    }

    private func codexLine(_ ts: String, _ type: String, _ payload: String) -> String {
        #"{"timestamp":"\#(ts)","type":"\#(type)","payload":\#(payload)}"#
    }

    @Test func codexParserCountsTokensDeduplicatesRepeatsAndSkipsForkReplay() throws {
        // Basic split of cached_input_tokens and repeated total deduplication.
        var parser = CodexLogParser()
        let lines = [
            codexLine("2026-09-25T10:00:00.000Z", "session_meta", #"{"id":"a","timestamp":"2026-09-25T10:00:00.000Z","cwd":"/tmp/x"}"#),
            codexLine("2026-09-25T10:00:01.000Z", "turn_context", #"{"cwd":"/tmp/x","model":"gpt-5.3-codex"}"#),
            tokenCountLine("2026-09-25T10:00:05.000Z", total: (100, 60, 10), last: (100, 60, 10)),
            tokenCountLine("2026-09-25T10:00:06.000Z", total: (100, 60, 10), last: (100, 60, 10)), // repeat
            tokenCountLine("2026-09-25T10:00:07.000Z", total: (250, 100, 25), last: (150, 40, 15), cacheWrite: 10),
        ]
        let records = lines.compactMap { parser.consume(line: Data($0.utf8)) }
        #expect(records.count == 2)
        #expect(records[0].model == "gpt-5.3-codex")
        #expect(records[0].tokens == TokenCounts(input: 40, output: 10, cacheWrite: 0, cacheRead: 60))
        #expect(records[1].tokens == TokenCounts(input: 100, output: 15, cacheWrite: 10, cacheRead: 40))

        // Fork replay: parent lines stamped at fork instant AND post-fork duplicate of parent total are skipped.
        var fork = CodexLogParser()
        let forkLines = [
            codexLine("2026-09-25T10:00:00.100Z", "session_meta", #"{"id":"child","forked_from_id":"parent","timestamp":"2026-09-25T10:00:00.000Z"}"#),
            codexLine("2026-09-25T10:00:00.100Z", "turn_context", #"{"model":"gpt-5.4"}"#),
            tokenCountLine("2026-09-25T10:00:00.100Z", total: (1000, 0, 100), last: (1000, 0, 100)),
            tokenCountLine("2026-09-25T10:00:00.100Z", total: (3000, 0, 300), last: (2000, 0, 200)),
            tokenCountLine("2026-09-25T10:00:02.000Z", total: (3000, 0, 300), last: (2000, 0, 200)), // post-fork duplicate
            tokenCountLine("2026-09-25T10:00:09.000Z", total: (3500, 100, 330), last: (500, 100, 30)),
        ]
        let forkRecords = forkLines.compactMap { fork.consume(line: Data($0.utf8)) }
        #expect(forkRecords.count == 1)
        #expect(forkRecords[0].model == "gpt-5.4")
        #expect(forkRecords[0].tokens == TokenCounts(input: 400, output: 30, cacheRead: 100))

        // State round-trip via both fast state encoding and Foundation Codable.
        let fastBytes = parser.encodeState()
        let fastDecoded = try #require(fastBytes.withUnsafeBytes { CodexLogParser.decodeState($0) })
        #expect(fastDecoded == parser)
        var resumed = try JSONDecoder().decode(CodexLogParser.self, from: JSONEncoder().encode(parser))
        let dupAfterResume = resumed.consume(line: Data(tokenCountLine("2026-09-25T10:00:08.000Z", total: (250, 100, 25), last: (150, 40, 15)).utf8))
        #expect(dupAfterResume == nil)
        let nextAfterResume = resumed.consume(line: Data(tokenCountLine("2026-09-25T10:00:09.000Z", total: (300, 100, 30), last: (50, 0, 5)).utf8))
        let afterResume = try #require(nextAfterResume)
        #expect(afterResume.model == "gpt-5.3-codex" && afterResume.tokens.input == 50)
    }

    @Test func codexParserCountsActivityToolsEditsSpeedAndSuppressesSubagentAndFork() {
        var parser = CodexLogParser()
        var events: [StatEvent] = []
        let patch = #"*** Begin Patch\n*** Add File: a.swift\n+one\n+two\n*** Update File: b.swift\n@@\n-old\n+new\n*** End Patch"#
        let lines = [
            codexLine("2026-09-25T10:00:00.000Z", "session_meta", #"{"id":"s","cwd":"/tmp"}"#),
            codexLine("2026-09-25T10:00:01.000Z", "event_msg", #"{"type":"task_started","turn_id":"t"}"#),
            codexLine("2026-09-25T10:00:02.000Z", "event_msg", #"{"type":"item_completed","item":{"type":"UserMessage","id":"u"}}"#),
            codexLine("2026-09-25T10:00:04.000Z", "event_msg", #"{"type":"item_completed","item":{"type":"CommandExecution","id":"c","aggregated_output":"ok"}}"#),
            codexLine("2026-09-25T10:00:05.000Z", "event_msg", #"{"type":"item_completed","item":{"type":"Extension","id":"e","kind":"web.search","results":[]}}"#),
            codexLine("2026-09-25T10:00:06.000Z", "event_msg", #"{"type":"item_completed","item":{"type":"McpToolCall","id":"m"}}"#),
            codexLine("2026-09-25T10:00:07.000Z", "event_msg", #"{"type":"item_completed","item":{"type":"FileChange","changes":{"foo.swift":{"type":"add","content":"a\nb\n"},"bar.swift":{"type":"update","unified_diff":"--- a/bar.swift\n+++ b/bar.swift\n@@ -1 +1 @@\n-x\n+y\n+z\n"}}}}"#),
            codexLine("2026-09-25T10:00:11.000Z", "token_usage_record", #"{"usage":{"input_tokens":100,"output_tokens":300}}"#),
            codexLine("2026-09-25T10:00:12.000Z", "response_item", #"{"type":"custom_tool_call","name":"exec","input":"await Promise.all([a(), b()])"}"#),
            codexLine("2026-09-25T10:00:13.000Z", "event_msg", #"{"type":"item_completed","item":{"type":"ContextCompaction","id":"cc"}}"#),
            codexLine("2026-09-25T10:00:14.000Z", "response_item", #"{"type":"function_call","name":"shell","arguments":"{}"}"#),
            codexLine("2026-09-25T10:00:15.000Z", "response_item", #"{"type":"custom_tool_call","name":"apply_patch","input":"\#(patch)"}"#),
            codexLine("2026-09-25T10:00:20.000Z", "event_msg", #"{"type":"task_complete","duration_ms":19000}"#),
        ]
        for line in lines { _ = parser.consume(line: Data(line.utf8)) { events.append($0) } }
        var totals: [String: Int64] = [:]
        for e in events { for (k, v) in e.values { totals[k, default: 0] += v } }
        #expect(totals[StatKey.prompts] == 1)
        #expect(totals[StatKey.tool("Shell")] == 2)
        #expect(totals[StatKey.tool("Web")] == 1)
        #expect(totals[StatKey.tool("MCP")] == 1)
        #expect(totals[StatKey.tool("Edit")] == 2)
        #expect(totals[StatKey.linesAdded] == 7)    // 2 (add) + 2 (update) + 3 (patch)
        #expect(totals[StatKey.linesRemoved] == 2)  // 1 (update) + 1 (patch)
        #expect(totals[StatKey.compactions] == 1)
        #expect(totals[StatKey.parallel] == 1)
        #expect(totals[StatKey.agentMillis] == 19_000)
        #expect(totals[StatKey.speedTokens] == 300 && totals[StatKey.speedMillis] == 10_000 && totals[StatKey.speedSamples] == 1)

        // Subagent suppresses prompts; fork replay suppresses pre-fork activity.
        var sub = CodexLogParser()
        var subEvents: [StatEvent] = []
        _ = sub.consume(line: Data(codexLine("2026-09-25T10:00:00.000Z", "session_meta", #"{"id":"s","parent_thread_id":"p"}"#).utf8))
        _ = sub.consume(line: Data(codexLine("2026-09-25T10:00:01.000Z", "event_msg", #"{"type":"item_completed","item":{"type":"UserMessage"}}"#).utf8)) { subEvents.append($0) }
        #expect(subEvents.isEmpty)

        var fork = CodexLogParser()
        var forkEvents: [StatEvent] = []
        _ = fork.consume(line: Data(codexLine("2026-09-25T10:00:10.000Z", "session_meta", #"{"id":"f","forked_from_id":"p"}"#).utf8))
        _ = fork.consume(line: Data(codexLine("2026-09-25T10:00:10.000Z", "event_msg", #"{"type":"item_completed","item":{"type":"CommandExecution"}}"#).utf8)) { forkEvents.append($0) }
        _ = fork.consume(line: Data(codexLine("2026-09-25T10:00:30.000Z", "event_msg", #"{"type":"item_completed","item":{"type":"CommandExecution"}}"#).utf8)) { forkEvents.append($0) }
        #expect(forkEvents.count == 1)
    }

    @Test func codexIngestIsIncrementalRewriteSafeAndZeroCostWhenAbsent() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-codex-ingest-\(UUID().uuidString)")
        let sessions = dir.appendingPathComponent("sessions/2026/09/25")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try UsageStore(path: dir.appendingPathComponent("usage.sqlite"))

        // Absent Codex folders: codexLogRoots is empty and ingestCodex does zero work.
        let emptyHome = dir.appendingPathComponent("no-codex")
        try FileManager.default.createDirectory(at: emptyHome, withIntermediateDirectories: true)
        #expect(Paths.codexLogRoots(home: emptyHome, env: [:]).isEmpty)
        let emptyResult = try await store.ingestCodex(roots: [])
        #expect(emptyResult.filesScanned == 0 && emptyResult.bytesRead == 0 && emptyResult.recordsAdded == 0)

        // Initial ingest with one response and one tool call.
        let file = sessions.appendingPathComponent("rollout-1.jsonl")
        let initialLines = [
            codexLine("2026-09-25T10:00:00.000Z", "session_meta", #"{"id":"s1"}"#),
            codexLine("2026-09-25T10:00:01.000Z", "turn_context", #"{"model":"gpt-5.3-codex"}"#),
            codexLine("2026-09-25T10:00:03.000Z", "event_msg", #"{"type":"item_completed","item":{"type":"CommandExecution"}}"#),
            tokenCountLine("2026-09-25T10:00:05.000Z", total: (100, 20, 10), last: (100, 20, 10)),
        ].joined(separator: "\n") + "\n"
        try initialLines.write(to: file, atomically: true, encoding: .utf8)

        let sessionsRoot = dir.appendingPathComponent("sessions")
        var r = try await store.ingestCodex(roots: [sessionsRoot])
        #expect(r.filesScanned == 1 && r.recordsAdded == 1)

        // Unchanged file is skipped completely.
        r = try await store.ingestCodex(roots: [sessionsRoot])
        #expect(r.filesScanned == 0 && r.recordsAdded == 0)

        // Append a new response + partial trailing line: only the complete line counts.
        let secondLine = tokenCountLine("2026-09-25T10:00:09.000Z", total: (180, 20, 15), last: (80, 0, 5))
        let fh = try FileHandle(forWritingTo: file)
        try fh.seekToEnd()
        try fh.write(contentsOf: Data((secondLine + "\n{\"partial").utf8))
        try fh.close()
        r = try await store.ingestCodex(roots: [sessionsRoot])
        #expect(r.filesScanned == 1 && r.recordsAdded == 1)

        // Atomic rewrite (new inode!) with the same prefix + one brand-new response: must NOT double count prefix or tool call.
        let thirdLine = tokenCountLine("2026-09-25T10:00:15.000Z", total: (230, 20, 25), last: (50, 0, 10))
        try (initialLines + secondLine + "\n" + thirdLine + "\n").write(to: file, atomically: true, encoding: .utf8)
        r = try await store.ingestCodex(roots: [sessionsRoot])
        #expect(r.filesScanned == 1 && r.recordsAdded == 1)

        let rows = try await store.daily(since: "2026-01-01")
        #expect(rows.count == 1)
        #expect(rows[0].provider == .codex && rows[0].model == "gpt-5.3-codex")
        #expect(rows[0].tokens == TokenCounts(input: 210, output: 25, cacheRead: 20))

        let stats = try await store.stats(since: "2026-01-01")
        #expect(stats.first { $0.key == StatKey.tool("Shell") }?.value == 1)
        #expect(stats.first { $0.key == StatKey.responses }?.value == 3)

        // Pricing: models.dev openai provider prices Codex models.
        let modelsDev = Data(#"{"openai":{"models":{"gpt-5.3-codex":{"cost":{"input":2.5,"output":10,"cache_read":0.25}}}}}"#.utf8)
        let prices = try PriceTable.parse(modelsDev, fetchedAt: Date())
        let cost = try #require(prices.cost(rows[0]))
        let costs: [Double] = [210 * 2.5, 25 * 10, 20 * 0.25]
        let expected = costs.reduce(0, +) / 1_000_000
        #expect(abs(cost - expected) < 1e-12)
    }
}
