import Foundation
@testable import UsageCore
import Testing

@Test func oversizedLineRemainsSkippedAfterAnIncrementalRead() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data(repeating: 0x20, count: 2 * JSONLReader.maxLineBytes).write(to: file)
    let offset = try JSONLReader.forEachLine(url: file, from: 0) { _ in Issue.record("oversized prefix") }
    let line1 = #"{"type":"assistant","timestamp":"2026-09-25T10:00:01Z","message":{"id":"a","model":"claude-test","usage":{"input_tokens":100,"output_tokens":1}}}"# + "\n"
    let line2 = #"{"type":"assistant","timestamp":"2026-09-25T10:00:02Z","message":{"id":"b","model":"claude-test","usage":{"input_tokens":100,"output_tokens":1}}}"# + "\n"
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd(); try handle.write(contentsOf: Data((line1 + line2).utf8)); try handle.close()
    var lines: [String] = []
    _ = try JSONLReader.forEachLine(url: file, from: offset) { lines.append(String(decoding: $0, as: UTF8.self)) }
    #expect(lines == [String(line2.dropLast())])
}

@Test func notificationDoesNotRestartAgentStep() {
    var parser = ClaudeLogParser.Session()
    func assistant(_ id: String, _ seconds: String) -> String {
        #"{"type":"assistant","timestamp":"2026-09-25T10:00:\#(seconds)Z","message":{"id":"\#(id)","model":"claude-test","usage":{"input_tokens":1}}}"#
    }
    _ = Data(assistant("a", "00").utf8).withUnsafeBytes { parser.consume(line: $0) }
    let notification = #"{"type":"user","uuid":"n","timestamp":"2026-09-25T10:00:10Z","origin":{"kind":"task-notification"},"message":{"content":"done"}}"#
    _ = Data(notification.utf8).withUnsafeBytes { parser.consume(line: $0) }
    let events = Data(assistant("b", "20").utf8).withUnsafeBytes { parser.consume(line: $0) }
    guard case let .message(message) = events.last else { Issue.record("expected response"); return }
    #expect(message.stepStart == parseISODate("2026-09-25T10:00:00Z"))
}

@Test func logWatcherWatchesExistingParentForMissingRoot() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    #expect(LogWatcher.watchPaths(roots: [root.appendingPathComponent("not-installed/projects")]) == [root.path])
}
