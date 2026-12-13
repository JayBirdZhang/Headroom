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

        // API-key-only auth.json has no subscription login.
        #expect(throws: ProviderError.notConfigured) {
            try CodexCredentials.parse(Data(#"{"OPENAI_API_KEY":"sk-test-only"}"#.utf8))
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
}
