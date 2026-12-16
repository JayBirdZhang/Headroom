import Darwin
import Foundation
import os

/// OAuth tokens the Codex CLI stores in `auth.json`. Read-only: Headroom never refreshes or
/// rewrites them (ADR 0001).
public struct CodexCredentials: Sendable, Equatable {
    public var accessToken: String
    public var accountId: String?
    public var expiresAt: Date?
    /// The `id_token`'s email, already in the file. Shown as an added account's name (ADR 0020).
    public var email: String? = nil

    private struct CachedCheck: Sendable {
        var mtimeSec: Int
        var mtimeNsec: Int
        var size: Int64
        var hasTokens: Bool
    }
    private static let checkCache = OSAllocatedUnfairLock(initialState: [String: CachedCheck]())

    public var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date()
    }

    public static func authFileURL(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        Paths.codexHome(home: home, env: env).appendingPathComponent("auth.json")
    }

    public static func hasConfigDirectory(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        FileManager.default.fileExists(atPath: Paths.codexHome(home: home, env: env).path)
    }

    /// Cheap detection of a ChatGPT OAuth login in `auth.json`. Checks `stat` first and only
    /// parses the file when its modification time or size changes; returns `false` for missing
    /// files or API-key-only setups so they aren't auto-shown with a permanent "Sign in" error.
    public static func hasOAuthLogin(at url: URL = authFileURL()) -> Bool {
        let path = url.path
        var st = stat()
        guard stat(path, &st) == 0 else {
            checkCache.withLock { _ = $0.removeValue(forKey: path) }
            return false
        }
        let mtimeSec = st.st_mtimespec.tv_sec
        let mtimeNsec = st.st_mtimespec.tv_nsec
        let size = Int64(st.st_size)
        if let hit = checkCache.withLock({ $0[path] }),
           hit.mtimeSec == mtimeSec && hit.mtimeNsec == mtimeNsec && hit.size == size
        {
            return hit.hasTokens
        }
        let hasTokens: Bool
        if let data = try? Data(contentsOf: url), (try? parse(data)) != nil {
            hasTokens = true
        } else {
            hasTokens = false
        }
        checkCache.withLock {
            $0[path] = CachedCheck(mtimeSec: mtimeSec, mtimeNsec: mtimeNsec, size: size, hasTokens: hasTokens)
        }
        return hasTokens
    }

    public static func load(from url: URL = authFileURL()) throws -> CodexCredentials {
        guard let data = try? Data(contentsOf: url) else { throw ProviderError.notConfigured }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> CodexCredentials {
        var accessToken: String?
        var accountId: String?
        var idToken: String?
        var apiKey: String?
        var authMode: String?

        let parsedOK: Bool = data.withUnsafeBytes { buf in
            guard var scanner = JSONScanner(buf) else { return false }
            scanner.skipUTF8BOM()
            let ok = scanner.scanObject(depth: 0) { key, s in
                if s.equals(key, ascii: "OPENAI_API_KEY") {
                    return readOptionalString(&s, into: &apiKey, depth: 1)
                }
                if s.equals(key, ascii: "auth_mode") {
                    return readOptionalString(&s, into: &authMode, depth: 1)
                }
                guard s.equals(key, ascii: "tokens") else { return s.skipValue(depth: 1) }
                guard s.peek() == 0x7B else { return s.skipValue(depth: 1) }
                return s.scanObject(depth: 1) { tk, ts in
                    if ts.equals(tk, ascii: "access_token") || ts.equals(tk, ascii: "accessToken") {
                        return readOptionalString(&ts, into: &accessToken, depth: 2)
                    }
                    if ts.equals(tk, ascii: "account_id") || ts.equals(tk, ascii: "accountId") {
                        return readOptionalString(&ts, into: &accountId, depth: 2)
                    }
                    if ts.equals(tk, ascii: "id_token") || ts.equals(tk, ascii: "idToken") {
                        return readOptionalString(&ts, into: &idToken, depth: 2)
                    }
                    return ts.skipValue(depth: 2)
                }
            }
            return ok && scanner.isAtEndAfterWhitespace()
        }
        guard parsedOK else {
            throw ProviderError.unexpectedFormat("invalid auth.json")
        }

        // An API-key-only auth.json has no ChatGPT subscription limits to show.
        guard let rawAccess = trimmedNonEmpty(accessToken) else {
            let mode = trimmedNonEmpty(authMode)?.lowercased()
            if trimmedNonEmpty(apiKey) != nil || mode == "apikey" || mode == "api_key" {
                throw ProviderError.apiKeyOnly
            }
            throw ProviderError.notConfigured
        }
        guard HTTP.isHeaderSafe(rawAccess) else {
            throw ProviderError.unexpectedFormat("invalid access_token")
        }

        let resolvedAccount = trimmedNonEmpty(accountId)
            ?? trimmedNonEmpty(idToken).flatMap(accountIdFromJWT)
        let safeAccount = resolvedAccount.flatMap { HTTP.isHeaderSafe($0) ? $0 : nil }
        let expiresAt = expiryFromJWT(rawAccess)
        let email = trimmedNonEmpty(idToken).flatMap(emailFromJWT)
        return CodexCredentials(accessToken: rawAccess, accountId: safeAccount, expiresAt: expiresAt, email: email)
    }

    private static func readOptionalString(_ s: inout JSONScanner, into out: inout String?, depth: Int) -> Bool {
        if s.peek() == 0x22 {
            guard let raw = s.scanString() else { return false }
            out = s.decodeString(raw)
            return true
        }
        return s.skipValue(depth: depth)
    }

    private static func trimmedNonEmpty(_ s: String?) -> String? {
        guard let trimmed = s?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func jwtPayloadData(_ jwt: String) -> Data? {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        return Data(base64Encoded: b64)
    }

    private static func accountIdFromJWT(_ jwt: String) -> String? {
        guard let data = jwtPayloadData(jwt) else { return nil }
        var nested: String?
        var topLevel: String?
        let ok: Bool = data.withUnsafeBytes { buf in
            guard var scanner = JSONScanner(buf) else { return false }
            return scanner.scanObject(depth: 0) { key, s in
                if s.equals(key, ascii: "https://api.openai.com/auth") {
                    guard s.peek() == 0x7B else { return s.skipValue(depth: 1) }
                    return s.scanObject(depth: 1) { ak, ascan in
                        if ascan.equals(ak, ascii: "chatgpt_account_id") {
                            return readOptionalString(&ascan, into: &nested, depth: 2)
                        }
                        return ascan.skipValue(depth: 2)
                    }
                }
                if s.equals(key, ascii: "chatgpt_account_id") {
                    return readOptionalString(&s, into: &topLevel, depth: 1)
                }
                return s.skipValue(depth: 1)
            }
        }
        guard ok else { return nil }
        return trimmedNonEmpty(nested) ?? trimmedNonEmpty(topLevel)
    }

    /// OpenID's `email`, or the one under `https://api.openai.com/profile`.
    static func emailFromJWT(_ jwt: String) -> String? {
        guard let data = jwtPayloadData(jwt) else { return nil }
        var topLevel: String?
        var profile: String?
        let ok: Bool = data.withUnsafeBytes { buf in
            guard var scanner = JSONScanner(buf) else { return false }
            return scanner.scanObject(depth: 0) { key, s in
                if s.equals(key, ascii: "email") { return readOptionalString(&s, into: &topLevel, depth: 1) }
                if s.equals(key, ascii: "https://api.openai.com/profile") {
                    guard s.peek() == 0x7B else { return s.skipValue(depth: 1) }
                    return s.scanObject(depth: 1) { pk, ps in
                        if ps.equals(pk, ascii: "email") { return readOptionalString(&ps, into: &profile, depth: 2) }
                        return ps.skipValue(depth: 2)
                    }
                }
                return s.skipValue(depth: 1)
            }
        }
        guard ok, let email = trimmedNonEmpty(topLevel) ?? trimmedNonEmpty(profile), email.contains("@"), email.count <= 254 else { return nil }
        return email
    }

    private static func expiryFromJWT(_ jwt: String) -> Date? {
        guard let data = jwtPayloadData(jwt) else { return nil }
        var exp: Double?
        let ok: Bool = data.withUnsafeBytes { buf in
            guard var scanner = JSONScanner(buf) else { return false }
            return scanner.scanObject(depth: 0) { key, s in
                if s.equals(key, ascii: "exp") {
                    if let p = s.peek(), p == 0x2D || (p >= 0x30 && p <= 0x39) {
                        var v: Double = 0
                        guard s.scanDouble(&v) else { return false }
                        if v.isFinite && v > 0 { exp = v }
                        return true
                    }
                    return s.skipValue(depth: 1)
                }
                return s.skipValue(depth: 1)
            }
        }
        guard ok, let exp else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}
