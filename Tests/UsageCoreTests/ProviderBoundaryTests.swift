import Foundation
import SQLite3
@testable import UsageCore
import Testing

private final class RedirectFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        if url.path == "/finish" {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("finished".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let target = switch url.path {
        case "/host": "https://other.invalid/finish"
        case "/scheme": "http://origin.invalid/finish"
        case "/port": "https://origin.invalid:8443/finish"
        default: "https://origin.invalid/finish"
        }
        var next = request
        next.url = URL(string: target)!
        let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": target])!
        client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Test func credentialsNeverFollowCrossOriginRedirects() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [RedirectFixture.self]
    config.timeoutIntervalForRequest = 2
    config.timeoutIntervalForResource = 5
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    for header in ["Cookie", "Authorization"] {
        for path in ["host", "scheme", "port"] {
            var request = URLRequest(url: URL(string: "https://origin.invalid/\(path)")!)
            request.setValue("synthetic", forHTTPHeaderField: header)
            do {
                _ = try await HTTP.send(request, session: session, providerName: "Fixture")
                Issue.record("Credential-bearing \(header) request followed \(path) redirect")
            } catch let error as ProviderError {
                #expect(error == .httpStatus(302))
            }
        }
    }
    for (path, authenticated) in [("host", false), ("scheme", false), ("port", false), ("same", true)] {
        var request = URLRequest(url: URL(string: "https://origin.invalid/\(path)")!)
        if authenticated { request.setValue("synthetic", forHTTPHeaderField: "Cookie") }
        #expect(try await HTTP.send(request, session: session, providerName: "Fixture") == Data("finished".utf8))
    }
}

@Test func cookieAndDatabaseReadsSeeWALWithoutChangingOriginalFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = root.appendingPathComponent("cookies.sqlite")
    var writer: OpaquePointer?
    #expect(sqlite3_open(db.path, &writer) == SQLITE_OK)
    defer { sqlite3_close(writer) }
    func execute(_ sql: String) throws {
        #expect(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK)
    }
    try execute("PRAGMA journal_mode=WAL; CREATE TABLE moz_cookies(host TEXT, name TEXT, value TEXT, expiry INTEGER DEFAULT 4102444800); CREATE TABLE meta(key TEXT, value TEXT)")
    try execute("PRAGMA wal_checkpoint(TRUNCATE)")
    try execute("INSERT INTO moz_cookies(host, name, value) VALUES ('gemini.google.com', '__Secure-1PSID', 'synthetic'); INSERT INTO meta VALUES ('version', '24')")

    let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    let contents = try files.map { try Data(contentsOf: $0) }
    let mtimes = try files.map { try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
    #expect(BrowserCookies.readRows(db: db, domain: "gemini.google.com", firefox: true)?.map(\.value) == ["synthetic"])
    #expect(BrowserCookies.metaVersion(db: db) == 24)
    #expect(Set(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) == Set(files))
    #expect(try files.map { try Data(contentsOf: $0) } == contents)
    #expect(try files.map { try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate } == mtimes)

    // A snapshot works with only the database and WAL. SQLite may create a shared-memory
    // sidecar while opening them, but it must do so in a private temporary directory.
    let copyDB = root.appendingPathComponent("state.sqlite")
    let wal = URL(fileURLWithPath: copyDB.path + "-wal")
    try FileManager.default.copyItem(at: db, to: copyDB)
    try FileManager.default.copyItem(at: URL(fileURLWithPath: db.path + "-wal"), to: wal)
    let copyFiles = [copyDB, wal]
    let copyContents = try copyFiles.map { try Data(contentsOf: $0) }
    let copyMtimes = try copyFiles.map { try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
    let version = CredentialDatabase.read(copyDB, cloneFirst: true) { handle in
        SQLiteDB.rows(handle, "SELECT value FROM meta WHERE key = 'version'")?.first?.first?.text
    }
    #expect(version == "24")
    #expect(!FileManager.default.fileExists(atPath: copyDB.path + "-shm"))
    #expect(try copyFiles.map { try Data(contentsOf: $0) } == copyContents)
    #expect(try copyFiles.map { try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate } == copyMtimes)

    var temporary: URL?
    let _: Int? = CredentialDatabase.read(copyDB, cloneFirst: true) { handle in
        let path = String(cString: sqlite3_db_filename(handle, "main"))
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        temporary = directory
        #expect(directory != root)
        #expect((try? FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int) == 0o700)
        // In bytes, not pages, whatever the other app's page size.
        #expect(SQLiteDB.rows(handle, "PRAGMA cache_size")?.first?.first?.int == -2000)
        return nil // Failed reads must clean up too.
    }
    #expect(temporary != nil)
    #expect(!FileManager.default.fileExists(atPath: temporary!.path))
}

@Test func snapshotCopyRejectsGrowthAndCapsBytesWritten() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("state.sqlite-wal")
    let copy = root.appendingPathComponent("snapshot.sqlite-wal")
    let bytes = Data("beforeafter".utf8)
    try bytes.write(to: source)

    #expect(!CredentialDatabase.copySnapshotFile(source, to: copy, size: 64 * 1024 * 1024 + 1))
    #expect(!FileManager.default.fileExists(atPath: copy.path))
    #expect(!CredentialDatabase.copySnapshotFile(source, to: copy, size: 6))
    #expect(try Data(contentsOf: copy) == bytes.prefix(6))

    try FileManager.default.removeItem(at: copy)
    #expect(CredentialDatabase.copySnapshotFile(source, to: copy, size: Int64(bytes.count)))
    #expect(try Data(contentsOf: copy) == bytes)
}

@Test func retryAfterAcceptsSecondsAndHTTPDates() {
    let now = parseISODate("2026-10-19T12:00:00Z")!
    #expect(HTTP.retryAfter("3600", now: now) == 3600)
    #expect(HTTP.retryAfter("Mon, 19 Oct 2026 13:00:00 GMT", now: now) == 3600)
    #expect(HTTP.retryAfter("Mon, 19 Oct 2026 11:00:00 GMT", now: now) == 0)
    #expect(HTTP.retryAfter("invalid", now: now) == nil)
    #expect(HTTP.retryAfter("nan", now: now) == nil)
}

@Test func httpStatusAndNetworkTagsAreTypedAndSafe() async throws {
    final class StatusFixture: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let url = request.url!
            if url.path == "/offline" {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet, userInfo: [
                    NSURLErrorFailingURLStringErrorKey: "https://secret.example/token=abc",
                ]))
                return
            }
            let code = Int(url.path.dropFirst()) ?? 500
            let headers = code == 429 ? ["Retry-After": "120"] : nil
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StatusFixture.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    await #expect(throws: ProviderError.unauthorized(status: 401)) {
        _ = try await HTTP.send(URLRequest(url: URL(string: "https://fixture.invalid/401")!), session: session, providerName: "Fixture")
    }
    await #expect(throws: ProviderError.unauthorized(status: 403)) {
        _ = try await HTTP.send(URLRequest(url: URL(string: "https://fixture.invalid/403")!), session: session, providerName: "Fixture")
    }
    await #expect(throws: ProviderError.rateLimited(retryAfter: 120)) {
        _ = try await HTTP.send(URLRequest(url: URL(string: "https://fixture.invalid/429")!), session: session, providerName: "Fixture")
    }
    await #expect(throws: ProviderError.httpStatus(503)) {
        _ = try await HTTP.send(URLRequest(url: URL(string: "https://fixture.invalid/503")!), session: session, providerName: "Fixture")
    }
    do {
        _ = try await HTTP.send(URLRequest(url: URL(string: "https://fixture.invalid/offline")!), session: session, providerName: "Fixture")
        Issue.record("Expected network error")
    } catch let error as ProviderError {
        #expect(error == .network("notConnectedToInternet"))
    }

    // Claude HTML responses report format change rather than generic unexpected error.
    #expect(throws: ProviderError.unexpectedFormat("HTML instead of JSON")) {
        _ = try ClaudeUsageAPI.decodeUsage(Data("  <html>Cloudflare</html>".utf8))
    }
}

@Test func deniedBrowserKeyIsNotRequestedAgain() {
    let browser = BrowserCookies.Browser(name: "Fixture", root: "unused", keychainService: UUID().uuidString, keychainAccount: "fixture")
    var calls = 0
    for _ in 0..<3 {
        #expect(BrowserCookies.key(for: browser) { _, _ in calls += 1; return nil } == nil)
    }
    #expect(calls == 1)
}

private func withCLI(_ body: String, test: (String, URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let script = root.appendingPathComponent("cli")
    let pidFile = root.appendingPathComponent("pid")
    try "#!/bin/sh\ntrap '' TERM\necho $$ > '\(pidFile.path)'\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    try test(script.path, pidFile)
}

@Suite(.serialized)
struct ProviderProcessTests {
    @Test func providerProcessesCannotIgnoreTheirDeadline() throws {
        // A finite sleep bounds the test itself even if the production watchdog regresses.
        // Two seconds, as a busy Mac can take one just to start the script.
        try withCLI("/bin/sleep 6") { executable, pidFile in
            let start = Date()
            #expect(throws: ProviderError.self) {
                _ = try AntigravityCLI.runUsage(executable: executable, timeout: 2)
            }
            #expect(Date().timeIntervalSince(start) < 5)
            let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
            #expect(kill(pid, 0) == -1)
        }
    }
}
