import Foundation
@testable import UsageCore
import Testing

@Test func storesWaitForAnotherProcessesWrite() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    _ = try UsageStore(path: url)
    let holder = try SQLiteDB(path: url.path)
    try holder.exec("BEGIN IMMEDIATE")
    nonisolated(unsafe) let release = holder
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { try? release.exec("COMMIT") }
    _ = try UsageStore(path: url)
}

@Test func sameSizeRewriteReadsNewUsage() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("session.jsonl")
    let first = #"{"type":"assistant","timestamp":"2026-09-25T10:00:01Z","message":{"id":"a","model":"claude-test","usage":{"input_tokens":100,"output_tokens":10}}}"# + "\n"
    let second = first.replacingOccurrences(of: "10:00:01", with: "10:00:02").replacingOccurrences(of: #""id":"a""#, with: #""id":"b""#)
    try first.write(to: file, atomically: true, encoding: .utf8)
    let store = try UsageStore(path: dir.appendingPathComponent("db.sqlite"))
    try await store.ingestClaude(roots: [dir])
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: 0); try handle.write(contentsOf: Data(second.utf8)); try handle.close()
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: file.path)
    try await store.ingestClaude(roots: [dir])
    #expect(try await store.daily(since: "0000").reduce(0) { $0 + $1.tokens.total } == 220)
}
