import Foundation

/// The Gemini app's own limits, read with the browser's login for gemini.google.com (ADR 0005).
/// They are separate from Antigravity's.
public struct GeminiAppProvider: UsageProvider {
    /// Which browser profile and signed-in account the limits come from.
    public struct Account: Codable, Sendable, Equatable {
        var profile: String
        var index: Int
    }

    typealias Login = (profile: String, cookies: [String: String])

    public let id = ProviderID.gemini
    /// The account found last time, so a refresh is one request and not one per account.
    private let known: Account?
    private let found: @Sendable (Account) -> Void
    private let session: URLSession
    private let logins: @Sendable () -> [Login]

    public init(known: Account? = nil, found: @escaping @Sendable (Account) -> Void = { _ in }) {
        self.init(known: known, session: .headroom, logins: {
            BrowserCookies.sessions(domains: ["google.com", "gemini.google.com"], required: "__Secure-1PSID")
        }, found: found)
    }

    init(
        known: Account?, session: URLSession, logins: @escaping @Sendable () -> [Login],
        found: @escaping @Sendable (Account) -> Void
    ) {
        self.known = known
        self.session = session
        self.logins = logins
        self.found = found
    }

    public func isConfigured() -> Bool { false }

    public func fetch() async throws -> ProviderSnapshot {
        let logins = logins()
        guard !logins.isEmpty else { throw ProviderError.notConfigured }
        if let known, let login = logins.first(where: { $0.profile == known.profile }),
           let windows = try await windows(login, account: known.index) {
            return snapshot(windows)
        }
        // Several profiles may be signed in to Google. The one that has used the most is the one in use.
        var best: (account: Account, windows: [LimitWindow])?
        for login in logins {
            for index in 0..<3 {
                // The first account may have no limits (a school or work one) while the next does.
                guard let windows = try await windows(login, account: index) else { continue }
                if best.map({ Self.weight(windows) > Self.weight($0.windows) }) ?? true {
                    best = (Account(profile: login.profile, index: index), windows)
                }
            }
        }
        guard let best else { throw ProviderError.loginExpired }
        found(best.account)
        return snapshot(best.windows)
    }

    private static func weight(_ windows: [LimitWindow]) -> Double { windows.map(\.usedPercent).reduce(0, +) }

    private func snapshot(_ windows: [LimitWindow]) -> ProviderSnapshot {
        ProviderSnapshot(provider: .gemini, plan: nil, windows: windows, source: .browser)
    }

    /// nil when this account is signed out or has no limits.
    private func windows(_ login: Login, account: Int) async throws -> [LimitWindow]? {
        let header = login.cookies.filter { HTTP.isHeaderSafe($0.value) }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        do {
            let data = try await HTTP.send(
                GeminiAppAPI.request(cookieHeader: header, account: account), session: session, providerName: "Gemini")
            return try GeminiAppAPI.windows(from: data)
        } catch let error as ProviderError where error.isAuthFailure { return nil }
    }
}
