import Foundation

/// Claude limits via Claude Code's stored OAuth login and Anthropic's usage endpoint.
public struct ClaudeProvider: UsageProvider {
    public let id = ProviderID.claude
    private let session: URLSession

    public init(session: URLSession = .headroom) {
        self.session = session
    }

    public func isConfigured() -> Bool {
        ClaudeCredentials.hasStoredLogin()
    }

    public func fetch() async throws -> ProviderSnapshot {
        let creds: ClaudeCredentials
        do {
            creds = try ClaudeCredentials.load()
        } catch ProviderError.notConfigured {
            if Paths.locateCLI("claude") == nil && !ClaudeCredentials.hasConfigDirectory() {
                throw ProviderError.notInstalled
            }
            throw ProviderError.notConfigured
        }
        // An expired token would just 401. Claude Code refreshes it on its next run.
        guard !creds.isExpired else { throw ProviderError.loginExpired }
        let usage = try await ClaudeUsageAPI.fetchUsage(accessToken: creds.accessToken, session: session)
        guard usage.hasKnownField else { throw ProviderError.unexpectedFormat("missing usage fields") }
        return ClaudeUsageAPI.snapshot(from: usage, plan: creds.planName)
    }
}
