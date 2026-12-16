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

private func jwt(_ payload: String) -> String {
    let body = Data(payload.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    return "eyJhbGciOiJub25lIn0.\(body).sig"
}

@Test func codexEmailComesFromTheIDTokenAlreadyInTheFile() throws {
    #expect(CodexCredentials.emailFromJWT(jwt(#"{"email":"me@example.com"}"#)) == "me@example.com")
    #expect(CodexCredentials.emailFromJWT(jwt(#"{"https://api.openai.com/profile":{"email":"p@example.com"}}"#)) == "p@example.com")
    #expect(CodexCredentials.emailFromJWT(jwt(#"{"email":"not an email"}"#)) == nil)
    #expect(CodexCredentials.emailFromJWT("garbage") == nil)

    let file = #"{"tokens":{"access_token":"at","id_token":"\#(jwt(#"{"email":"work@example.com","https://api.openai.com/auth":{"chatgpt_account_id":"acct"}}"#))"}}"#
    let creds = try CodexCredentials.parse(Data(file.utf8))
    #expect(creds.email == "work@example.com")
    #expect(creds.accountId == "acct")
    let noToken = try CodexCredentials.parse(Data(#"{"tokens":{"access_token":"at"}}"#.utf8))
    #expect(noToken.email == nil)
}

@Test func accountsGetIDsNamesAndSignInsOfTheirOwn() {
    let work = Account(id: "claude-2", provider: .claude, folder: "/Users/me/.claude-work")
    #expect(work.number == 2)
    #expect(work.defaultName() == "Claude (Work)")
    #expect(work.defaultName(email: "me@example.com") == "me@example.com")
    #expect(Account(id: "claude-3", provider: .claude, folder: "/Users/me/.claude2").defaultName() == "Claude 3")
    #expect(Account(id: "claude-2", provider: .claude, folder: "/Users/me/claude").defaultName() == "Claude 2")
    #expect(Account(id: "codex-2", provider: .codex, folder: "/Users/me/.codex_personal").defaultName() == "Codex (Personal)")
    #expect(Account(id: "codex-4", provider: .codex, folder: "/Users/me/Work Login").defaultName() == "Codex (Work Login)")

    #expect(Account.nextID(for: .claude, after: []) == "claude-2")
    #expect(Account.nextID(for: .claude, after: [work, Account(id: "codex-5", provider: .codex, folder: "/x")]) == "claude-3")
    #expect(Account.app(of: "claude-2") == "claude")
    #expect(Account.app(of: "codex") == "codex")

    #expect(work.signInCommand(["/bin/claude", "auth", "login"]) == ["CLAUDE_CONFIG_DIR=/Users/me/.claude-work", "/bin/claude", "auth", "login"])
    #expect(Account(id: "codex-2", provider: .codex, folder: "/c").signInCommand(["codex", "login"]) == ["CODEX_HOME=/c", "codex", "login"])
    #expect(Account(id: "gemini-2", provider: .gemini, folder: "/g").signInCommand(["x"]) == nil)
    #expect(Account.supports(.claude) && Account.supports(.codex))
    #expect(!Account.supports(.gemini) && !Account.supports(.antigravity))
    #expect(Account(id: "gemini-2", provider: .gemini, folder: "/g").makeProvider() == nil)
}

@Test func anAddedFolderIsTurnedDownWhenItsTheDefaultOne() throws {
    let home = try tempFolder("home")
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
    let defaults = Account.defaultFolders(for: .claude, home: home, env: [:])
    #expect(defaults.contains { Account.sameFolder($0, home.appendingPathComponent(".claude/")) })
    #expect(!defaults.contains { Account.sameFolder($0, home.appendingPathComponent(".claude-work")) })
    #expect(Account.defaultFolders(for: .codex, home: home, env: ["CODEX_HOME": "/tmp/c"]).map(\.path) == ["/tmp/c"])
}

@Test func anAddedFoldersHistoryIsFound() throws {
    let claudeFolder = try tempFolder(".claude-work")
    #expect(Account(id: "claude-2", provider: .claude, folder: claudeFolder.path).logRoots.isEmpty)
    try FileManager.default.createDirectory(at: claudeFolder.appendingPathComponent("projects/p"), withIntermediateDirectories: true)
    #expect(Account(id: "claude-2", provider: .claude, folder: claudeFolder.path).logRoots.map(\.lastPathComponent) == ["projects"])

    let codexFolder = try tempFolder(".codex-work")
    try FileManager.default.createDirectory(at: codexFolder.appendingPathComponent("archived_sessions"), withIntermediateDirectories: true)
    #expect(Account(id: "codex-2", provider: .codex, folder: codexFolder.path).logRoots.map(\.lastPathComponent) == ["archived_sessions"])
}

@Test func anAddedClaudeFolderIsFoundByItsFolderAlone() throws {
    let folder = try tempFolder(".claude-work")
    #expect(ClaudeProvider(folder: folder).isConfigured())
    #expect(!ClaudeProvider(folder: folder.appendingPathComponent("gone")).isConfigured())
}

@Test func aSnapshotFromAnOlderVersionHasNoAccount() throws {
    let old = #"{"provider":"codex","windows":[],"source":"cli","fetchedAt":0}"#
    let snapshot = try JSONDecoder().decode(ProviderSnapshot.self, from: Data(old.utf8))
    #expect(snapshot.account == nil)
    var withAccount = snapshot
    withAccount.account = "me@example.com"
    #expect(try JSONDecoder().decode(ProviderSnapshot.self, from: JSONEncoder().encode(withAccount)).account == "me@example.com")
}
