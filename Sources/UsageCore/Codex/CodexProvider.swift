import Foundation

/// Codex limits via the Codex CLI's stored OAuth login (`auth.json`) and ChatGPT's usage endpoint.
/// Read-only (ADR 0001): never refreshes tokens, never reads browser cookies, never launches `codex`.
public struct CodexProvider: UsageProvider {
    public let id = ProviderID.codex
    private let session: URLSession
    private let authFile: URL?

    public init(session: URLSession = .headroom, authFile: URL? = nil) {
        self.session = session
        self.authFile = authFile
    }

    private var resolvedAuthFile: URL {
        authFile ?? CodexCredentials.authFileURL()
    }

    /// Cheap detection: checks `auth.json` for OAuth tokens, caching by modification time and size
    /// so repeated refreshes only `stat()`. API-key-only setups return `false`.
    public func isConfigured() -> Bool {
        CodexCredentials.hasOAuthLogin(at: resolvedAuthFile)
    }

    public func fetch() async throws -> ProviderSnapshot {
        let creds: CodexCredentials
        do {
            creds = try CodexCredentials.load(from: resolvedAuthFile)
        } catch ProviderError.notConfigured {
            if authFile == nil && Paths.locateCLI("codex") == nil && !CodexCredentials.hasConfigDirectory() {
                throw ProviderError.notInstalled
            }
            throw ProviderError.notConfigured
        }
        guard !creds.isExpired else { throw ProviderError.loginExpired }
        let usage = try await CodexUsageAPI.fetchUsage(creds, session: session)
        var snapshot = CodexUsageAPI.snapshot(from: usage)
        // Only an added login is named by its email (ADR 0020).
        if authFile != nil { snapshot.account = creds.email }
        guard !snapshot.windows.isEmpty else {
            throw ProviderError.unexpectedFormat("missing windows")
        }
        return snapshot
    }
}
