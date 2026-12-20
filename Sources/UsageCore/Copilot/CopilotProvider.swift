import Foundation
import os

/// GitHub Copilot limits, with a login something else keeps: the Copilot CLI's, an editor plugin's
/// or `gh`'s. Headroom has no login of its own and never refreshes one (ADR 0001).
public struct CopilotProvider: UsageProvider {
    public let id = ProviderID.copilot
    private let logins: CopilotLogins
    private let isOptedIn: @Sendable () -> Bool
    private let session: URLSession

    /// `isOptedIn`: the user turned Copilot on themselves, which is the consent for the sources
    /// auto-detection must not touch (see `CopilotLogins.find`).
    public init(isOptedIn: @escaping @Sendable () -> Bool = { false }, session: URLSession = .headroom) {
        self.init(logins: CopilotLogins(), isOptedIn: isOptedIn, session: session)
    }

    /// An added Copilot CLI folder (`COPILOT_HOME`, ADR 0020). Reads only that folder's `config.json`
    /// and never falls back to editor plugins or the active `gh` login.
    public init(folder: URL, isOptedIn: @escaping @Sendable () -> Bool = { true }, session: URLSession = .headroom) {
        var logins = CopilotLogins()
        logins.cliHome = folder
        logins.cliOnly = true
        self.init(logins: logins, isOptedIn: isOptedIn, session: session)
    }

    init(logins: CopilotLogins, isOptedIn: @escaping @Sendable () -> Bool = { false }, session: URLSession = .headroom) {
        self.logins = logins
        self.isOptedIn = isOptedIn
        self.session = session
    }

    /// A login readable without a prompt. Only reads files.
    public func isConfigured() -> Bool {
        logins.find(optedIn: false) != nil
    }

    public func fetch() async throws -> ProviderSnapshot {
        let optedIn = isOptedIn()
        guard let login = logins.find(optedIn: optedIn) else { throw ProviderError.notConfigured }
        guard let origin = CopilotUsageAPI.origin(host: login.host) else {
            throw ProviderError.noPlan("unsupported host")
        }
        // May wait on `gh` or on the user answering a Keychain prompt.
        let logins = logins
        let token = await Task.detached(priority: .utility) { logins.token(for: login, optedIn: optedIn) }.value
        guard let token else { throw ProviderError.notConfigured }
        guard HTTP.isHeaderSafe(token) else { throw ProviderError.loginExpired }
        return try await CopilotUsageAPI.fetch(origin: origin, token: token, session: session)
    }
}

/// The logins on this Mac that can read Copilot's limits.
struct CopilotLogins: Sendable {
    /// Which login to use, before any token that takes a program to read.
    struct Login: Sendable {
        enum Source: Sendable { case cli, editor, gh }
        var source: Source
        /// Like `https://github.com`, or as an editor plugin's file names it.
        var host: String
        var name: String?
        /// Holds a secret, so it stays out of logs and errors.
        var storedToken: String?

        /// As `gh` names a host.
        var hostName: String {
            guard let c = URLComponents(string: host), let name = c.host else { return host }
            return c.port.map { "\(name):\($0)" } ?? name
        }
    }

    var cliHome: URL
    var editorConfig: URL
    var ghConfig: URL
    /// True for an added `COPILOT_HOME` folder (ADR 0020): never fall back to editor plugins or active `gh`.
    var cliOnly = false
    /// `gh auth token`: the host without a scheme, and the user if it has to be that one.
    var gh: @Sendable (_ host: String, _ user: String?) -> String? = { _, _ in nil }
    /// The Copilot CLI's Keychain item, by its account (`host:login`).
    var keychain: @Sendable (_ account: String) -> String? = { _ in nil }

    static let keychainService = "copilot-cli"

    /// The Copilot CLI's user comes first, as T3 Code runs Copilot through that CLI, then an editor
    /// plugin's login. A CLI user whose token needs the Keychain, and `gh` when nothing says Copilot
    /// is in use, wait for the user to opt in: one shows a macOS prompt, the other would put a "no
    /// Copilot plan" card in front of everyone signed in to GitHub.
    func find(optedIn: Bool) -> Login? {
        if let cli = cliUser(), cli.storedToken != nil || optedIn || ghName(for: cli) != nil { return cli }
        guard !cliOnly else { return nil }
        return editorLogin() ?? (optedIn ? ghActiveLogin() : nil)
    }

    /// nil when no source can give the login's token any more.
    func token(for login: Login, optedIn: Bool) -> String? {
        if let stored = login.storedToken { return stored }
        if login.source == .gh { return gh(login.hostName, login.name) }
        if let user = ghName(for: login), let token = gh(login.hostName, user) { return token }
        guard optedIn, let name = login.name else { return nil }
        return keychain("\(login.host):\(name)")
    }

    // MARK: Copilot CLI

    /// `config.json` names the current user. Its token is in the Keychain, or in the same file where
    /// there is no Keychain. 1.x starts the file with `//` comments and renamed the keys to camelCase.
    private func cliUser() -> Login? {
        guard let config = Self.json(cliHome.appendingPathComponent("config.json")) else { return nil }
        let user = (config["lastLoggedInUser"] ?? config["last_logged_in_user"]) as? [String: Any]
            ?? ((config["loggedInUsers"] ?? config["logged_in_users"]) as? [[String: Any]])?.first
        guard let host = Self.text(user?["host"]), let name = Self.text(user?["login"]) else { return nil }
        let tokens = (config["copilotTokens"] ?? config["copilot_tokens"]) as? [String: Any]
        return Login(source: .cli, host: host, name: name, storedToken: Self.text(tokens?["\(host):\(name)"]))
    }

    // MARK: Editor plugins

    /// JetBrains, Neovim and others keep `{"github.com:<app>": {"user", "oauth_token"}}`, in
    /// `apps.json`, or with the host alone as the key in the older `hosts.json`.
    private func editorLogin() -> Login? {
        for file in ["apps.json", "hosts.json"] {
            guard let entries = Self.json(editorConfig.appendingPathComponent(file)) else { continue }
            for key in entries.keys.inOrder(<) {
                guard let entry = entries[key] as? [String: Any], let token = Self.text(entry["oauth_token"]),
                      let host = key.split(separator: ":").first,
                      CopilotUsageAPI.origin(host: "https://\(host)") != nil
                else { continue }
                return Login(source: .editor, host: "https://\(host)", name: Self.text(entry["user"]), storedToken: token)
            }
        }
        return nil
    }

    // MARK: gh

    private var ghLines: [String]? {
        (try? String(contentsOf: ghConfig.appendingPathComponent("hosts.yml"), encoding: .utf8))?
            .split(whereSeparator: \.isNewline).map(String.init)
    }

    /// `gh`'s `hosts.yml`, by host: its active user and the others it holds. Only names are taken.
    /// nil without an entry for that host. Tokens are left to `gh auth token`, wherever they live.
    private func ghUsers(host: String) -> (active: String?, all: [String])? {
        guard let lines = ghLines, let start = lines.firstIndex(of: "\(host):") else { return nil }
        let block = lines[(start + 1)...].prefix { $0.hasPrefix(" ") }
        let active = block.first { $0.hasPrefix("    user:") }.map { Self.yamlName($0.dropFirst(9)) }
        // gh writes the users as the only keys this deep: `users:`, then 8 spaces and the name.
        let listed = block.filter { $0.hasPrefix(String(repeating: " ", count: 8)) && $0.dropFirst(8).first != " " && $0.hasSuffix(":") }
            .map { Self.yamlName($0.dropLast()) }
        return (active, listed + [active].compactMap { $0 })
    }

    /// YAML quotes a name that would read as something else, like the login `123`.
    private static func yamlName(_ raw: Substring) -> String {
        let name = raw.trimmingCharacters(in: .whitespaces)
        let isQuoted = name.count >= 2 && name.first == name.last && (name.first == "\"" || name.first == "'")
        return isQuoted ? String(name.dropFirst().dropLast()) : name
    }

    /// The login as `gh` spells it: GitHub ignores case, but `gh auth token --user` doesn't.
    private func ghName(for login: Login) -> String? {
        guard let name = login.name else { return nil }
        return ghUsers(host: login.hostName)?.all.first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// github.com's active user, else that of the first GitHub Enterprise Cloud host `gh` holds.
    private func ghActiveLogin() -> Login? {
        let hosts = ghLines?.filter { !$0.hasPrefix(" ") && $0.hasSuffix(":") }.map { String($0.dropLast()) } ?? []
        guard let host = hosts.first(where: { $0 == "github.com" }) ?? hosts.first(where: { $0.hasSuffix(".ghe.com") }) else { return nil }
        return Login(source: .gh, host: "https://\(host)", name: ghUsers(host: host)?.active)
    }

    /// Asks `gh` for a token through `run`, which gives what `gh` printed for some arguments. A newer
    /// `gh` renews an expiring token when asked for it, which Headroom must not cause (ADR 0001). An
    /// older one has no `--no-refresh`, and doesn't renew. Not knowing which, no token.
    static func ghToken(host: String, user: String?, run: ([String]) -> String?) -> String? {
        guard let help = run(["auth", "token", "--help"]) else { return nil }
        let arguments = ["auth", "token", "--hostname", host] + (user.map { ["--user", $0] } ?? [])
            + (help.contains("--no-refresh") ? ["--no-refresh"] : [])
        return run(arguments)
    }

    // MARK: Helpers

    private static func text(_ value: Any?) -> String? {
        (value as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func json(_ url: URL) -> [String: Any]? {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: raw, options: .json5Allowed)) as? [String: Any]
    }
}

extension CopilotLogins {
    init(env: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(
            cliHome: Paths.copilotHome(env: env),
            editorConfig: Paths.xdgConfig(env: env).appendingPathComponent("github-copilot", isDirectory: true),
            ghConfig: Paths.ghConfig(env: env))
        gh = { host, user in
            guard let gh = Paths.locateCLI("gh") else { return nil }
            return Self.ghToken(host: host, user: user) { ChildProcess.output(of: gh, $0, timeout: 10) }
        }
        keychain = Self.keychainUntilRefused
    }

    /// Its access list holds only the Copilot CLI, so this asks the user. Give them time to answer.
    /// One for the whole app, as a refusal must outlast any one set of logins.
    /// Checks item existence first without `-w` (never prompts) so a missing item isn't cached as refused.
    private static let keychainUntilRefused = untilRefused(
        exists: { account in
            ChildProcess.output(of: "/usr/bin/security", ["find-generic-password", "-s", keychainService, "-a", account], timeout: 10) != nil
        },
        read: { account in
            ChildProcess.output(of: "/usr/bin/security", ["find-generic-password", "-s", keychainService, "-a", account, "-w"], timeout: 60)
        })

    /// A prompt that was refused or left unanswered isn't shown again for that account until the next
    /// launch, rather than every 5 minutes. A missing item isn't cached, so signing in works right away.
    static func untilRefused(
        exists: @escaping @Sendable (String) -> Bool = { _ in true },
        read: @escaping @Sendable (String) -> String?
    ) -> @Sendable (String) -> String? {
        let refused = OSAllocatedUnfairLock(initialState: Set<String>())
        return { account in
            guard !refused.withLock({ $0.contains(account) }) else { return nil }
            guard exists(account) else { return nil }
            let token = read(account)
            if token == nil { refused.withLock { _ = $0.insert(account) } }
            return token
        }
    }
}
