import Darwin
import Foundation
import os
import SQLite3

/// Cursor limits. Source order (as in CodexBar): Cursor.app's stored login → the cursor.com
/// session cookie in a browser. Both are only read; an expired token is never refreshed
/// (ADR 0001). Turning Cursor on in Settings gives consent to read its encrypted login and its
/// browser cookie (ADR 0005).
public struct CursorProvider: UsageProvider {
    public let id = ProviderID.cursor

    private let session: URLSession
    private let storedToken: @Sendable () -> String?
    private let browserCookie: @Sendable (String) -> String?
    private let password: @Sendable (String, String) -> Data?
    private let cache: SafeStorage.Cache
    private let isOptedIn: @Sendable () -> Bool
    private let hasLogin: @Sendable () -> Bool

    public init(isOptedIn: @escaping @Sendable () -> Bool = { false }, session: URLSession = .headroom) {
        self.init(
            session: session, storedToken: { CursorAppAuth.storedAccessToken() },
            browserCookie: {
                let name = CursorUsageAPI.sessionCookie
                return BrowserCookies.find(domain: $0, required: [name])?.cookies[name]
            },
            password: { SafeStorage.keychainPassword(service: $0, account: $1) },
            cache: SafeStorage.shared, isOptedIn: isOptedIn,
            hasLogin: { CursorAppAuth.hasStoredLogin() })
    }

    init(
        session: URLSession, storedToken: @escaping @Sendable () -> String?,
        browserCookie: @escaping @Sendable (String) -> String?,
        password: @escaping @Sendable (String, String) -> Data?,
        cache: SafeStorage.Cache, isOptedIn: @escaping @Sendable () -> Bool,
        hasLogin: (@Sendable () -> Bool)? = nil
    ) {
        let readsToken: @Sendable () -> Bool = { storedToken() != nil }
        self.session = session
        self.storedToken = storedToken
        self.browserCookie = browserCookie
        self.password = password
        self.cache = cache
        self.isOptedIn = isOptedIn
        self.hasLogin = hasLogin ?? readsToken
    }

    /// Auto-enabled only when Cursor.app holds a login; the browser path is opt-in via Settings.
    public func isConfigured() -> Bool {
        hasLogin()
    }

    public func fetch() async throws -> ProviderSnapshot {
        try await fetch(userInitiated: false)
    }

    public func fetch(userInitiated: Bool) async throws -> ProviderSnapshot {
        var lastError = ProviderError.notConfigured
        let stored = storedToken()
        let optedIn = isOptedIn()
        if let stored {
            let token: String?
            do {
                token = try CursorAppAuth.resolve(
                    stored, readPassword: password, cache: cache, mayPrompt: userInitiated || optedIn)
            } catch let error as ProviderError {
                token = nil
                lastError = error
            }
            if let token, let cookie = CursorAppAuth.cookieHeader(accessToken: token) {
                do {
                    return try await CursorUsageAPI.fetch(cookieHeader: cookie, source: .cli, session: session)
                } catch let error as ProviderError {
                    // A rejected login may still work in a browser. Anything else would fail there too.
                    guard error.isAuthFailure else { throw error }
                    lastError = error
                }
            }
        }
        // Browser cookies also touch Keychain, so they stay gated behind Settings opt-in (Allow / toggle).
        guard optedIn else { throw lastError }
        for domain in ["cursor.com", "www.cursor.com"] {
            guard let value = browserCookie(domain), HTTP.isHeaderSafe(value) else { continue }
            return try await CursorUsageAPI.fetch(
                cookieHeader: "\(CursorUsageAPI.sessionCookie)=\(value)", source: .browser, session: session)
        }
        throw lastError
    }
}

/// Cursor.app (a VS Code fork) keeps its login in `state.vscdb`, key `cursorAuth/accessToken`.
/// It may be encrypted with Electron's Safe Storage, whose key is in the Keychain.
enum CursorAppAuth {
    static let tokenKey = "cursorAuth/accessToken"
    private static let encryptedPrefix = "cursor-safe-storage:"

    static var stateDB: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cursor/User/globalStorage/state.vscdb")
    }

    // MARK: Detection

    private struct Stamp: Sendable, Equatable {
        var device: dev_t
        var inode: ino_t
        var size: off_t
        var seconds: Int
        var nanoseconds: Int

        init?(path: String) {
            var file = stat()
            guard stat(path, &file) == 0 else { return nil }
            device = file.st_dev
            inode = file.st_ino
            size = file.st_size
            seconds = file.st_mtimespec.tv_sec
            nanoseconds = file.st_mtimespec.tv_nsec
        }
    }

    private struct CachedCheck: Sendable {
        var database: Stamp
        var wal: Stamp?
        var hasLogin: Bool
    }

    /// Keyed by the database's path. Holds whether there was a login, never the token.
    private static let checkCache = OSAllocatedUnfairLock(initialState: [String: CachedCheck]())

    /// Cheap detection: copies and opens the database only when it or its WAL has changed.
    static func hasStoredLogin(
        db: URL = stateDB, read: (URL) -> String? = { CursorAppAuth.readItem(CursorAppAuth.tokenKey, db: $0) }
    ) -> Bool {
        let path = db.path
        guard let database = Stamp(path: path) else {
            checkCache.withLock { _ = $0.removeValue(forKey: path) }
            return false
        }
        // SQLite keeps the WAL beside the file a link points to.
        let wal = Stamp(path: db.resolvingSymlinksInPath().path + "-wal")
        if let hit = checkCache.withLock({ $0[path] }), hit.database == database, hit.wal == wal {
            return hit.hasLogin
        }
        // Stored under the stamps taken before reading, so a change during the read is seen next time.
        // A database that couldn't be copied is tried again.
        guard let value = read(db) else { return false }
        let hasLogin = !value.isEmpty
        checkCache.withLock { $0[path] = CachedCheck(database: database, wal: wal, hasLogin: hasLogin) }
        return hasLogin
    }

    // MARK: Token

    /// Presence keeps an expired login visible; usability is checked only when fetching.
    static func storedAccessToken(db: URL = stateDB) -> String? {
        guard let token = readItem(tokenKey, db: db), !token.isEmpty else { return nil }
        return token
    }

    static func resolve(
        _ stored: String, now: Date = Date(), readPassword: (String, String) -> Data?,
        cache: SafeStorage.Cache, mayPrompt: Bool
    ) throws -> String {
        guard stored.hasPrefix(encryptedPrefix) else {
            guard let token = accessToken(stored, now: now), cookieHeader(accessToken: token) != nil
            else { throw ProviderError.loginExpired }
            return token
        }

        guard mayPrompt else { throw ProviderError.keychainConsentRequired }
        let malformed = ProviderError.unexpectedFormat("invalid encrypted login")
        let prefix = encryptedPrefix + "v1:"
        guard stored.hasPrefix(prefix), let envelope = Data(base64Encoded: String(stored.dropFirst(prefix.count))),
              SafeStorage.validEnvelope(envelope)
        else { throw malformed }

        var foundKey = false
        for account in ["Cursor Key", "Cursor"] {
            guard let key = SafeStorage.key(
                service: "Cursor Safe Storage", account: account, readPassword: readPassword, cache: cache)
            else { continue }
            foundKey = true
            guard let plain = SafeStorage.decrypt(envelope, key: key), let token = String(data: plain, encoding: .utf8),
                  cookieHeader(accessToken: token) != nil, HTTP.isHeaderSafe(token)
            else { continue }
            guard accessToken(token, now: now) != nil else { throw ProviderError.loginExpired }
            return token
        }
        if foundKey { throw malformed }
        throw ProviderError.keychainDenied
    }

    /// The token if valid and not about to expire.
    static func accessToken(_ token: String, now: Date = Date()) -> String? {
        guard let payload = jwtPayload(token) else { return nil }
        if let exp = (payload["exp"] as? NSNumber)?.doubleValue,
           Date(timeIntervalSince1970: exp) < now.addingTimeInterval(60)
        {
            return nil
        }
        return token
    }

    /// cursor.com accepts the app token as the web session cookie: `<userID>::<token>`.
    static func cookieHeader(accessToken: String) -> String? {
        guard HTTP.isHeaderSafe(accessToken),
              let sub = jwtPayload(accessToken)?["sub"] as? String,
              let userID = sub.split(separator: "|").last.map(String.init), !userID.isEmpty,
              userID.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(.init(charactersIn: "._-")).contains($0) })
        else { return nil }
        return "\(CursorUsageAPI.sessionCookie)=\(userID)%3A%3A\(accessToken)"
    }

    static func jwtPayload(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    // MARK: Database

    /// Reads a private copy, so SQLite never writes beside Cursor's database, WAL sidecars included.
    /// "" when there is no such item; nil when the database couldn't be copied or opened.
    static func readItem(_ key: String, db: URL = stateDB) -> String? {
        CredentialDatabase.read(db, cloneFirst: true) { handle -> String? in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT value FROM ItemTable WHERE key = ? LIMIT 1", -1, &stmt, nil) == SQLITE_OK else {
                return ""
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, key, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(stmt) == SQLITE_ROW, let bytes = sqlite3_column_blob(stmt, 0) else { return "" }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
            return decode(data) ?? ""
        }
    }

    /// Values are usually UTF-8; some builds store UTF-16LE.
    static func decode(_ data: Data) -> String? {
        if data.count >= 2, data.count % 2 == 0, data[data.startIndex + 1] == 0 {
            return String(data: data, encoding: .utf16LittleEndian)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        // VS Code storage sometimes JSON-quotes string values.
        if let q = s, q.hasPrefix("\""), q.hasSuffix("\""), q.count >= 2 { s = String(q.dropFirst().dropLast()) }
        return s
    }
}
