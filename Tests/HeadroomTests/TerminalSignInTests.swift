import Foundation
import Testing
@testable import Headroom
@testable import UsageCore

@MainActor @Test func aRejectedClaudeLoginCanBeFixedFromSettings() async throws {
    let now = Date()
    final class Login: @unchecked Sendable { var works = false, fetches = 0 }
    let login = Login()
    var limits = LimitCache()
    limits.everFound = [.claude]
    limits.problems[.claude] = ReadingProblem(.signedOut, detail: "HTTP 403")
    var ran: [[String]] = []
    var finish: (@MainActor () -> Void)?
    let model = UsageModel(
        limits: limits, notBefore: [.claude: now + 3600],
        makeProviders: { _, _ in
            [(StubUsageProvider(id: .claude) {
                login.fetches += 1
                guard login.works else { throw ProviderError.unauthorized(status: 403) }
                return ProviderSnapshot(
                    provider: .claude, plan: nil,
                    windows: [LimitWindow(id: "session", title: "5-hour", usedPercent: 42, resetsAt: now + 3600, durationSeconds: 5 * 3600)],
                    fetchedAt: now)
            }, 60)]
        },
        findSignIn: { $0 == .claude ? ["/bin/claude", "auth", "login"] : nil },
        runInTerminal: { ran.append($0); finish = $1 })
    #expect(model.signInCommands == [ProviderID.claude: ["/bin/claude", "auth", "login"]])

    model.signInWithTerminal(.codex)
    #expect(ran.isEmpty)

    // Given up on: it stays signed out, and the button stays.
    model.signInWithTerminal(.claude)
    #expect(ran == [["/bin/claude", "auth", "login"]])
    #expect(login.fetches == 0)
    finish?()
    for _ in 0..<100 where login.fetches == 0 { try await Task.sleep(for: .milliseconds(10)) }
    try await Task.sleep(for: .milliseconds(50))
    #expect(model.signInCommands[.claude] != nil)

    // Signed in: read again at once, without waiting out the last failure.
    login.works = true
    model.signInWithTerminal(.claude)
    finish?()
    for _ in 0..<100 where model.problems[.claude] != nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.problems[.claude] == nil)
    #expect(model.signInCommands.isEmpty)
}

@MainActor @Test func settingsSaysWhyALoginStoppedWorking() {
    func detail(_ error: ProviderError, _ provider: ProviderID = .claude) -> String {
        UsageModel.explain(error).0.settingsDetail(for: provider, hasSignIn: true)
    }
    #expect(detail(.loginExpired) == "Login expired")
    #expect(detail(.unauthorized(status: 403)) == "Login rejected (HTTP 403)")
    #expect(detail(.notConfigured) == "Signed out")
    #expect(detail(.httpStatus(503)) == "Service error (HTTP 503). Try again later.")
}

@MainActor @Test func theGlanceOpensSettingsForWhatSettingsCanFix() {
    func opens(_ reason: ReadingProblem.Reason) -> Bool {
        var gauge = Snapshot.sampleGauges(Date())[0]
        gauge.problem = ReadingProblem(reason)
        return gauge.opensSettings
    }
    #expect(opens(.signedOut) && opens(.unavailable) && opens(.badFormat))
    #expect(!opens(.offline) && !opens(.rateLimited))
}

/// Runs the real script with a stand-in for the CLI, without Terminal.
@MainActor @Test func theSignInScriptRunsTheCommandAndTellsWhenItEnds() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("it's a test \(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let cli = folder.appendingPathComponent("cli")
    FileManager.default.createFile(
        atPath: cli.path, contents: Data("#!/bin/sh\necho \"$# $*\" > \"$(dirname \"$0\")/ran\"\nexit 1\n".utf8),
        attributes: [.posixPermissions: 0o700])

    let file = try TerminalSignIn.write([cli.path, "auth", "login"])
    var ended = 0
    TerminalSignIn.watch(file) { ended += 1 }
    let process = Process()
    process.executableURL = file
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    for _ in 0..<300 where ended == 0 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(ended == 1)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(try String(contentsOf: folder.appendingPathComponent("ran"), encoding: .utf8) == "2 auth login\n")
}

/// Stand-in CLI tries to open the sign-in URL twice (via `open` with popup flags, `$BROWSER`, and concurrently);
/// the shim opens only the first URL once in the default browser, passes non-URL `open` calls through, and cleans up.
@MainActor @Test func theSignInShimOpensOnlyTheFirstSignInURLOnce() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-shim-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    let log = folder.appendingPathComponent("opened.log")
    let shimPathFile = folder.appendingPathComponent("shim.path")
    let fakeOpen = folder.appendingPathComponent("fake-open")
    FileManager.default.createFile(
        atPath: fakeOpen.path,
        contents: Data("#!/bin/sh\nprintf '%s\\n' \"$*\" >> '\(log.path)'\n".utf8),
        attributes: [.posixPermissions: 0o700])

    let cli = folder.appendingPathComponent("fake-cli")
    let cliBody = """
        #!/bin/sh
        printf '%s' "$BROWSER" > '\(shimPathFile.path)'
        # First open via PATH with extra flags, then repeat via BROWSER and via open in parallel.
        open -n -a Safari 'https://claude.ai/oauth/authorize?state=first&scope=user'
        "$BROWSER" 'https://claude.ai/oauth/authorize?state=second'
        open 'https://claude.ai/oauth/authorize?state=third' &
        "$BROWSER" 'https://claude.ai/oauth/authorize?state=fourth' &
        wait
        # Non-URL open calls still pass through.
        open '/tmp/not-a-url.txt'
        """
    FileManager.default.createFile(atPath: cli.path, contents: Data(cliBody.utf8), attributes: [.posixPermissions: 0o700])

    let file = try TerminalSignIn.write([cli.path, "auth", "login"], opener: fakeOpen.path)
    var ended = 0
    TerminalSignIn.watch(file) { ended += 1 }
    let process = Process()
    process.executableURL = file
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    for _ in 0..<300 where ended == 0 { try await Task.sleep(for: .milliseconds(10)) }

    #expect(ended == 1)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    let lines = try String(contentsOf: log, encoding: .utf8)
        .split(whereSeparator: \.isNewline)
        .map(String.init)
    #expect(lines == [
        "https://claude.ai/oauth/authorize?state=first&scope=user",
        "/tmp/not-a-url.txt",
    ])
    // The temporary shim directory is removed when the script exits.
    let shimScript = try String(contentsOf: shimPathFile, encoding: .utf8)
    let shimDir = URL(fileURLWithPath: shimScript).deletingLastPathComponent()
    #expect(!FileManager.default.fileExists(atPath: shimDir.path))
}
