import Foundation
@testable import UsageCore
import Testing

private final class FailedPricesProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests = 0
    static var count: Int { lock.withLock { requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.requests += 1 }
        let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test func failedPriceFetchesAreThrottledAcrossCallsAndRestarts() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let cache = dir.appendingPathComponent("prices.json")
    // A legacy cache still supplies rates but must fetch tiers immediately, despite its fresh date.
    let old = #"{"fetchedAt":\#(Date().timeIntervalSinceReferenceDate),"prices":{"claude":{"m":{"input":2,"output":10}}}}"#
    try Data(old.utf8).write(to: cache)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FailedPricesProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let service = PricingService(cacheURL: cache, session: session)
    let initial = await service.current()
    #expect(initial.fetchedAt == nil)
    #expect(initial.price(provider: .claude, model: "m")?.input == 2)
    async let first = service.refreshIfNeeded()
    async let second = service.refreshIfNeeded()
    let tables = await [first, second]
    #expect(tables.allSatisfy { $0.price(provider: .claude, model: "m")?.input == 2 })
    #expect(FailedPricesProtocol.count == 1)
    let restarted = PricingService(cacheURL: cache, session: session)
    let retained = await restarted.refreshIfNeeded()
    #expect(retained.price(provider: .claude, model: "m")?.input == 2)
    #expect(retained.fetchedAt == nil)
    #expect(FailedPricesProtocol.count == 1)

    var expired = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: cache)) as? [String: Any])
    expired["lastAttempt"] = Date().addingTimeInterval(-25 * 3600).timeIntervalSinceReferenceDate
    try JSONSerialization.data(withJSONObject: expired).write(to: cache)
    let retry = PricingService(cacheURL: cache, session: session)
    _ = await retry.refreshIfNeeded()
    #expect(FailedPricesProtocol.count == 2)

    let cold = PricingService(cacheURL: dir.appendingPathComponent("empty.json"), session: session)
    _ = await cold.refreshIfNeeded()
    let coldRestart = PricingService(cacheURL: dir.appendingPathComponent("empty.json"), session: session)
    _ = await coldRestart.refreshIfNeeded()
    #expect(FailedPricesProtocol.count == 3)
}

@Test func invalidCachedPricesAreDroppedAndMadeStale() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let cache = dir.appendingPathComponent("prices.json")
    let now = Date().timeIntervalSinceReferenceDate
    let bad = [
        #"{"input":true,"output":10}"#,
        #"{"input":"2","output":10}"#,
        #"{"output":10}"#,
        "null",
        "7",
        #"{"input":-2,"output":10}"#,
        #"{"input":2,"output":10,"cacheRead":-1}"#,
        #"{"input":2,"output":10,"tiers":[{"size":200000,"price":{"input":-4,"output":20}}]}"#,
        #"{"input":2,"output":10,"tiers":[{"size":-1,"price":{"input":4,"output":20}}]}"#,
    ]
    for price in bad {
        let data = Data("{\"format\":5,\"fetchedAt\":\(now),\"lastAttempt\":\(now),\"prices\":{\"claude\":{\"bad\":\(price),\"good\":{\"input\":2,\"output\":10}}}}".utf8)
        try data.write(to: cache)
        let table = await PricingService(cacheURL: cache).current()
        #expect(table.price(provider: .claude, model: "bad") == nil)
        #expect(table.price(provider: .claude, model: "good")?.input == 2)
        #expect(table.fetchedAt == nil)
    }
    try Data("{\"format\":5,\"fetchedAt\":\(now),\"prices\":{}}".utf8).write(to: cache)
    let empty = await PricingService(cacheURL: cache).current()
    #expect(empty.fetchedAt == nil)
}

private final class StuckPricesProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

/// The dashboard draws with `current()`, so a download that never ends can't hold it up.
@Test func savedPricesAreThereWhileNewOnesDownload() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let cache = dir.appendingPathComponent("prices.json"), old = Date().addingTimeInterval(-25 * 3600).timeIntervalSinceReferenceDate
    try Data(#"{"format":5,"fetchedAt":\#(old),"lastAttempt":\#(old),"prices":{"claude":{"m":{"input":2,"output":10}}}}"#.utf8).write(to: cache)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StuckPricesProtocol.self]
    let session = URLSession(configuration: configuration)
    let service = PricingService(cacheURL: cache, session: session)
    #expect(await service.isDue())
    let download = Task { await service.refreshIfNeeded() }
    // Once it has started, nothing else asks again.
    while await service.isDue() { await Task.yield() }
    #expect(await service.current().price(provider: .claude, model: "m")?.input == 2)
    session.invalidateAndCancel()
    #expect(await download.value.price(provider: .claude, model: "m")?.input == 2)
}
