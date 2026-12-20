import Foundation
@testable import UsageCore
import Testing

@Test func readerFailuresAreNotSuccessfulEmptyReads() throws {
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    #expect(throws: (any Error).self) { try JSONLReader.forEachLine(url: missing, from: 0) { _ in } }
    // Opening a directory succeeds, but reading its bytes must fail.
    #expect(throws: (any Error).self) { try JSONLReader.forEachLine(url: FileManager.default.temporaryDirectory, from: 0) { _ in } }
}

@Test func replacementRetainsPersistedHourBucket() throws {
    let old = try #require(Data(#"{"t":{},"s":0,"e":0,"h":10}"#.utf8).withUnsafeBytes { MessageStats.decode(from: $0) })
    let later = try #require(Data(#"{"t":{},"s":0,"e":0,"h":12}"#.utf8).withUnsafeBytes { MessageStats.decode(from: $0) })
    let merged = later.merged(with: old)
    #expect(merged.h == 10)
    var batch = StatBatch()
    batch.replace(day: "2026-09-25", provider: .claude, model: "test", old: old.contributions(tokens: TokenCounts(input: 100)), new: merged.contributions(tokens: TokenCounts(input: 150)))
    #expect(batch.sums.first { $0.key.key == StatKey.hourTokens(10) }?.value == 50)
    #expect(!batch.sums.keys.contains { $0.key == StatKey.hourTokens(12) })
    let legacy = try #require(Data(#"{"t":{},"s":0,"e":0}"#.utf8).withUnsafeBytes { MessageStats.decode(from: $0) })
    #expect(legacy.h == nil)
}
