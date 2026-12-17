import Foundation

/// Claude limits via Claude Code's stored OAuth login and Anthropic's usage endpoint.
public struct ClaudeProvider: UsageProvider {
    public let id = ProviderID.claude
    private let session: URLSession
    /// An added login's config folder (ADR 0020). Nil for the first login.
    private let folder: URL?

    public init(session: URLSession = .headroom, folder: URL? = nil) {
        self.session = session
        self.folder = folder
    }

    public func isConfigured() -> Bool {
        if let folder { return FileManager.default.fileExists(atPath: folder.path) }
        return ClaudeCredentials.hasLocalSetup()
    }

    public func fetch() async throws -> ProviderSnapshot {
        let creds: ClaudeCredentials
        do {
            creds = try folder.map { try ClaudeCredentials.load(folder: $0) } ?? ClaudeCredentials.load()
        } catch ProviderError.notConfigured where folder == nil {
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
