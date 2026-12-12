import Foundation
import Testing
@testable import UsageCore

/// Google as this session sees it: which Cookie headers get limits, and what a renewal answers.
private final class Google: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var accepts: (String) -> Bool = { _ in false }
    nonisolated(unsafe) static var renewal: (status: Int, setCookie: String?) = (401, nil)
    /// What gemini.google.com answers when it doesn't accept the cookies.
    nonisolated(unsafe) static var refusal = 200
    nonisolated(unsafe) static var seen: [(host: String, cookie: String)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let host = request.url!.host()!, cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
        Self.seen.append((host, cookie))
        let isRenewal = host == "accounts.google.com"
        let body = isRenewal ? "[]" : Self.accepts(cookie)
            ? #"[{"data":{"viewer":{"rpcs":{"getUsageInfo":{"pools":[{"poolType":"GXU_WEEKLY","percentageUsed":0.25}]}}}}}]"# : "<html>Sign in</html>"
        let response = HTTPURLResponse(
            url: request.url!, statusCode: isRenewal ? Self.renewal.status : Self.accepts(cookie) ? 200 : Self.refusal, httpVersion: nil,
            headerFields: isRenewal ? Self.renewal.setCookie.map { ["Set-Cookie": $0] } : nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct GeminiSessionTests {
    private let urls: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Google.self]
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }()

    private func cookie(_ name: String, _ value: String, domain: String = ".google.com") -> HTTPCookie {
        HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: "/", .secure: "TRUE"])!
    }

    private var signedIn: [HTTPCookie] {
        [cookie("__Secure-1PSID", "login"), cookie("__Secure-1PSIDTS", "stamp"), cookie("SID", "wide"), cookie("ACCOUNT_CHOOSER", "no", domain: "accounts.google.com")]
    }

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("headroom-test-\(UUID().uuidString)/gemini-session.json")
    }

    @Test func keepsNoMoreCookiesThanGoogleNeeds() async throws {
        Google.seen = []
        Google.accepts = { $0.contains("__Secure-1PSID=login") }
        let connected = try #require(try await GeminiSession.connect(signedIn, email: "a@b.c", over: urls))
        #expect(connected.session.cookies == ["__Secure-1PSID": "login", "__Secure-1PSIDTS": "stamp"])
        #expect(connected.snapshot.windows.map(\.usedPercent) == [25])
        #expect(Google.seen.count == 1)

        Google.accepts = { $0.contains("SID=wide") }
        let wide = try #require(try await GeminiSession.connect(signedIn, email: nil, over: urls))
        // Never one that belongs to the sign-in page alone.
        #expect(Set(wide.session.cookies.keys) == ["__Secure-1PSID", "__Secure-1PSIDTS", "SID"])

        Google.accepts = { _ in false }
        #expect(try await GeminiSession.connect(signedIn, email: nil, over: urls) == nil)
    }

    @Test func knowsWhenGoogleHasSignedIn() {
        #expect(!GeminiSession.isSignedIn([cookie("NID", "x")]))
        #expect(!GeminiSession.isSignedIn([cookie("__Secure-1PSID", "x", domain: ".example.com")]))
        #expect(GeminiSession.isSignedIn([cookie("__Secure-1PSID", "x")]) && !GeminiSession.isComplete([cookie("__Secure-1PSID", "x")]))
        #expect(GeminiSession.isComplete(signedIn))
    }

    @Test func aStaleStampIsRenewedOnceAndSaved() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try GeminiSession(email: "a@b.c", cookies: ["__Secure-1PSID": "login", "__Secure-1PSIDTS": "old"]).save(to: file)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).count == 1)

        Google.seen = []
        Google.accepts = { $0.contains("TS=new") }
        Google.renewal = (200, "__Secure-1PSIDTS=new; Domain=.google.com; Path=/; Secure, OTHER=x; Domain=.google.com; Path=/")
        let provider = GeminiSessionProvider(urls: urls, file: file)
        #expect(try await provider.fetch().windows.count == 1)
        #expect(Google.seen.map(\.host) == ["gemini.google.com", "accounts.google.com", "gemini.google.com"])
        #expect(GeminiSession.load(from: file) == GeminiSession(email: "a@b.c", cookies: ["__Secure-1PSID": "login", "__Secure-1PSIDTS": "new"]))
        // From then on one request is enough.
        #expect(try await provider.fetch().windows.count == 1 && Google.seen.count == 4)
    }

    @Test func anEndedSignInAsksForANewOne() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let provider = GeminiSessionProvider(urls: urls, file: file)
        await #expect(throws: ProviderError.loginExpired) { try await provider.fetch() }
        try GeminiSession(email: nil, cookies: ["__Secure-1PSID": "login"]).save(to: file)
        Google.accepts = { _ in false }
        for renewal in [(401, nil), (400, nil), (302, nil), (200, nil), (200, "__Secure-1PSIDTS=new; Domain=.google.com; Path=/")] as [(Int, String?)] {
            Google.renewal = renewal
            for refusal in [200, 302, 401] {
                Google.refusal = refusal
                await #expect(throws: ProviderError.loginExpired) { try await provider.fetch() }
            }
        }
        Google.refusal = 200
        #expect(GeminiSession.load(from: file)?.cookies == ["__Secure-1PSID": "login"])
    }

    @Test func aRenewalNeverBringsBackALoginThatIsGone() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let old = GeminiSession(email: "a@b.c", cookies: ["__Secure-1PSID": "a"])
        let renewed = GeminiSession(email: "a@b.c", cookies: ["__Secure-1PSID": "a", "__Secure-1PSIDTS": "new"])
        let other = GeminiSession(email: "x@y.z", cookies: ["__Secure-1PSID": "b"])
        try old.save(to: file)
        GeminiSession.forget(file)
        renewed.save(to: file, replacing: old)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try other.save(to: file)
        renewed.save(to: file, replacing: old)
        #expect(GeminiSession.load(from: file) == other)
    }
}
