import Foundation
@testable import UsageCore
import Testing

@Test func numericModelSuffixIsNotADatedSnapshot() throws {
    let table = try PriceTable.parse(Data(#"{"anthropic":{"models":{"claude-sonnet-4":{"cost":{"input":3,"output":15}}}}}"#.utf8), fetchedAt: nil)
    #expect(table.price(provider: .claude, model: "claude-sonnet-4-20250514")?.input == 3)
    #expect(table.price(provider: .claude, model: "claude-sonnet-4-5") == nil)
    #expect(table.price(provider: .claude, model: "claude-sonnet-4-") == nil)
}

@Test func longContextBandsCannotExceedTotalTokens() {
    let tier = ModelPrice(input: 4, output: 20, cacheRead: 2, cacheWrite: 6)
    let price = ModelPrice(input: 2, output: 10, cacheRead: 1, cacheWrite: 3, tiers: [.init(size: 200_000, price: tier)])
    let total = TokenCounts(input: 1_000_000, output: 1_000_000, cacheWrite: 1_000_000, cacheRead: 1_000_000)
    let excessive = TokenCounts(input: 2_000_000, output: 2_000_000, cacheWrite: 2_000_000, cacheRead: 2_000_000)
    #expect(price.cost(total, long: [200_000: excessive]) == tier.cost(total))
    #expect(price.cost(total, long: [200_000: total, 400_000: total]) == tier.cost(total))
    #expect(price.cost(TokenCounts(), long: [200_000: excessive]) == 0)
}

@Test func malformedPriceFeedDoesNotClearCachedData() {
    #expect(throws: (any Error).self) { try PriceTable.parse(Data("{}".utf8), fetchedAt: nil) }
}

@Test func inOrderSortsAndLeavesEqualOnesAlone() {
    let pairs = (0..<200).map { (key: $0 * 37 % 10, place: $0) }
    #expect(pairs.inOrder { $0.key < $1.key }.map(\.place) == pairs.sorted { $0.key < $1.key }.map(\.place))
    #expect([Int]().inOrder(<).isEmpty)
    #expect(Set([3, 1, 2]).inOrder(>) == [3, 2, 1])
}
