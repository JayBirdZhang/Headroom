import Foundation
import Testing
@testable import UsageCore

// More than one account (ADR 0020). Every login here is made up.

private func tempFolder(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent(name)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func claudeLogin(_ token: String, expiresIn: TimeInterval) -> Data {
    let ms = Int((Date().timeIntervalSince1970 + expiresIn) * 1000)
    return Data(#"{"claudeAiOauth":{"accessToken":"\#(token)","expiresAt":\#(ms),"subscriptionType":"pro"}}"#.utf8)
}

@Test func anAddedClaudeFolderReadsOnlyItsOwnLogin() throws {
    let home = try tempFolder("home")
    let folder = home.appendingPathComponent(".claude-work", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var asked: [String] = []
    let own = ClaudeCredentials.keychainService(spelling: folder.path)
    let found = try ClaudeCredentials.find(folder: folder, home: home) { service in
        asked.append(service)
        // The default item holds another login, which must never be read for this folder.
        if service == ClaudeCredentials.keychainService { return claudeLogin("default-token", expiresIn: 9000) }
        return service == own ? claudeLogin("work-token", expiresIn: 3600) : nil
    }
    #expect(found?.accessToken == "work-token")
    #expect(!asked.contains(ClaudeCredentials.keychainService))
    #expect(asked == ClaudeCredentials.spellings(of: folder, home: home).map(ClaudeCredentials.keychainService(spelling:)))
}

@Test func anAddedClaudeFolderPrefersItsUnexpiredFileAndIsSignedOutWithoutOne() throws {
    let home = try tempFolder("home")
    let folder = home.appendingPathComponent(".claude-2", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    #expect(try ClaudeCredentials.find(folder: folder, home: home) { _ in nil } == nil)

    try claudeLogin("file-token", expiresIn: 3600).write(to: folder.appendingPathComponent(".credentials.json"))
    var asked = 0
    let found = try ClaudeCredentials.find(folder: folder, home: home) { _ in asked += 1; return nil }
    #expect(found?.accessToken == "file-token")
    #expect(asked == 0)
}

@Test func claudeFolderSpellingsCoverHowAShellWritesThem() {
    let home = URL(fileURLWithPath: "/Users/me", isDirectory: true)
    #expect(ClaudeCredentials.spellings(of: URL(fileURLWithPath: "/Users/me/.claude-work/"), home: home)
        == ["/Users/me/.claude-work", "/Users/me/.claude-work/", "~/.claude-work", "~/.claude-work/"])
    #expect(ClaudeCredentials.spellings(of: URL(fileURLWithPath: "/Volumes/x/claude"), home: home) == ["/Volumes/x/claude", "/Volumes/x/claude/"])
}

@Test func accountsGetIDsNamesAndSignInsOfTheirOwn() {
    let work = Account(id: "claude-2", provider: .claude, folder: "/Users/me/.claude-work")
    #expect(work.number == 2)
    #expect(work.defaultName == "Claude Work")
    #expect(Account(id: "claude-3", provider: .claude, folder: "/Users/me/.claude2").defaultName == "Claude 3")
    #expect(Account(id: "claude-2", provider: .claude, folder: "/Users/me/claude").defaultName == "Claude 2")
    #expect(Account(id: "codex-2", provider: .codex, folder: "/Users/me/.codex_personal").defaultName == "Codex Personal")
    // Short, and never an email.
    #expect(Account(id: "codex-4", provider: .codex, folder: "/Users/me/Work Login Folder").defaultName == "Codex 4")
    #expect(Account(id: "codex-5", provider: .codex, folder: "/Users/me/a@b.co").defaultName == "Codex 5")

    #expect(Account.nextID(for: .claude, after: []) == "claude-2")
    #expect(Account.nextID(for: .claude, after: [work, Account(id: "codex-5", provider: .codex, folder: "/x")]) == "claude-3")
    #expect(Account.app(of: "claude-2") == "claude")
    #expect(Account.app(of: "codex") == "codex")

    #expect(work.signInCommand(["/bin/claude", "auth", "login"]) == ["CLAUDE_CONFIG_DIR=/Users/me/.claude-work", "/bin/claude", "auth", "login"])
    #expect(Account(id: "codex-2", provider: .codex, folder: "/c").signInCommand(["codex", "login"]) == ["CODEX_HOME=/c", "codex", "login"])
    #expect(Account(id: "copilot-2", provider: .copilot, folder: "/p").signInCommand(["copilot", "login"]) == ["COPILOT_HOME=/p", "copilot", "login"])
    #expect(Account(id: "grok-2", provider: .grok, folder: "/g").signInCommand(["grok", "login"]) == ["GROK_HOME=/g", "grok", "login"])
    #expect(Account(id: "gemini-2", provider: .gemini, folder: "/g").signInCommand(["x"]) == nil)
    #expect(Account(id: "cursor-2", provider: .cursor, folder: "/u").signInCommand(["x"]) == nil)
    #expect(Account.supports(.claude) && Account.supports(.codex) && Account.supports(.copilot) && Account.supports(.grok))
    #expect(Account.supports(.gemini) && !Account.supports(.antigravity) && !Account.supports(.cursor))
    #expect(Account(id: "gemini-2", provider: .gemini, folder: "/g").makeProvider()?.id == .gemini)
    #expect(Account(id: "antigravity-2", provider: .antigravity, folder: "/a").makeProvider() == nil)
    #expect(Account(id: "cursor-2", provider: .cursor, folder: "/u").makeProvider() == nil)
    #expect(Account(id: "copilot-2", provider: .copilot, folder: "/p").makeProvider()?.id == .copilot)
    #expect(Account(id: "grok-2", provider: .grok, folder: "/g").makeProvider()?.id == .grok)
}

@Test func anAddedFolderIsTurnedDownWhenItsTheDefaultOne() throws {
    let home = try tempFolder("home")
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
    let defaults = Account.defaultFolders(for: .claude, home: home, env: [:])
    #expect(defaults.contains { Account.sameFolder($0, home.appendingPathComponent(".claude/")) })
    #expect(!defaults.contains { Account.sameFolder($0, home.appendingPathComponent(".claude-work")) })
    #expect(Account.defaultFolders(for: .codex, home: home, env: ["CODEX_HOME": "/tmp/c"]).map(\.path) == ["/tmp/c"])
    #expect(Account.defaultFolders(for: .copilot, home: home, env: ["COPILOT_HOME": "/tmp/p"]).map(\.path) == ["/tmp/p"])
    #expect(Account.defaultFolders(for: .grok, home: home, env: ["GROK_HOME": "/tmp/g"]).map(\.path) == ["/tmp/g"])
}

@Test func anAddedFoldersHistoryIsFound() throws {
    let claudeFolder = try tempFolder(".claude-work")
    #expect(Account(id: "claude-2", provider: .claude, folder: claudeFolder.path).logRoots.isEmpty)
    try FileManager.default.createDirectory(at: claudeFolder.appendingPathComponent("projects/p"), withIntermediateDirectories: true)
    #expect(Account(id: "claude-2", provider: .claude, folder: claudeFolder.path).logRoots.map(\.lastPathComponent) == ["projects"])

    let codexFolder = try tempFolder(".codex-work")
    try FileManager.default.createDirectory(at: codexFolder.appendingPathComponent("archived_sessions"), withIntermediateDirectories: true)
    #expect(Account(id: "codex-2", provider: .codex, folder: codexFolder.path).logRoots.map(\.lastPathComponent) == ["archived_sessions"])

    let grokFolder = try tempFolder(".grok-work")
    #expect(Account(id: "grok-2", provider: .grok, folder: grokFolder.path).logRoots.isEmpty)
    try FileManager.default.createDirectory(at: grokFolder.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    #expect(Account(id: "grok-2", provider: .grok, folder: grokFolder.path).logRoots.map(\.lastPathComponent) == ["sessions"])
}

@Test func anAddedCopilotFolderNeverFallsBackToEditorOrActiveGH() throws {
    let dir = try tempFolder("copilot-added")
    let cliHome = dir.appendingPathComponent("cli", isDirectory: true)
    let editor = dir.appendingPathComponent("editor", isDirectory: true)
    let gh = dir.appendingPathComponent("gh", isDirectory: true)
    try FileManager.default.createDirectory(at: cliHome, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: editor, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: gh, withIntermediateDirectories: true)

    try Data(#"{"github.com:Iv1":{"user":"ed","oauth_token":"ghu_editor"}}"#.utf8)
        .write(to: editor.appendingPathComponent("apps.json"))
    try Data("github.com:\n    user: octocat\n".utf8)
        .write(to: gh.appendingPathComponent("hosts.yml"))

    let isolated = CopilotLogins(cliHome: cliHome, editorConfig: editor, ghConfig: gh, cliOnly: true)
    #expect(isolated.find(optedIn: true) == nil)

    try Data(#"{"lastLoggedInUser":{"host":"https://github.com","login":"work"},"copilotTokens":{"https://github.com:work":"gho_work"}}"#.utf8)
        .write(to: cliHome.appendingPathComponent("config.json"))
    let found = try #require(isolated.find(optedIn: true))
    #expect(found.source == .cli)
    #expect(found.name == "work")
    #expect(isolated.token(for: found, optedIn: true) == "gho_work")
}

@Test func anAddedGrokFolderReadsOnlyItsOwnAuthFile() throws {
    let dir = try tempFolder("grok-isolated")
    let folder = dir.appendingPathComponent(".grok-work", isDirectory: true)
    let emptySystem = dir.appendingPathComponent("etc", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: emptySystem, withIntermediateDirectories: true)

    let provider = GrokProvider(logins: GrokLogins(home: folder, system: emptySystem, env: [:]))
    #expect(!provider.isConfigured())
    let auth = #"{"https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828":{"key":"grok_tok","auth_mode":"oauth"}}"#
    try Data(auth.utf8).write(to: folder.appendingPathComponent("auth.json"))
    #expect(provider.isConfigured())
}

@Test func copilotUntilRefusedDoesNotCacheMissingItems() {
    final class State: @unchecked Sendable {
        var present = false
        var token: String? = nil
        var reads = 0
    }
    let state = State()
    let lookup = CopilotLogins.untilRefused(
        exists: { _ in state.present },
        read: { _ in state.reads += 1; return state.token })

    // Missing item never prompts and never poisons the refusal cache.
    #expect(lookup("https://github.com:alice") == nil)
    #expect(state.reads == 0)

    // After signing in, the item appears and succeeds immediately.
    state.present = true
    state.token = "gho_fresh"
    #expect(lookup("https://github.com:alice") == "gho_fresh")
    #expect(state.reads == 1)

    // A refusal on an existing item IS cached so macOS doesn't keep prompting.
    state.token = nil
    #expect(lookup("https://github.com:bob") == nil)
    #expect(lookup("https://github.com:bob") == nil)
    #expect(state.reads == 2)
}

@Test func anAddedClaudeFolderIsFoundByItsFolderAlone() throws {
    let folder = try tempFolder(".claude-work")
    #expect(ClaudeProvider(folder: folder).isConfigured())
    #expect(!ClaudeProvider(folder: folder.appendingPathComponent("gone")).isConfigured())
}

@Test func anEmailSavedByATestBuildIsDroppedOnTheNextSave() throws {
    let old = #"{"provider":"codex","windows":[],"source":"cli","fetchedAt":0,"account":"me@example.com"}"#
    let snapshot = try JSONDecoder().decode(ProviderSnapshot.self, from: Data(old.utf8))
    #expect(!String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("@"))
}
