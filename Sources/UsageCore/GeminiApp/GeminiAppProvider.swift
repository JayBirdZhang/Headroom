import Foundation

/// The Gemini app's own limits. They are separate from Antigravity's.
public struct GeminiAppProvider: Sendable {
    private let session: URLSession

    public init(session: URLSession = .usageChecker) { self.session = session }

    struct Reading: Sendable {
        var profile: String
        var account: Int
        var windows: [LimitWindow]
    }

    /// One reading per browser profile that can show Gemini limits.
    func readings() async throws -> [Reading] {
        let sessions = BrowserCookies.sessions(domains: ["google.com", "gemini.google.com"], required: "__Secure-1PSID")
        guard !sessions.isEmpty else { throw ProviderError.notConfigured }
        var found: [Reading] = []
        for login in sessions {
            let header = login.cookies.filter { HTTP.isHeaderSafe($0.value) }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
            for account in 0..<3 {
                let request = GeminiAppAPI.request(cookieHeader: header, account: account)
                let data: Data
                do { data = try await HTTP.send(request, session: session, providerName: "Gemini") }
                catch ProviderError.loginExpired { break }
                if let windows = try GeminiAppAPI.windows(from: data) {
                    found.append(Reading(profile: login.profile, account: account, windows: windows))
                }
            }
        }
        return found
    }

    /// Developer check: percentages and resets only.
    public func describe() async throws -> [String] {
        try await readings().enumerated().map { i, r in
            "profile \(i + 1) account \(r.account): " + r.windows.map {
                "\($0.title) \(String(format: "%.3f", $0.usedPercent))% resets \($0.resetsAt.map { ISO8601DateFormatter().string(from: $0) } ?? "-")"
            }.joined(separator: ", ")
        }
    }
}
