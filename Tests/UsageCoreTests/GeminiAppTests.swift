import Foundation
import Testing
@testable import UsageCore

/// Answers as gemini.google.com would, by cookie and account index.
private final class GeminiServer: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var pages: [String: String] = [:]
    nonisolated(unsafe) static var requests: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
        let path = request.url!.path
        let index = path.hasPrefix("/u/") ? String(path.dropFirst(3).prefix(1)) : "0"
        let key = cookie.replacingOccurrences(of: "__Secure-1PSID=", with: "") + "/" + index
        Self.requests.append(key)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((Self.pages[key] ?? "<html>Sign in</html>").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func page(weekly: Double, session: Double = 0) -> String {
    """
    )]}'
    [{"data":{"viewer":{"if_can_see_usage_limits":{"rpcs":{"getUsageInfo":{"pools":[
      {"poolType":"GXU_WEEKLY","percentageUsed":\(weekly),"gxu":{"windowRefreshesAt":"2026-01-08T00:00:00Z"}},
      {"poolType":"GXU_FIVE_HOURLY","percentageUsed":\(session),"gxu":{"windowRefreshesAt":"2026-01-01T05:00:00Z"}},
      {"poolType":"SOMETHING_NEW","percentageUsed":0.9}
    ]}}}}}},{"hasNext":false}]
    """
}

@Suite(.serialized) struct GeminiAppTests {
    private func provider(
        _ profiles: [String], known: GeminiAppProvider.Account? = nil,
        found: @escaping @Sendable (GeminiAppProvider.Account) -> Void = { _ in }
    ) -> GeminiAppProvider {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GeminiServer.self]
        GeminiServer.requests = []
        return GeminiAppProvider(
            known: known, session: URLSession(configuration: config),
            logins: { profiles.map { ($0, ["__Secure-1PSID": $0]) } }, found: found)
    }

    @Test func readsBothPoolsAndIgnoresOthers() throws {
        let windows = try #require(try GeminiAppAPI.windows(from: Data(page(weekly: 0.25, session: 0.5).utf8)))
        #expect(windows.map(\.id) == ["session", "weekly"])
        #expect(windows.map(\.usedPercent) == [50, 25])
        #expect(windows[1].resetsAt == parseISODate("2026-01-08T00:00:00Z"))
        #expect(windows[1].durationSeconds == 7 * 86400)
    }

    @Test func signedOutIsNotAnError() throws {
        #expect(try GeminiAppAPI.windows(from: Data("<!doctype html>".utf8)) == nil)
        #expect(try GeminiAppAPI.windows(from: Data(#"[{"data":{"viewer":{}}}]"#.utf8)) == nil)
    }

    @Test func aChangedPageSaysSo() {
        #expect(throws: ProviderError.self) { try GeminiAppAPI.windows(from: Data("{}".utf8)) }
        let empty = #"[{"data":{"viewer":{"rpcs":{"getUsageInfo":{"pools":[]}}}}}]"#
        #expect(throws: ProviderError.self) { try GeminiAppAPI.windows(from: Data(empty.utf8)) }
    }

    @Test func requestKeepsTheLoginInTheHeader() {
        let request = GeminiAppAPI.request(cookieHeader: "a=secret", account: 2)
        #expect(request.url!.absoluteString.hasPrefix("https://gemini.google.com/u/2/_/BardChatUi/graphql/"))
        #expect(!request.url!.absoluteString.contains("secret"))
        #expect(request.value(forHTTPHeaderField: "Cookie") == "a=secret")
    }

    @Test func picksTheAccountInUse() async throws {
        GeminiServer.pages = ["Home/0": page(weekly: 0.01), "Work/0": page(weekly: 0.02), "Work/1": page(weekly: 0.4)]
        nonisolated(unsafe) var account: GeminiAppProvider.Account?
        let snapshot = try await provider(["Home", "Work"], found: { account = $0 }).fetch()
        #expect(snapshot.windows.last?.usedPercent == 40)
        #expect(account == .init(profile: "Work", index: 1))
    }

    @Test func looksPastAFirstAccountWithoutLimits() async throws {
        GeminiServer.pages = ["Home/1": page(weekly: 0.3)]
        let snapshot = try await provider(["Home"]).fetch()
        #expect(snapshot.windows.last?.usedPercent == 30)
    }

    @Test func aKnownAccountIsOneRequest() async throws {
        GeminiServer.pages = ["Home/0": page(weekly: 0.5), "Work/1": page(weekly: 0.1)]
        let snapshot = try await provider(["Home", "Work"], known: .init(profile: "Work", index: 1)).fetch()
        #expect(snapshot.windows.last?.usedPercent == 10)
        #expect(GeminiServer.requests == ["Work/1"])
    }

    @Test func signedOutEverywhereAsksForALogin() async {
        GeminiServer.pages = [:]
        await #expect(throws: ProviderError.loginExpired) { try await provider(["Home"]).fetch() }
        await #expect(throws: ProviderError.notConfigured) { try await provider([]).fetch() }
    }
}
