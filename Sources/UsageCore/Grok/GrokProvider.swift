import Foundation

/// Grok limits, with the login `grok login` keeps. Only the CLI ever renews it: a refresh token can
/// be used once, so doing that here could sign the user out (ADR 0001).
public struct GrokProvider: UsageProvider {
    public let id = ProviderID.grok
    private let logins: GrokLogins
    private let session: URLSession

    public init(session: URLSession = .headroom) {
        self.init(logins: GrokLogins(), session: session)
    }

    /// An added login's config folder (`GROK_HOME`, ADR 0020). Reads only that folder's `auth.json`.
    public init(folder: URL, session: URLSession = .headroom) {
        self.init(logins: GrokLogins(home: folder, env: ProcessInfo.processInfo.environment), session: session)
    }

    init(logins: GrokLogins, session: URLSession = .headroom) {
        self.logins = logins
        self.session = session
    }

    public func isConfigured() -> Bool {
        logins.find() != nil
    }

    public func fetch() async throws -> ProviderSnapshot {
        guard let base = logins.apiBase else { throw ProviderError.notConfigured }
        let login: GrokLogins.Login
        switch logins.lookup() {
        case .missing: throw ProviderError.notConfigured
        case .apiKey: throw ProviderError.apiKeyOnly
        case let .login(found): login = found
        }
        if let ends = login.expiresAt, ends <= Date() { throw ProviderError.loginExpired }
        guard HTTP.isHeaderSafe(login.token) else { throw ProviderError.loginExpired }
        return try await GrokUsageAPI.fetch(base: base, login: login, session: session)
    }
}

/// The login on this Mac that can read Grok's limits, if the CLI would use it for grok.com.
struct GrokLogins: Sendable {
    struct Login: Equatable {
        /// A secret, so it stays out of logs and errors.
        var token: String
        /// Every account has a `team_id`, its own personal one included. This is a real team.
        var isTeam: Bool
        var expiresAt: Date?
    }

    enum Lookup: Equatable {
        case missing
        /// Only an API key, which bills elsewhere and has no limits to show.
        case apiKey
        case login(Login)
    }

    /// The CLI's own login, as its installer names it, then the one older versions kept.
    static let scopes = ["https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828", "https://accounts.x.ai/sign-in"]
    private static let apiKeyMode = "api_key"
    /// An API key bills elsewhere, and the CLI itself ignores the old web logins (`grok` was their old name).
    private static let unusableModes: Set<String> = [apiKeyMode, "web_login", "grok"]
    /// Any of these can make the CLI use another account or server than the file's grok.com login.
    private static let customDeploymentVariables = [
        "GROK_OIDC_ISSUER", "GROK_OIDC_CLIENT_ID", "GROK_OAUTH2_ISSUER", "GROK_OAUTH2_CLIENT_ID",
        "GROK_OAUTH2_PRINCIPAL_TYPE", "GROK_OAUTH2_PRINCIPAL_ID", "GROK_AUTH_PROVIDER_COMMAND",
        "GROK_LOCAL_AUTH", "GROK_MODELS_BASE_URL", "GROK_CONFIG", "GROK_CONFIG_PATH", "GROK_AUTH", "GROK_AUTH_PATH",
    ]
    private static let customDeploymentSection = #"(?m)^\s*(?:\[\[?\s*)?["']?(?:auth|grok_com_config|endpoints)["']?\s*[.\]=]"#

    var home: URL
    /// Where an admin's managed config goes.
    var system = URL(fileURLWithPath: "/etc/grok", isDirectory: true)
    var env: [String: String] = [:]

    /// nil when the CLI points at a server that isn't grok.com or this Mac: a login isn't sent there.
    /// The variable is the CLI's own, so a verification script can point both at a mock.
    var apiBase: URL? {
        guard let custom = env["GROK_CLI_CHAT_PROXY_BASE_URL"]?.trimmingCharacters(in: .whitespaces), !custom.isEmpty
        else { return GrokUsageAPI.defaultBase }
        guard let c = URLComponents(string: custom), let scheme = c.scheme?.lowercased(), let host = c.host?.lowercased(),
              HTTP.isLoopback(scheme: scheme, host: host)
        else { return nil }
        return c.url
    }

    func find() -> Login? {
        if case let .login(login) = lookup() { return login }
        return nil
    }

    /// A custom deployment is left to the CLI, as T3 Code does: the file's login may not be its account.
    func lookup() -> Lookup {
        guard apiBase != nil, !isCustomDeployment,
              let raw = try? Data(contentsOf: home.appendingPathComponent("auth.json")),
              let entries = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
        else { return .missing }
        // The first entry with a token is the login. If the CLI won't use that one, it doesn't try the next.
        let entry = Self.scopes.lazy.compactMap { entries[$0] as? [String: Any] }.first { Self.text($0["key"]) != nil }
        if let login = entry.flatMap(Self.login) { return .login(login) }
        let hasAPIKey = entries.values.contains {
            guard let entry = $0 as? [String: Any] else { return false }
            return Self.text(entry["auth_mode"]) == Self.apiKeyMode && Self.text(entry["key"]) != nil
        }
        return hasAPIKey ? .apiKey : .missing
    }

    private var isCustomDeployment: Bool {
        if Self.customDeploymentVariables.contains(where: { env[$0]?.trimmingCharacters(in: .whitespaces).isEmpty == false }) {
            return true
        }
        let configs = [
            home.appendingPathComponent("config.toml"), home.appendingPathComponent("managed_config.toml"),
            home.appendingPathComponent("requirements.toml"), system.appendingPathComponent("managed_config.toml"),
            system.appendingPathComponent("requirements.toml"),
        ]
        return configs.contains { config in
            (try? String(contentsOf: config, encoding: .utf8))?.range(of: Self.customDeploymentSection, options: .regularExpression) != nil
        }
    }

    private static func login(_ entry: [String: Any]) -> Login? {
        guard let token = text(entry["key"]), !unusableModes.contains(text(entry["auth_mode"]) ?? "") else { return nil }
        // As the CLI tells them apart.
        let isTeam = text(entry["principal_type"])?.caseInsensitiveCompare("team") == .orderedSame && text(entry["team_id"]) != nil
        return Login(token: token, isTeam: isTeam, expiresAt: text(entry["expires_at"]).flatMap(parseISODate))
    }

    static func text(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

extension GrokLogins {
    init(env: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(home: Paths.grokHome(env: env), env: env)
    }
}
