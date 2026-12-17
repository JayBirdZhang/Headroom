import Foundation
import Testing
@testable import UsageCore

// Per-account history databases (ADR 0020). Every log here is made up.

private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-account-history-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func claudeAssistantLine(
    id: String, ts: String = "2026-09-25T10:00:00.000Z", model: String = "claude-opus-5",
    input: Int, output: Int, cw: Int = 0, cr: Int = 0
) -> String {
    """
    {"type":"assistant","timestamp":"\(ts)","message":{"id":"\(id)","model":"\(model)","usage":{"input_tokens":\(input),"output_tokens":\(output),"cache_creation_input_tokens":\(cw),"cache_read_input_tokens":\(cr)}}}
    """
}

private func codexLine(_ ts: String, _ type: String, _ payload: String) -> String {
    #"{"timestamp":"\#(ts)","type":"\#(type)","payload":\#(payload)}"#
}

private func codexTokenCount(_ ts: String, total: (Int, Int, Int), last: (Int, Int, Int)) -> String {
    """
    {"timestamp":"\(ts)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(total.0),"cached_input_tokens":\(total.1),"output_tokens":\(total.2)},"last_token_usage":{"input_tokens":\(last.0),"cached_input_tokens":\(last.1),"cache_write_input_tokens":0,"output_tokens":\(last.2)}}}}
    """
}

@Test func accountPathPlacesDatabaseBesideMain() {
    let main = URL(fileURLWithPath: "/tmp/Headroom/usage.sqlite")
    #expect(UsageStore.accountPath("claude-2", beside: main).path == "/tmp/Headroom/usage-claude-2.sqlite")
    #expect(UsageStore.accountPath("codex-3", beside: main).path == "/tmp/Headroom/usage-codex-3.sqlite")

    let custom = URL(fileURLWithPath: "/var/sandbox/bench.db.sqlite")
    #expect(UsageStore.accountPath("claude-4", beside: custom).path == "/var/sandbox/bench.db-claude-4.sqlite")
}

@Test func ingestAccountReadsOnlyClaudeAccountsFolder() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let folder = dir.appendingPathComponent(".claude-work", isDirectory: true)
    let projects = folder.appendingPathComponent("projects/p", isDirectory: true)
    let sessions = folder.appendingPathComponent("sessions/2026/09/25", isDirectory: true)
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

    try (claudeAssistantLine(id: "msg_acct", input: 12, output: 34, cr: 56) + "\n")
        .write(to: projects.appendingPathComponent("s1.jsonl"), atomically: true, encoding: .utf8)
    // A Codex rollout inside the same folder must be ignored for a Claude account.
    try [
        codexLine("2026-09-25T10:00:00.000Z", "session_meta", #"{"id":"c1"}"#),
        codexLine("2026-09-25T10:00:01.000Z", "turn_context", #"{"model":"gpt-5.3-codex"}"#),
        codexTokenCount("2026-09-25T10:00:05.000Z", total: (100, 0, 20), last: (100, 0, 20)),
    ].joined(separator: "\n").appending("\n")
        .write(to: sessions.appendingPathComponent("rollout.jsonl"), atomically: true, encoding: .utf8)

    let main = dir.appendingPathComponent("usage.sqlite")
    let account = Account(id: "claude-2", provider: .claude, folder: folder.path)
    let store = try UsageStore(path: UsageStore.accountPath(account.id, beside: main))

    let result = try await store.ingest(account: account)
    #expect(result.filesScanned == 1)
    #expect(result.recordsAdded == 1)

    let rows = try await store.daily(since: "2020-01-01")
    #expect(rows.count == 1)
    #expect(rows[0].provider == .claude)
    #expect(rows[0].model == "claude-opus-5")
    #expect(rows[0].tokens == TokenCounts(input: 12, output: 34, cacheWrite: 0, cacheRead: 56))

    // Empty account folder does no work and never touches default roots.
    let emptyFolder = dir.appendingPathComponent(".claude-empty", isDirectory: true)
    try FileManager.default.createDirectory(at: emptyFolder, withIntermediateDirectories: true)
    let emptyStore = try UsageStore(path: UsageStore.accountPath("claude-3", beside: main))
    let emptyResult = try await emptyStore.ingest(account: Account(id: "claude-3", provider: .claude, folder: emptyFolder.path))
    #expect(emptyResult.filesScanned == 0 && emptyResult.bytesRead == 0 && emptyResult.recordsAdded == 0)
    #expect(try await emptyStore.daily(since: "2020-01-01").isEmpty)
}

@Test func ingestAccountReadsOnlyCodexAccountsFolder() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let folder = dir.appendingPathComponent(".codex-work", isDirectory: true)
    let sessions = folder.appendingPathComponent("sessions/2026/09/25", isDirectory: true)
    let archived = folder.appendingPathComponent("archived_sessions", isDirectory: true)
    let projects = folder.appendingPathComponent("projects/p", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)

    try [
        codexLine("2026-09-25T10:00:00.000Z", "session_meta", #"{"id":"s1"}"#),
        codexLine("2026-09-25T10:00:01.000Z", "turn_context", #"{"model":"gpt-5.3-codex"}"#),
        codexTokenCount("2026-09-25T10:00:05.000Z", total: (100, 20, 10), last: (100, 20, 10)),
    ].joined(separator: "\n").appending("\n")
        .write(to: sessions.appendingPathComponent("rollout-1.jsonl"), atomically: true, encoding: .utf8)

    try [
        codexLine("2026-09-25T11:00:00.000Z", "session_meta", #"{"id":"s2"}"#),
        codexLine("2026-09-25T11:00:01.000Z", "turn_context", #"{"model":"gpt-5.3-codex"}"#),
        codexTokenCount("2026-09-25T11:00:05.000Z", total: (50, 10, 5), last: (50, 10, 5)),
    ].joined(separator: "\n").appending("\n")
        .write(to: archived.appendingPathComponent("rollout-2.jsonl"), atomically: true, encoding: .utf8)

    // A Claude transcript inside the same folder must be ignored for a Codex account.
    try (claudeAssistantLine(id: "msg_ignored", input: 99, output: 99) + "\n")
        .write(to: projects.appendingPathComponent("s1.jsonl"), atomically: true, encoding: .utf8)

    let main = dir.appendingPathComponent("usage.sqlite")
    let account = Account(id: "codex-2", provider: .codex, folder: folder.path)
    let store = try UsageStore(path: UsageStore.accountPath(account.id, beside: main))

    let result = try await store.ingest(account: account)
    #expect(result.filesScanned == 2)
    #expect(result.recordsAdded == 2)

    let rows = try await store.daily(since: "2020-01-01")
    #expect(rows.count == 1)
    #expect(rows[0].provider == .codex)
    #expect(rows[0].model == "gpt-5.3-codex")
    #expect(rows[0].tokens == TokenCounts(input: 120, output: 15, cacheWrite: 0, cacheRead: 30))
}

@Test func ingestAccountReadsOnlyGrokAccountsFolder() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let folder = dir.appendingPathComponent(".grok-work", isDirectory: true)
    let session = folder.appendingPathComponent("sessions/proj/sess-1", isDirectory: true)
    let projects = folder.appendingPathComponent("projects/p", isDirectory: true)
    try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)

    let turn = #"{"timestamp":1790334000,"params":{"update":{"sessionUpdate":"turn_completed","prompt_id":"p1","usage":{"modelUsage":{"grok-4":{"inputTokens":200,"outputTokens":40,"cachedReadTokens":50,"cacheCreationTokens":0,"costUsdTicks":25000000000}}}}}}"#
    try (turn + "\n").write(to: session.appendingPathComponent("updates.jsonl"), atomically: true, encoding: .utf8)
    // A Claude log in the same folder must be ignored for a Grok account.
    try (claudeAssistantLine(id: "msg_grok_ignored", input: 99, output: 99) + "\n")
        .write(to: projects.appendingPathComponent("s1.jsonl"), atomically: true, encoding: .utf8)

    let main = dir.appendingPathComponent("usage.sqlite")
    let account = Account(id: "grok-2", provider: .grok, folder: folder.path)
    let store = try UsageStore(path: UsageStore.accountPath(account.id, beside: main))

    let result = try await store.ingest(account: account)
    #expect(result.filesScanned == 1)
    #expect(result.recordsAdded == 1)

    let rows = try await store.daily(since: "2020-01-01")
    #expect(rows.count == 1)
    #expect(rows[0].provider == .grok)
    #expect(rows[0].model == "grok-4")
    #expect(rows[0].tokens == TokenCounts(input: 150, output: 40, cacheWrite: 0, cacheRead: 50))
    #expect(abs((rows[0].reportedCost ?? 0) - 2.5) < 1e-9)
}

@Test func removeFilesDeletesDatabaseAndSiblings() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let db = dir.appendingPathComponent("usage-claude-2.sqlite")
    let siblings = ["", "-wal", "-shm", "-journal"].map { URL(fileURLWithPath: db.path + $0) }
    for url in siblings { try Data("x".utf8).write(to: url) }
    let unrelated = dir.appendingPathComponent("usage-claude-2.sqlite.bak")
    try Data("keep".utf8).write(to: unrelated)

    UsageStore.removeFiles(at: db)

    let fm = FileManager.default
    for url in siblings { #expect(!fm.fileExists(atPath: url.path)) }
    #expect(fm.fileExists(atPath: unrelated.path))
    // Safe when already absent.
    UsageStore.removeFiles(at: db)
}

@Test func removeAccountFilesKeepsListedIDsAndNeverTouchesMainOrUnrelated() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let main = dir.appendingPathComponent("usage.sqlite")
    let mainFiles = ["usage.sqlite", "usage.sqlite-wal", "usage.sqlite-shm", "usage.sqlite-journal"]
    let keptAccounts = [
        "usage-claude-2.sqlite", "usage-claude-2.sqlite-wal",
        "usage-codex-3.sqlite", "usage-codex-3.sqlite-shm",
        "usage-grok-2.sqlite",
    ]
    let staleAccounts = [
        "usage-claude-3.sqlite", "usage-claude-3.sqlite-wal", "usage-claude-3.sqlite-shm", "usage-claude-3.sqlite-journal",
        "usage-codex-2.sqlite", "usage-codex-10.sqlite-wal",
        "usage-grok-3.sqlite", "usage-copilot-2.sqlite",
    ]
    let unrelated = [
        "limits.json",
        "usage-backup-2.sqlite",
        "usage-claude-work.sqlite",
        "usage-claude-2-extra.sqlite",
        "usage-claude-3.sqlite.bak",
        "other-claude-3.sqlite",
        "usage-claude-.sqlite",
    ]

    for name in mainFiles + keptAccounts + staleAccounts + unrelated {
        try Data("x".utf8).write(to: dir.appendingPathComponent(name))
    }

    UsageStore.removeAccountFiles(beside: main, keeping: ["claude-2", "codex-3", "grok-2"])

    let fm = FileManager.default
    for name in mainFiles + keptAccounts + unrelated {
        #expect(fm.fileExists(atPath: dir.appendingPathComponent(name).path), "should keep \(name)")
    }
    for name in staleAccounts {
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent(name).path), "should remove \(name)")
    }

    UsageStore.removeAccountFiles(beside: main, keeping: [])
    for name in mainFiles + unrelated {
        #expect(fm.fileExists(atPath: dir.appendingPathComponent(name).path), "should still keep \(name)")
    }
    for name in keptAccounts {
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent(name).path), "should now remove \(name)")
    }
}
