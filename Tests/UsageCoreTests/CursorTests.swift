import Foundation
import os
import SQLite3
import Testing
@testable import UsageCore

// Generated with OpenSSL using PBKDF2-SHA1("password", "saltysalt", 1003).
private let cursorJWT = "h.eyJzdWIiOiJhdXRoMHxmaXh0dXJlIiwiZXhwIjo0MTAyNDQ0ODAwfQ.sig"
private let cursorEncrypted = "cursor-safe-storage:v1:djEwrS58+0ZzxnKlwnrprtUXHiXXTvJ/CUpQ5ZpzulDtMs4Qqd5bRbZ7LeSisrH1fnUdrkJ/jvzInMosAUPAt0gO8A=="
private let cursorPassword = Data("password".utf8)

private final class CursorServer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        #expect(request.url?.absoluteString == "https://cursor.com/api/usage-summary")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Headroom")
        let prefix = "WorkosCursorSessionToken="
        let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
        #expect(cookie.hasPrefix(prefix))
        let user = cookie.dropFirst(prefix.count).components(separatedBy: "%3A%3A")[0]

        var status = 200
        var body = #"{"membershipType":"pro","individualUsage":{"plan":{"totalPercentUsed":10}}}"#
        switch user {
        case "fixture", "browser-fixture": break
        case "status401": status = 401
        case "status403": status = 403
        case "status429": status = 429
        case "status500": status = 500
        case "unlimited": body = #"{"isUnlimited":true,"individualUsage":{"plan":{"totalPercentUsed":10}}}"#
        case "nolimit": body = #"{"membershipType":"pro"}"#
        case "badjson": body = "<html>"
        default: Issue.record("Unexpected session cookie")
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// A connection to a fixture database, shaped like VS Code's. Kept open, it keeps the WAL.
private final class CursorDatabase {
    private var handle: OpaquePointer?

    init(_ url: URL) throws {
        try #require(sqlite3_open(url.path, &handle) == SQLITE_OK)
        try run("CREATE TABLE IF NOT EXISTS ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB)")
    }

    deinit { sqlite3_close(handle) }

    func run(_ sql: String) throws {
        try #require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    }

    /// `value` is a SQL literal.
    func store(_ value: String, key: String = "cursorAuth/accessToken") throws {
        try run("INSERT INTO ItemTable VALUES ('\(key)', \(value))")
    }
}

@Suite struct CursorTests {
    // MARK: Mapping

    @Test func mapsPlanUsage() throws {
        let s = try snapshot(#"""
        {"membershipType":"pro","billingCycleStart":"2026-09-23T10:27:04.000Z","billingCycleEnd":"2026-10-23T10:27:04.000Z",
         "individualUsage":{"plan":{"enabled":true,"used":388,"limit":2000,"totalPercentUsed":19.4,"autoPercentUsed":2.5,"apiPercentUsed":36.3},
                            "onDemand":{"enabled":true,"used":450,"limit":1000}}}
        """#)
        #expect(s.provider == .cursor)
        #expect(s.plan == "Pro")
        #expect(s.windows.map(\.id) == ["monthly", "monthly-auto", "monthly-api"])
        #expect(s.windows.map(\.title) == ["Billing cycle", "Auto", "API models"])
        #expect(abs(s.windows[0].remainingPercent - 80.6) < 0.001)
        #expect(s.windows[0].resetsAt == parseISODate("2026-10-23T10:27:04.000Z"))
        #expect(s.windows[0].durationSeconds == 30 * 86400)
        #expect(s.windows[0].kind == .other)
        #expect(!s.windows[0].isModelSpecific && s.windows[1].isModelSpecific && s.windows[2].isModelSpecific)
        #expect(s.extraUsage == ExtraUsageSpend(used: 4.5, limit: 10, currency: "USD"))
    }

    @Test func cycleWithoutAStartLastsTheCalendarMonth() throws {
        let s = try snapshot(#"""
        {"billingCycleEnd":"2026-03-15T00:00:00Z","individualUsage":{"plan":{"totalPercentUsed":1}}}
        """#)
        #expect(s.windows.first?.durationSeconds == 28 * 86400)
    }

    @Test func fallsBackToCentsAndTeamPool() throws {
        let cents = try snapshot(#"{"individualUsage":{"plan":{"used":500,"limit":2000}}}"#)
        #expect(cents.windows.map(\.remainingPercent) == [75])
        let pooled = try snapshot(#"{"membershipType":"enterprise","teamUsage":{"pooled":{"used":100,"limit":400}}}"#)
        #expect(pooled.windows.map(\.remainingPercent) == [75])
        #expect(pooled.plan == "Enterprise")
        let unlimited = try snapshot(#"{"isUnlimited":true,"individualUsage":{"plan":{"totalPercentUsed":10}}}"#)
        #expect(unlimited.windows.isEmpty)
    }

    @Test func fallsBackToTeamOnDemandSpend() throws {
        let team = try snapshot(#"{"teamUsage":{"onDemand":{"enabled":true,"used":450,"limit":1000}}}"#)
        #expect(team.extraUsage == ExtraUsageSpend(used: 4.5, limit: 10, currency: "USD"))
        let individual = try snapshot(#"{"individualUsage":{"onDemand":{"enabled":true,"used":100}},"teamUsage":{"onDemand":{"enabled":true,"used":450}}}"#)
        #expect(individual.extraUsage == ExtraUsageSpend(used: 1, limit: nil, currency: "USD"))
        let disabled = try snapshot(#"{"teamUsage":{"onDemand":{"enabled":false,"used":0}}}"#)
        #expect(disabled.extraUsage == nil)
        let priorSpend = try snapshot(#"{"teamUsage":{"onDemand":{"enabled":false,"used":450}}}"#)
        #expect(priorSpend.extraUsage?.used == 4.5)
    }

    @Test func nothingToShowIsNoPlan() throws {
        #expect(throws: ProviderError.noPlan("unlimited")) {
            try CursorUsageAPI.limitedSnapshot(from: summary(#"{"isUnlimited":true,"individualUsage":{"plan":{"totalPercentUsed":10}}}"#))
        }
        #expect(throws: ProviderError.noPlan("no usage limit")) {
            try CursorUsageAPI.limitedSnapshot(from: summary(#"{"membershipType":"pro","individualUsage":{"plan":{"used":5,"limit":0}}}"#))
        }
    }

    @Test func answersWithoutALimitAreTypedErrors() async {
        let cases: [(String, ProviderError)] = [
            ("unlimited", .noPlan("unlimited")),
            ("nolimit", .noPlan("no usage limit")),
            ("badjson", .unexpectedFormat("invalid JSON")),
        ]
        for (user, error) in cases {
            let app = provider(stored: jwt(user: user), optedIn: true)
            await #expect(throws: error) { try await app.fetch() }
        }
    }

    // MARK: Stored login

    @Test func appTokenBecomesSessionCookie() {
        let token = jwt(user: "user_ABC123")
        #expect(CursorAppAuth.cookieHeader(accessToken: token) == "WorkosCursorSessionToken=user_ABC123%3A%3A\(token)")
        #expect(CursorAppAuth.cookieHeader(accessToken: jwt(user: "x;y")) == nil)
        #expect(CursorAppAuth.cookieHeader(accessToken: token + "\r\nX: y") == nil)
        #expect(CursorAppAuth.decode(Data("\"tok\"".utf8)) == "tok")
        #expect(CursorAppAuth.decode("tok".data(using: .utf16LittleEndian)!) == "tok")
    }

    @Test func readsUTF16AndQuotedValuesFromItemTable() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("state.vscdb")
        let writer = try CursorDatabase(db)
        try writer.store("X'74006F006B00'", key: "utf16")
        try writer.store("'\"tok\"'", key: "quoted")
        try writer.store("''", key: "empty")

        #expect(CursorAppAuth.readItem("utf16", db: db) == "tok")
        #expect(CursorAppAuth.readItem("quoted", db: db) == "tok")
        #expect(CursorAppAuth.readItem("empty", db: db) == "")
        #expect(CursorAppAuth.readItem("absent", db: db) == "")
        #expect(CursorAppAuth.readItem("absent", db: root.appendingPathComponent("missing")) == nil)
        #expect(CursorAppAuth.storedAccessToken(db: db) == nil)
    }

    @Test func snapshotSeesCommittedWALWithoutTouchingCursorsFiles() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("state.vscdb")
        let writer = try CursorDatabase(db)
        try writer.run("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; PRAGMA wal_checkpoint(TRUNCATE)")
        try writer.store("'in-the-wal'")

        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let contents = try files.map { try Data(contentsOf: $0) }
        #expect(CursorAppAuth.storedAccessToken(db: db) == "in-the-wal")
        #expect(Set(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) == Set(files))
        #expect(try files.map { try Data(contentsOf: $0) } == contents)

        // An open transaction isn't a login yet.
        try writer.run("BEGIN IMMEDIATE")
        try writer.store("'uncommitted'")
        #expect(CursorAppAuth.storedAccessToken(db: db) == "in-the-wal")
        try writer.run("ROLLBACK")
    }

    @Test func detectionOpensTheDatabaseOnlyAfterItChanges() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("state.vscdb")
        var reads = 0
        let read: (URL) -> String? = {
            reads += 1
            return CursorAppAuth.readItem(CursorAppAuth.tokenKey, db: $0)
        }
        func detect() -> Bool { CursorAppAuth.hasStoredLogin(db: db, read: read) }

        #expect(!detect())
        #expect(reads == 0)

        let writer = try CursorDatabase(db)
        #expect(!detect())
        #expect(!detect())
        #expect(reads == 1)

        try writer.store("'tok'")
        #expect(detect())
        #expect(detect())
        #expect(reads == 2)

        // Switching to a WAL, then writing only to it.
        try writer.run("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0")
        try writer.store("'tok'")
        #expect(detect())
        #expect(detect())
        #expect(reads == 3)
        let unchanged = try FileManager.default.attributesOfItem(atPath: db.path)[.modificationDate] as? Date
        try writer.run("DELETE FROM ItemTable")
        #expect(try FileManager.default.attributesOfItem(atPath: db.path)[.modificationDate] as? Date == unchanged)
        #expect(!detect())
        #expect(!detect())
        #expect(reads == 4)

        try FileManager.default.removeItem(at: db)
        #expect(!detect())
        #expect(reads == 4)
        withExtendedLifetime(writer) {}
    }

    @Test func detectionCachesEachPathApartAndRetriesAFailedRead() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let signedIn = root.appendingPathComponent("in.vscdb")
        let signedOut = root.appendingPathComponent("out.vscdb")
        try CursorDatabase(signedIn).store("'tok'")
        _ = try CursorDatabase(signedOut)

        for _ in 0..<2 {
            #expect(CursorAppAuth.hasStoredLogin(db: signedIn))
            #expect(!CursorAppAuth.hasStoredLogin(db: signedOut))
        }

        let busy = root.appendingPathComponent("busy.vscdb")
        try CursorDatabase(busy).store("'tok'")
        #expect(!CursorAppAuth.hasStoredLogin(db: busy, read: { _ in nil }))
        #expect(CursorAppAuth.hasStoredLogin(db: busy))
    }

    @Test func isConfiguredAsksTheCachedCheckNotTheToken() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let signedIn = root.appendingPathComponent("in.vscdb")
        let signedOut = root.appendingPathComponent("out.vscdb")
        try CursorDatabase(signedIn).store("'tok'")
        _ = try CursorDatabase(signedOut)

        for (db, expected) in [(signedIn, true), (signedOut, false)] {
            let app = CursorProvider(
                session: fixtureSession(),
                storedToken: {
                    Issue.record("Detection must not read the token")
                    return nil
                },
                browserCookie: { _ in nil }, password: { _, _ in nil }, cache: SafeStorage.Cache(),
                isOptedIn: { false }, hasLogin: { CursorAppAuth.hasStoredLogin(db: db) })
            #expect(app.isConfigured() == expected)
        }
    }

    // MARK: Safe Storage

    @Test func safeStorageEnvelopes() throws {
        let cache = SafeStorage.Cache()
        func resolve(_ stored: String, now: Date = Date(timeIntervalSince1970: 0), password: Data = cursorPassword) throws -> String {
            try CursorAppAuth.resolve(stored, now: now, readPassword: { _, _ in password }, cache: cache, mayPrompt: true)
        }
        #expect(try resolve(cursorEncrypted) == cursorJWT)
        #expect(throws: ProviderError.loginExpired) {
            try resolve(cursorEncrypted, now: Date(timeIntervalSince1970: 4_102_444_770))
        }
        #expect(try CursorAppAuth.resolve(cursorJWT, readPassword: { _, _ in
            Issue.record("A plaintext token must never read a Safe Storage key")
            return nil
        }, cache: cache, mayPrompt: true) == cursorJWT)

        let malformed = ProviderError.unexpectedFormat("invalid encrypted login")
        for value in [
            "cursor-safe-storage:v1:!!!",
            cursorEncrypted.replacingOccurrences(of: ":v1:", with: ":v2:"),
            "cursor-safe-storage:v1:" + Data(repeating: 0, count: 19).base64EncodedString(),
            "cursor-safe-storage:v1:" + Data("v10short".utf8).base64EncodedString(),
            "cursor-safe-storage:v1:" + Data("v10".utf8).base64EncodedString(),
        ] {
            #expect(throws: malformed) {
                try CursorAppAuth.resolve(value, readPassword: { _, _ in
                    Issue.record("A malformed envelope must never read a Safe Storage key")
                    return nil
                }, cache: SafeStorage.Cache(), mayPrompt: true)
            }
        }
        #expect(throws: malformed) {
            try CursorAppAuth.resolve(cursorEncrypted, readPassword: { _, _ in Data("wrong".utf8) },
                                      cache: SafeStorage.Cache(), mayPrompt: true)
        }
    }

    @Test func usesLegacySafeStorageAccountAfterWrongKey() throws {
        var accounts: [String] = []
        let cache = SafeStorage.Cache()
        for _ in 0..<2 {
            let token = try CursorAppAuth.resolve(cursorEncrypted, readPassword: { service, account in
                #expect(service == "Cursor Safe Storage")
                accounts.append(account)
                return account == "Cursor" ? cursorPassword : Data("wrong".utf8)
            }, cache: cache, mayPrompt: true)
            #expect(token == cursorJWT)
        }
        #expect(accounts == ["Cursor Key", "Cursor"])
    }

    @Test func safeStorageSeparatesBrowserAndCursorKeys() {
        let cache = SafeStorage.Cache()
        var reads: [String] = []
        func key(_ service: String, _ account: String) -> Data? {
            SafeStorage.key(service: service, account: account, readPassword: { _, account in
                reads.append(account)
                return account == "Cursor Key" ? nil : cursorPassword
            }, cache: cache)
        }
        for _ in 0..<2 {
            #expect(key("Cursor Safe Storage", "Cursor Key") == nil)
            #expect(key("Chrome Safe Storage", "Chrome") != nil)
            #expect(key("Cursor Safe Storage", "Cursor") != nil)
        }
        #expect(reads == ["Cursor Key", "Chrome", "Cursor"])
    }

    @Test func deniedKeyIsCached() async {
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let app = CursorProvider(
            session: fixtureSession(), storedToken: { cursorEncrypted }, browserCookie: { _ in nil },
            password: { _, account in
                reads.withLock { $0.append(account) }
                return nil
            },
            cache: SafeStorage.Cache(), isOptedIn: { true })
        for _ in 0..<2 {
            await #expect(throws: ProviderError.keychainDenied) { try await app.fetch() }
        }
        #expect(reads.withLock { $0 } == ["Cursor Key", "Cursor"])
    }

    // MARK: Sources

    @Test func autoDetectionDoesNotReadKeychainOrBrowser() async {
        let cases: [(String?, ProviderError)] = [
            (cursorEncrypted, .keychainConsentRequired),
            (nil, .notConfigured),
            ("h.eyJleHAiOjB9.sig", .loginExpired),
        ]
        for (stored, error) in cases {
            let app = provider(stored: stored, optedIn: false)
            #expect(app.isConfigured() == (stored != nil))
            await #expect(throws: error) { try await app.fetch() }
        }
    }

    @Test func fetchesPlaintextAppLoginWithoutKeychain() async throws {
        let snapshot = try await provider(stored: cursorJWT, optedIn: false).fetch()
        #expect(snapshot.source == .cli)
        #expect(snapshot.plan == "Pro")
    }

    @Test func fetchesAppAndFallsBackAfterDenial() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent("state.vscdb")
        try CursorDatabase(db).store("'\(cursorEncrypted)'")

        for optedIn in [true, false] {
            let app = CursorProvider(
                session: fixtureSession(), storedToken: { CursorAppAuth.storedAccessToken(db: db) },
                browserCookie: { _ in
                    Issue.record("The app login must win")
                    return nil
                },
                password: { service, account in
                    #expect(service == "Cursor Safe Storage")
                    #expect(account == "Cursor Key")
                    return cursorPassword
                },
                cache: SafeStorage.Cache(), isOptedIn: { optedIn })
            let snapshot = try await app.fetch(userInitiated: !optedIn)
            #expect(snapshot.source == .cli)
            #expect(snapshot.plan == "Pro")
            if !optedIn {
                await #expect(throws: ProviderError.keychainConsentRequired) { try await app.fetch() }
            }

            let denied = CursorProvider(
                session: fixtureSession(), storedToken: { cursorEncrypted },
                browserCookie: { domain in
                    #expect(optedIn)
                    #expect(domain == "cursor.com")
                    return "browser-fixture"
                },
                password: { _, _ in nil },
                cache: SafeStorage.Cache(), isOptedIn: { optedIn })
            if optedIn {
                #expect(try await denied.fetch().source == .browser)
            } else {
                await #expect(throws: ProviderError.keychainDenied) { try await denied.fetch(userInitiated: true) }
            }
        }
    }

    @Test(arguments: [401, 403])
    func rejectedAppTokenFallsBackToTheBrowserOnlyWhenOptedIn(status: Int) async throws {
        let token = jwt(user: "status\(status)")
        let optedIn = provider(stored: token, optedIn: true, browser: { _ in "browser-fixture" })
        #expect(try await optedIn.fetch().source == .browser)

        let automatic = provider(stored: token, optedIn: false)
        for userInitiated in [false, true] {
            await #expect(throws: ProviderError.unauthorized(status: status)) {
                try await automatic.fetch(userInitiated: userInitiated)
            }
        }

        // With no usable cookie, the app login's error stands.
        for cookie in [nil, "bad value\r\n"] as [String?] {
            let app = provider(stored: token, optedIn: true, browser: { _ in cookie })
            await #expect(throws: ProviderError.unauthorized(status: status)) { try await app.fetch() }
        }
    }

    @Test func expiredAppTokenFallsBackToTheBrowser() async throws {
        let app = provider(stored: jwt(user: "fixture", exp: 0), optedIn: true) {
            $0 == "www.cursor.com" ? "browser-fixture" : nil
        }
        #expect(try await app.fetch().source == .browser)
    }

    @Test func otherFailuresDoNotReachTheBrowser() async {
        let cases: [(String, ProviderError)] = [
            ("status429", .rateLimited(retryAfter: nil)),
            ("status500", .httpStatus(500)),
        ]
        for (user, error) in cases {
            let app = provider(stored: jwt(user: user), optedIn: true)
            await #expect(throws: error) { try await app.fetch() }
        }
    }
}

private extension CursorTests {
    /// An unexpired plaintext token. The fixture server reads its user ID to choose the answer.
    func jwt(user: String, exp: Int = 4_102_444_800) -> String {
        let payload = Data(#"{"sub":"auth0|\#(user)","exp":\#(exp)}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return "h.\(payload).sig"
    }

    func fixtureSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CursorServer.self]
        return URLSession(configuration: config)
    }

    /// A provider with a made-up app login. Without a `browser` closure, any browser lookup fails the test.
    func provider(
        stored: String?, optedIn: Bool,
        browser: @escaping @Sendable (String) -> String? = { _ in
            Issue.record("Unexpected browser lookup")
            return nil
        }
    ) -> CursorProvider {
        CursorProvider(
            session: fixtureSession(), storedToken: { stored }, browserCookie: browser,
            password: { _, _ in
                Issue.record("Unexpected Keychain lookup")
                return nil
            },
            cache: SafeStorage.Cache(), isOptedIn: { optedIn })
    }

    @Test func anUnreadableAmountFailsTheReportRatherThanReadingAsZero() throws {
        for json in [
            #"{"individualUsage":{"plan":{"used":"12","limit":2000}}}"#,
            #"{"individualUsage":{"plan":{"used":12.5,"limit":2000}}}"#,
            #"{"individualUsage":{"plan":{"totalPercentUsed":10},"onDemand":{"enabled":true,"used":"300"}}}"#,
            #"{"individualUsage":[],"teamUsage":{"pooled":{"used":1,"limit":2}}}"#,
            #"{"isUnlimited":"no","individualUsage":{"plan":{"totalPercentUsed":10}}}"#,
        ] {
            #expect(throws: ProviderError.unexpectedFormat("invalid JSON"), "\(json)") { try summary(json) }
        }
        let blank = try summary(#"{"isUnlimited":null,"individualUsage":{"plan":{"used":null,"totalPercentUsed":10}},"teamUsage":null}"#)
        #expect(blank.individualUsage?.plan?.totalPercentUsed == 10)
    }

    func summary(_ json: String) throws -> CursorUsageAPI.Summary {
        try CursorUsageAPI.decode(Data(json.utf8))
    }

    func snapshot(_ json: String) throws -> ProviderSnapshot {
        CursorUsageAPI.snapshot(from: try summary(json))
    }

    func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
}
