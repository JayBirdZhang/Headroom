import Foundation

/// A provider's login after its first, kept by its CLI in a config folder of its own (ADR 0020).
public struct Account: Codable, Sendable, Equatable, Identifiable {
    /// The gauge's id: the provider and a number, such as "claude-2". The first login keeps "claude".
    public var id: String
    public var provider: ProviderID
    /// The absolute path, as the CLI is told it.
    public var folder: String

    public init(id: String, provider: ProviderID, folder: String) {
        self.id = id
        self.provider = provider
        self.folder = folder
    }

    /// Providers whose CLI keeps another login in another folder, and the variable that points it there.
    public static let folderVariables: [ProviderID: String] = [
        .claude: "CLAUDE_CONFIG_DIR",
        .codex: "CODEX_HOME",
        .copilot: "COPILOT_HOME",
        .grok: "GROK_HOME",
    ]

    /// Gemini's is a sign-in of Headroom's own, so its folder is Headroom's too.
    public static func supports(_ provider: ProviderID) -> Bool { provider == .gemini || folderVariables[provider] != nil }

    /// Another Gemini login, which no CLI keeps a folder for.
    public static func gemini(after accounts: [Account], in support: URL = Paths.appSupport) -> Account {
        let id = nextID(for: .gemini, after: accounts)
        return Account(id: id, provider: .gemini, folder: support.appendingPathComponent(id, isDirectory: true).path)
    }

    public var folderURL: URL { URL(fileURLWithPath: folder, isDirectory: true) }

    /// Its place among the provider's logins, counting the first as 1.
    public var number: Int { Int(id.split(separator: "-").last ?? "") ?? 2 }

    /// The next free id for a provider, never one in use.
    public static func nextID(for provider: ProviderID, after accounts: [Account]) -> String {
        let used = accounts.filter { $0.provider == provider }.map(\.number)
        return "\(provider.rawValue)-\((used.max() ?? 1) + 1)"
    }

    /// The gauge id's provider part: "claude" for both "claude" and "claude-2".
    public static func app(of gaugeID: String) -> String { String(gaugeID.prefix { $0 != "-" }) }

    /// A short name from the folder's own name when it says more than the provider's
    /// ("~/.claude-work" → "Claude Work"). Otherwise "Claude 2". Never an email: too long for a dial.
    public var defaultName: String {
        var rest = Substring(folderURL.lastPathComponent)
        while rest.first == "." { rest = rest.dropFirst() }
        if rest.lowercased().hasPrefix(provider.rawValue) { rest = rest.dropFirst(provider.rawValue.count) }
        let word = rest.trimmingCharacters(in: CharacterSet(charactersIn: "-_. "))
        guard word.contains(where: \.isLetter), word.count <= 8, !word.contains("@") else { return "\(provider.displayName) \(number)" }
        return "\(provider.displayName) \(word.prefix(1).uppercased() + word.dropFirst())"
    }

    /// The CLI's own sign-in, pointed at this folder: a `NAME=value` word first, then the command.
    public func signInCommand(_ command: [String]) -> [String]? {
        guard let variable = Self.folderVariables[provider] else { return nil }
        return ["\(variable)=\(folder)"] + command
    }

    /// The same folder, however it's spelled.
    public static func sameFolder(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// The folders a provider's first login uses, which an added one mustn't repeat.
    public static func defaultFolders(
        for provider: ProviderID, home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        switch provider {
        case .claude: Paths.claudeConfigDirs(home: home, env: env)
        case .codex: [Paths.codexHome(home: home, env: env)]
        case .copilot: [Paths.copilotHome(home: home, env: env)]
        case .grok: [Paths.grokHome(home: home, env: env)]
        default: []
        }
    }

    /// History in this folder: Claude Code's `projects`, Codex's `sessions` and `archived_sessions`, Grok's `sessions`.
    public var logRoots: [URL] {
        let names: [String] = switch provider {
        case .claude: ["projects"]
        case .codex: ["sessions", "archived_sessions"]
        case .grok: ["sessions"]
        default: []
        }
        return Paths.unique(names.map { folderURL.appendingPathComponent($0, isDirectory: true) }.filter {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0.path, isDirectory: &isDir) && isDir.boolValue
        }.map { $0.resolvingSymlinksInPath() })
    }

    /// What reads its limits. Nil for a provider that can't have a second login.
    public func makeProvider(session: URLSession = .headroom) -> (any UsageProvider)? {
        switch provider {
        case .claude: return ClaudeProvider(session: session, folder: folderURL)
        case .codex: return CodexProvider(session: session, authFile: folderURL.appendingPathComponent("auth.json"))
        case .copilot: return CopilotProvider(folder: folderURL, session: session)
        case .grok: return GrokProvider(folder: folderURL, session: session)
        case .gemini: return GeminiSessionProvider(urls: session, file: GeminiSession.file(of: self))
        default: return nil
        }
    }
}
