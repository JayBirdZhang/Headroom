import Foundation

public enum Paths {
    public static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    public static var appSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Headroom", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Common CLI install folders. Child process PATHs put system installs first.
    static func cliDirectories(home: URL = Paths.home, systemFirst: Bool = false) -> [String] {
        installDirectories(home: home, systemFirst: systemFirst) + nixDirectories(home: home)
    }

    private static func installDirectories(home: URL, systemFirst: Bool) -> [String] {
        let local = [home.appendingPathComponent(".local/bin").path]
        let system = ["/opt/homebrew/bin", "/usr/local/bin"]
        let preferred = systemFirst ? system + local : local + system
        let additional = [".bun/bin", ".volta/bin", "bin"].map { home.appendingPathComponent($0).path }
        return preferred + additional
    }

    /// Where Nix (home-manager, nix-darwin) links installed CLIs.
    private static func nixDirectories(home: URL) -> [String] {
        [".nix-profile/bin", ".local/state/nix/profile/bin"].map { home.appendingPathComponent($0).path }
            + ["/etc/profiles/per-user/\(NSUserName())/bin", "/run/current-system/sw/bin", "/nix/var/nix/profiles/default/bin"]
    }

    /// Find a CLI by its install location, since GUI apps get a minimal PATH.
    static func locateCLI(_ name: String, home: URL = Paths.home) -> String? {
        let candidates = cliDirectories(home: home).map { "\($0)/\(name)" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Give launched CLIs access to interpreters such as Volta's node shim. Nix's folders come last:
    /// a Nix profile can hold GNU coreutils, which would shadow the BSD tools a CLI's script expects.
    static func cliPATH(inherited: String?, home: URL = Paths.home) -> String {
        var directories = installDirectories(home: home, systemFirst: true) + ["/usr/bin", "/bin"]
        if let inherited, !inherited.isEmpty { directories.append(inherited) }
        return (directories + nixDirectories(home: home)).joined(separator: ":")
    }

    /// Claude Code config dirs: `CLAUDE_CONFIG_DIR` (comma-separated) or `~/.claude` and
    /// `~/.config/claude`, whichever exist.
    public static func claudeConfigDirs(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment) -> [URL]
    {
        if let entries = claudeConfigDirEntries(env: env) { return entries.map(\.folder) }
        let candidates = [
            home.appendingPathComponent(".claude", isDirectory: true),
            home.appendingPathComponent(".config/claude", isDirectory: true),
        ]
        let existing = candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
        return existing.isEmpty ? [candidates[0]] : existing
    }

    /// `CLAUDE_CONFIG_DIR`'s folders as written, each with the folder it names; nil when it isn't
    /// set. Claude Code names its Keychain item after the spelling, trailing slash and all.
    static func claudeConfigDirEntries(env: [String: String]) -> [(spelling: String, folder: URL)]? {
        guard let custom = env["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespaces), !custom.isEmpty else { return nil }
        return custom.split(separator: ",").map {
            let spelling = $0.trimmingCharacters(in: .whitespaces)
            return (spelling, URL(fileURLWithPath: (spelling as NSString).expandingTildeInPath, isDirectory: true))
        }
    }

    /// Codex CLI config folder: `CODEX_HOME` or `~/.codex`.
    public static func codexHome(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        cliHome("CODEX_HOME", default: ".codex", home: home, env: env)
    }

    /// Copilot CLI config folder: `COPILOT_HOME` or `~/.copilot`.
    public static func copilotHome(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        cliHome("COPILOT_HOME", default: ".copilot", home: home, env: env)
    }

    /// Grok CLI config folder: `GROK_HOME` or `~/.grok`.
    public static func grokHome(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        cliHome("GROK_HOME", default: ".grok", home: home, env: env)
    }

    /// An XDG directory if absolute, as those CLIs read it, else its default in `home`.
    public static func xdgConfig(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let custom = env["XDG_CONFIG_HOME"]?.trimmingCharacters(in: .whitespaces), custom.hasPrefix("/") {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return home.appendingPathComponent(".config", isDirectory: true)
    }

    /// `gh`'s config folder: `GH_CONFIG_DIR`, else `gh` in the XDG config directory.
    public static func ghConfig(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let custom = env["GH_CONFIG_DIR"]?.trimmingCharacters(in: .whitespaces), !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return xdgConfig(home: home, env: env).appendingPathComponent("gh", isDirectory: true)
    }

    private static func cliHome(
        _ variable: String, default folder: String, home: URL, env: [String: String]
    ) -> URL {
        if let custom = env[variable]?.trimmingCharacters(in: .whitespaces), !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return home.appendingPathComponent(folder, isDirectory: true)
    }

    /// Existing Grok session folder (`sessions`). Empty when Grok isn't installed or has no sessions.
    public static func grokLogRoots(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        let sessions = grokHome(home: home, env: env).appendingPathComponent("sessions", isDirectory: true)
        return isDirectory(sessions) ? [sessions.resolvingSymlinksInPath()] : []
    }

    /// Existing Codex session folders (`sessions` and `archived_sessions`). Empty when Codex isn't installed.
    public static func codexLogRoots(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        let base = codexHome(home: home, env: env)
        let candidates = [
            base.appendingPathComponent("sessions", isDirectory: true),
            base.appendingPathComponent("archived_sessions", isDirectory: true),
        ]
        return unique(candidates.filter(isDirectory).map { $0.resolvingSymlinksInPath() })
    }

    /// Where Claude Code logs transcripts.
    public static func claudeLogRoots(
        home: URL = Paths.home, env: [String: String] = ProcessInfo.processInfo.environment) -> [URL]
    {
        unique(claudeConfigDirs(home: home, env: env).map { $0.appendingPathComponent("projects", isDirectory: true) })
    }

    /// Existing Antigravity conversation folders across CLI, desktop, ACP and T3 Code.
    public static func antigravityConversationRoots(home: URL = Paths.home) -> [URL] {
        var candidates = [
            home.appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true),
            home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true),
            home.appendingPathComponent(".gemini/antigravity-acp/conversations", isDirectory: true),
        ]
        let t3Base = home.appendingPathComponent(".t3/userdata/providers/antigravity", isDirectory: true)
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: t3Base.path) {
            for entry in entries.inOrder(<) {
                candidates.append(
                    t3Base.appendingPathComponent(entry, isDirectory: true)
                        .appendingPathComponent("antigravity-acp/conversations", isDirectory: true))
            }
        }
        return unique(candidates.filter(isDirectory).map { $0.resolvingSymlinksInPath() })
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// One of each place, keeping the order. A link gives way to the folder it points at, since the
    /// log walk doesn't follow a link at its root.
    static func unique(_ urls: [URL]) -> [URL] {
        var kept: [String: Int] = [:]
        var result: [URL] = []
        for url in urls {
            let place = url.resolvingSymlinksInPath().path
            if let i = kept[place] {
                let isLink = (try? result[i].resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
                if isLink { result[i] = url }
            } else {
                kept[place] = result.count
                result.append(url)
            }
        }
        return result
    }
}
