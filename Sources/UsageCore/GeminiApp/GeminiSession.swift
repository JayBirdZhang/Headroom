import Foundation

/// The app's own sign-in to the Gemini app, made in its Google window (ADR 0005). It belongs to no
/// browser, so it works whatever browser, profile or space the user has.
///
/// Whoever has these cookies is signed in to that Google account, so the file is the user's alone, stays
/// out of backups, and holds as few of them as Google accepts.
public struct GeminiSession: Sendable, Equatable {
    public var email: String?
    var cookies: [String: String]

    static let login = "__Secure-1PSID", stamp = "__Secure-1PSIDTS"

    /// Whether Google has signed this session in.
    public static func isSignedIn(_ cookies: [HTTPCookie]) -> Bool { cookies.contains { $0.name == login && isForGemini($0) } }
    /// Google's short-lived proof that goes with the login. It can arrive a moment later.
    public static func isComplete(_ cookies: [HTTPCookie]) -> Bool { isSignedIn(cookies) && cookies.contains { $0.name == stamp && isForGemini($0) } }

    private static func isForGemini(_ cookie: HTTPCookie) -> Bool {
        ["google.com", "gemini.google.com"].contains(cookie.domain.trimmingPrefix(".")) && cookie.path == "/"
    }

    /// Reads the limits with what the window collected. nil when the account has none to show.
    public static func connect(_ cookies: [HTTPCookie], email: String?) async throws -> (session: GeminiSession, snapshot: ProviderSnapshot)? {
        try await connect(cookies, email: email, over: .headroom)
    }

    static func connect(_ cookies: [HTTPCookie], email: String?, over urls: URLSession) async throws -> (session: GeminiSession, snapshot: ProviderSnapshot)? {
        let all = Dictionary(cookies.filter(isForGemini).map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        // Two are usually enough. Keep the rest only if Google insists.
        for kept in [all.filter { $0.key == login || $0.key == stamp }, all] {
            let session = GeminiSession(email: email, cookies: kept)
            if let windows = try await session.windows(over: urls) { return (session, GeminiSessionProvider.snapshot(windows)) }
        }
        return nil
    }

    private var header: String {
        cookies.filter { HTTP.isHeaderSafe($0.key) && HTTP.isHeaderSafe($0.value) }.inOrder { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    /// nil when signed out, or when the account has no limits.
    func windows(over urls: URLSession) async throws -> [LimitWindow]? {
        do {
            return try GeminiAppAPI.windows(from: try await HTTP.send(
                GeminiAppAPI.request(cookieHeader: header, account: 0), session: urls, providerName: "Gemini", passing: [302]))
        } catch let error as ProviderError where error.isAuthFailure {
            return nil
        } catch is HTTP.Status {
            // On its way to the sign-in page.
            return nil
        }
    }

    /// Asks Google for a new stamp, as its own pages do every few minutes. nil when the sign-in has ended.
    func renewed(over urls: URLSession) async throws -> GeminiSession? {
        let url = URL(string: "https://accounts.google.com/RotateCookies")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue(header, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"[000,"-0000000000000000000"]"#.utf8)
        let response: HTTPURLResponse
        do {
            (_, response) = try await HTTP.exchange(request, session: urls, providerName: "Gemini", passing: [302, 400])
        } catch let error as ProviderError where error.isAuthFailure {
            return nil
        } catch is HTTP.Status {
            return nil
        }
        var fresh = self
        let fields = response.allHeaderFields.reduce(into: [String: String]()) { $0["\($1.key)"] = "\($1.value)" }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) where Self.isForGemini(cookie) {
            if cookies[cookie.name] != nil || cookie.name == Self.stamp { fresh.cookies[cookie.name] = cookie.value }
        }
        return fresh == self ? nil : fresh
    }

    // MARK: File

    /// Reading, writing and deleting take turns, so a renewal that's under way can't bring back a login
    /// that was deleted or replaced meanwhile.
    private static let turn = NSLock()

    static var file: URL { Paths.appSupport.appendingPathComponent("gemini-session.json") }
    /// An added login's (ADR 0020).
    static func file(of account: Account) -> URL { account.folderURL.appendingPathComponent("gemini-session.json") }

    static func load(from file: URL = file) -> GeminiSession? {
        guard let data = try? Data(contentsOf: file),
              let root = JSON.object(data),
              let cookies = root["cookies"] as? [String: String]
        else { return nil }
        return GeminiSession(email: JSON.string(root["email"]), cookies: cookies)
    }

    /// What's saved, for a login that may be put back after it's removed.
    public static func saved(for account: Account? = nil) -> GeminiSession? { load(from: account.map(file(of:)) ?? file) }

    public func save() throws { try save(to: Self.file) }
    public func save(for account: Account) throws { try save(to: Self.file(of: account)) }

    func save(to file: URL) throws { try Self.turn.withLock { try write(to: file) } }

    /// Saves this in place of `old`, unless that isn't what's there any more.
    func save(to file: URL, replacing old: GeminiSession) {
        Self.turn.withLock { if Self.load(from: file) == old { try? write(to: file) } }
    }

    private func write(to file: URL) throws {
        let folder = file.deletingLastPathComponent(), files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var draft = folder.appendingPathComponent(".gemini-session-\(UUID().uuidString)")
        defer { try? files.removeItem(at: draft) }
        var payload: [String: Any] = ["cookies": cookies]
        if let email { payload["email"] = email }
        let encoded = try JSONSerialization.data(withJSONObject: payload)
        // Private from its first byte, then swapped in.
        guard files.createFile(atPath: draft.path, contents: encoded, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try draft.setResourceValues(values)
        guard rename(draft.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    public static func forget() { forget(file) }
    /// Takes the folder too, which holds nothing else.
    public static func forget(_ account: Account) {
        guard account.provider == .gemini else { return }
        forget(file(of: account))
        rmdir(account.folder)
    }
    static func forget(_ file: URL) { turn.withLock { try? FileManager.default.removeItem(at: file) } }
}

/// The Gemini app's limits, read with the app's own sign-in.
public struct GeminiSessionProvider: UsageProvider {
    public let id = ProviderID.gemini
    private let urls: URLSession
    private let file: URL

    public init() { self.init(urls: .headroom, file: GeminiSession.file) }

    init(urls: URLSession, file: URL) {
        self.urls = urls
        self.file = file
    }

    public func isConfigured() -> Bool {
        FileManager.default.fileExists(atPath: file.path)
    }

    public func fetch() async throws -> ProviderSnapshot {
        guard let session = GeminiSession.load(from: file) else { throw ProviderError.loginExpired }
        if let windows = try await session.windows(over: urls) { return Self.snapshot(windows) }
        guard let fresh = try await session.renewed(over: urls), let windows = try await fresh.windows(over: urls) else { throw ProviderError.loginExpired }
        fresh.save(to: file, replacing: session)
        return Self.snapshot(windows)
    }

    static func snapshot(_ windows: [LimitWindow]) -> ProviderSnapshot {
        ProviderSnapshot(provider: .gemini, plan: nil, windows: windows, source: .browser)
    }
}
