import CommonCrypto
import Foundation
import SQLite3
import Testing
@testable import UsageCore

private func aes128CBCEncryptV10(_ plaintext: Data, key: Data) -> Data {
    let input = [UInt8](plaintext)
    let keyBytes = [UInt8](key)
    let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
    var out = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
    var outLength = 0
    let status = CCCrypt(
        CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
        keyBytes, keyBytes.count, iv,
        input, input.count,
        &out, out.count, &outLength)
    precondition(status == kCCSuccess)
    return Data("v10".utf8) + Data(out.prefix(outLength))
}

@Test func safeStorageDeriveKeyAndDecryptMatchReferenceVectorsAndSlices() throws {
    let vectors: [(Data, String)] = [
        (Data("peanuts".utf8), "d9a09d499b4e1b7461f28e67972c6dbd"),
        (Data("chromium-safe-storage-secret".utf8), "92783f859530746533194874838e3f49"),
        (Data("café-🔑".utf8), "428c2a562590a0aba819f12a5cc7847e"),
    ]
    for (password, expectedHex) in vectors {
        let derived = try #require(SafeStorage.deriveKey(password))
        #expect(derived == Data(hexString: expectedHex))
        // Non-zero startIndex Data slices must derive the exact same key.
        let padded = Data([0xAA, 0xBB]) + password + Data([0xCC])
        let slice = padded[2..<(2 + password.count)]
        #expect(SafeStorage.deriveKey(slice) == derived)
    }

    let key = try #require(SafeStorage.deriveKey(Data("chromium-safe-storage-secret".utf8)))
    let wrongKey = try #require(SafeStorage.deriveKey(Data("peanuts".utf8)))

    // Test 1-byte, 15-byte, exact 16-byte block boundary, and multi-block payloads (plus slices).
    let payloads = [
        Data("x".utf8),
        Data("123456789012345".utf8),
        Data("0123456789abcdef".utf8),
        Data(repeating: 0xAB, count: 32) + Data("session-cookie-value-across-blocks".utf8),
    ]
    for plain in payloads {
        let envelope = aes128CBCEncryptV10(plain, key: key)
        #expect(SafeStorage.decrypt(envelope, key: key) == plain)

        let paddedEnvelope = Data([0x01, 0x02, 0x03]) + envelope + Data([0xFF])
        let slicedEnvelope = paddedEnvelope[3..<(3 + envelope.count)]
        #expect(SafeStorage.decrypt(slicedEnvelope, key: key) == plain)

        let rawCiphertext = envelope.dropFirst(3)
        #expect(SafeStorage.aes128CBCDecrypt(rawCiphertext, key: key) == plain)
        #expect(SafeStorage.decrypt(envelope, key: wrongKey) != plain)
    }

    // Invalid envelopes must reject cleanly.
    #expect(SafeStorage.decrypt(Data("v10".utf8), key: key) == nil)
    #expect(SafeStorage.decrypt(Data("v11".utf8) + Data(repeating: 0, count: 16), key: key) == nil)
    #expect(SafeStorage.decrypt(Data("v10".utf8) + Data(repeating: 0, count: 15), key: key) == nil)
}

@Test func claudeKeychainServiceSHA256MatchesCanonicalVectors() {
    #expect(ClaudeCredentials.keychainService(spelling: "") == "Claude Code-credentials-e3b0c442")
    #expect(ClaudeCredentials.keychainService(spelling: "/tmp/claude") == "Claude Code-credentials-21493821")
    #expect(ClaudeCredentials.keychainService(spelling: "/tmp/claude/") == "Claude Code-credentials-2958cf24")
    #expect(ClaudeCredentials.keychainService(spelling: "~/x") == "Claude Code-credentials-a46d2df6")
    #expect(ClaudeCredentials.keychainService(spelling: "~/x/") == "Claude Code-credentials-586f0a4b")

    // Precomposed (NFC) and decomposed (NFD) spellings must normalize to the exact same hash prefix.
    let nfc = "/tmp/caf\u{00E9}"
    let nfd = "/tmp/cafe\u{0301}"
    #expect(ClaudeCredentials.keychainService(spelling: nfc) == "Claude Code-credentials-0873cca0")
    #expect(ClaudeCredentials.keychainService(spelling: nfd) == "Claude Code-credentials-0873cca0")

    #expect(
        ClaudeCredentials.keychainServices(env: ["CLAUDE_CONFIG_DIR": " ~/x , ~/x/ "]) == [
            "Claude Code-credentials-a46d2df6",
            "Claude Code-credentials-586f0a4b",
        ])
}

@Test func browserCookiesSingleOpenSnapshotAndSessionsMatchAcrossDomains() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cookies-opt-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let password = Data("synthetic-browser-secret".utf8)
    let key = try #require(SafeStorage.deriveKey(password))
    let hostHash = Data(repeating: 0x42, count: 32)
    let now = Date(timeIntervalSince1970: 1_000)
    let chromiumFuture: Int64 = (11_644_473_600 + 2_000) * 1_000_000
    let chromiumExpired: Int64 = (11_644_473_600 + 999) * 1_000_000

    func makeChromiumDB(at dir: URL, metaVersion: Int, cookies: [(host: String, name: String, plain: String, expires: Int64)]) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = dir.appendingPathComponent("Cookies")
        var handle: OpaquePointer?
        #expect(sqlite3_open(db.path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        let schema = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE meta(key TEXT, value TEXT);
        INSERT INTO meta VALUES ('version', '\(metaVersion)');
        CREATE TABLE cookies(host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, expires_utc INTEGER);
        """
        #expect(sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK)
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(handle, "INSERT INTO cookies VALUES (?, ?, '', ?, ?)", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for cookie in cookies {
            sqlite3_reset(stmt)
            let payload = (metaVersion >= 24 ? hostHash : Data()) + Data(cookie.plain.utf8)
            let encrypted = aes128CBCEncryptV10(payload, key: key)
            sqlite3_bind_text(stmt, 1, cookie.host, -1, transient)
            sqlite3_bind_text(stmt, 2, cookie.name, -1, transient)
            _ = encrypted.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(encrypted.count), transient)
            }
            sqlite3_bind_int64(stmt, 4, cookie.expires)
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }
        return db
    }

    // Profile 1 (v24+, strips 32-byte host hash, WAL active since handle isn't checkpointed-truncated):
    let defaultDB = try makeChromiumDB(
        at: root.appendingPathComponent("Default"),
        metaVersion: 24,
        cookies: [
            (".google.com", "__Secure-1PSID", "psid-default", chromiumFuture),
            ("google.com", "SID", "sid-google", 0),
            ("gemini.google.com", "__Secure-1PSIDTS", "ts-gemini", chromiumFuture),
            (".gemini.google.com", "EXPIRED", "gone", chromiumExpired),
        ])

    // Profile 2 (v20, no host hash prefix):
    let profile2DB = try makeChromiumDB(
        at: root.appendingPathComponent("Profile 2"),
        metaVersion: 20,
        cookies: [
            (".google.com", "__Secure-1PSID", "psid-p2", chromiumFuture),
            (".gemini.google.com", "NID", "nid-p2", chromiumFuture),
        ])

    // Profile 3 (signed out — missing required cookie):
    let profile3DB = try makeChromiumDB(
        at: root.appendingPathComponent("Profile 3"),
        metaVersion: 24,
        cookies: [
            ("gemini.google.com", "NID", "only-nid", chromiumFuture),
        ])

    let domains = ["google.com", "gemini.google.com"]

    // Verify single-open readSnapshot matches legacy per-domain readRows + metaVersion identically.
    for db in [defaultDB, profile2DB, profile3DB] {
        let snap = try #require(BrowserCookies.readSnapshot(db: db, domains: domains, firefox: false, now: now))
        let legacyRows = domains.flatMap { BrowserCookies.readRows(db: db, domain: $0, firefox: false, now: now) ?? [] }
        #expect(snap.metaVersion == BrowserCookies.metaVersion(db: db))
        #expect(snap.rows.map(\.host) == legacyRows.map(\.host))
        #expect(snap.rows.map(\.name) == legacyRows.map(\.name))
        #expect(snap.rows.map(\.encrypted) == legacyRows.map(\.encrypted))
    }

    let firstBrowser = BrowserCookies.Browser(
        name: "First", root: "unused-1", keychainService: "First Safe Storage", keychainAccount: "First")
    let secondBrowser = BrowserCookies.Browser(
        name: "Second", root: "unused-2", keychainService: "Second Safe Storage", keychainAccount: "Second")
    let secondDB = try makeChromiumDB(
        at: root.appendingPathComponent("SecondDefault"),
        metaVersion: 24,
        cookies: [(".google.com", "__Secure-1PSID", "psid-second", chromiumFuture)])

    let cache = SafeStorage.Cache()
    var keychainReads: [String] = []
    let found = BrowserCookies.sessions(
        domains: domains,
        required: "__Secure-1PSID",
        browsers: [firstBrowser, secondBrowser],
        databases: { browser in
            browser.name == "First" ? [defaultDB, profile2DB, profile3DB] : [secondDB]
        },
        readPassword: { service, _ in
            keychainReads.append(service)
            return password
        },
        cache: cache,
        now: now)

    try #require(found.count == 2)
    #expect(found.map(\.profile) == ["Default", "Profile 2"])
    #expect(found[0].cookies == [
        "__Secure-1PSID": "psid-default",
        "SID": "sid-google",
        "__Secure-1PSIDTS": "ts-gemini",
    ])
    #expect(found[1].cookies == [
        "__Secure-1PSID": "psid-p2",
        "NID": "nid-p2",
    ])
    #expect(keychainReads == ["First Safe Storage"])

    // Some keep the cookies a folder deeper, which mustn't make every profile "Network".
    let nested = try ["Default", "Profile 2"].map { profile in
        try makeChromiumDB(
            at: root.appendingPathComponent("Nested/\(profile)/Network"),
            metaVersion: 24,
            cookies: [(".google.com", "__Secure-1PSID", "psid-\(profile)", chromiumFuture)])
    }
    let deeper = BrowserCookies.sessions(
        domains: domains, required: "__Secure-1PSID", browsers: [firstBrowser],
        databases: { _ in nested }, readPassword: { _, _ in password }, cache: SafeStorage.Cache(), now: now)
    #expect(deeper.map(\.profile) == ["Default", "Profile 2"])
}

@Test func jsonHelpersRejectBooleansAsNumbersAndPreserveInt64() throws {
    let raw = Data(#"{"b":true,"f":false,"i":42,"d":12.5,"big":1796074881672695,"s":"3.5","nan":"NaN"}"#.utf8)
    let obj = try #require(JSON.object(raw))
    #expect(JSON.bool(obj["b"]) == true)
    #expect(JSON.bool(obj["f"]) == false)
    #expect(JSON.bool(obj["i"]) == nil)
    #expect(JSON.double(obj["b"]) == nil)
    #expect(JSON.int(obj["b"]) == nil)
    #expect(JSON.int64(obj["b"]) == nil)
    #expect(JSON.lossyDouble(obj["b"]) == nil)
    #expect(JSON.int(obj["i"]) == 42)
    #expect(JSON.int(obj["d"]) == nil)
    #expect(JSON.double(obj["d"]) == 12.5)
    #expect(JSON.int64(obj["big"]) == 1_796_074_881_672_695)
    #expect(JSON.lossyDouble(obj["s"]) == 3.5)
    #expect(JSON.lossyDouble(obj["nan"]) == nil)
}
