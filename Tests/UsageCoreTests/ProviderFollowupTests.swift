import Foundation
import SQLite3
@testable import UsageCore
import Testing

@Test func cookieReadsDropExpiredRowsButKeepSessionCookies() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = root.appendingPathComponent("cookies.sqlite")
    var writer: OpaquePointer?
    #expect(sqlite3_open(db.path, &writer) == SQLITE_OK)
    defer { sqlite3_close(writer) }
    let chromiumNow: Int64 = (11_644_473_600 + 100) * 1_000_000
    let sql = """
    CREATE TABLE moz_cookies(host TEXT, name TEXT, value TEXT, expiry INTEGER);
    INSERT INTO moz_cookies VALUES ('gemini.google.com','old','synthetic',99),('gemini.google.com','boundary','synthetic',100),('gemini.google.com','valid','synthetic',101);
    CREATE TABLE cookies(host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, expires_utc INTEGER);
    INSERT INTO cookies VALUES ('gemini.google.com','old','synthetic',X'',\(chromiumNow - 1)),
      ('gemini.google.com','boundary','synthetic',X'',\(chromiumNow)),
      ('gemini.google.com','valid','synthetic',X'',\(chromiumNow + 1_000_000)),
      ('gemini.google.com','session','synthetic',X'',0);
    """
    #expect(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK)
    let now = Date(timeIntervalSince1970: 100)
    #expect(BrowserCookies.readRows(db: db, domain: "gemini.google.com", firefox: true, now: now)?.map(\.name) == ["valid"])
    #expect(BrowserCookies.readRows(db: db, domain: "gemini.google.com", firefox: false, now: now)?.map(\.name) == ["valid", "session"])
}

@Test func calendarInvalidTimestampsAreRejected() {
    for raw in ["2026-02-31T00:00:00Z", "2026-02-29T00:00:00.123Z", "2100-02-29T00:00:00Z", "2026-04-31T00:00:00+01:00"] {
        #expect(parseUTCTimestamp(raw) == nil)
        #expect(parseISODate(raw) == nil)
    }
    for raw in ["2099-01-01T00:00:00Zgarbage", "2099-01-01T00:00:00.12345678901Zgarbage", "2099-01-01T00:00:00+01:99", "2099-01-01T00:00:00Z\n"] {
        #expect(parseUTCTimestamp(raw) == nil)
        #expect(parseISODate(raw) == nil)
    }
    #expect(parseISODate("2024-02-29T00:00:00Z") != nil)
    #expect(parseISODate("2000-02-29T00:00:00Z") != nil)
    #expect(parseISODate("2024-02-29T01:00:00+01:00") == parseISODate("2024-02-29T00:00:00Z"))
}
