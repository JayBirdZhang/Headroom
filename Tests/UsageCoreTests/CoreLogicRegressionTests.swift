import Foundation
@testable import UsageCore
import Testing

@Test func numericModelSuffixIsNotADatedSnapshot() throws {
    let table = try PriceTable.parse(Data(#"{"anthropic":{"models":{"claude-sonnet-4":{"cost":{"input":3,"output":15}}}}}"#.utf8), fetchedAt: nil)
    #expect(table.price(provider: .claude, model: "claude-sonnet-4-20250514")?.input == 3)
    #expect(table.price(provider: .claude, model: "claude-sonnet-4-5") == nil)
    #expect(table.price(provider: .claude, model: "claude-sonnet-4-") == nil)
}

@Test func summariesExcludeFutureDaysAcrossDST() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12))!
    let days = ["2026-10-25", "2026-10-26", "2026-11-01", "2026-11-02"]
    let usage = days.map { DailyUsage(day: $0, provider: .claude, model: "m", tokens: TokenCounts(input: 10)) }
    let stats = days.map { DailyStat(day: $0, provider: .claude, model: "m", key: StatKey.prompts, value: 1) }
    let today = UsageSummary.build(rows: usage, range: .today, prices: .empty, now: now, calendar: calendar)
    #expect(today.totalTokens == 10)
    let week = UsageSummary.build(rows: usage, range: .week, prices: .empty, now: now, calendar: calendar)
    #expect(week.totalTokens == 20)
    let summary = StatsSummary.build(usage: usage, stats: stats, allDays: days, range: .week, prices: .empty, now: now, calendar: calendar)
    #expect(summary.tokens == 20)
    #expect(summary.prompts == 2)
    #expect(summary.activeDays == 2)
    #expect(summary.bars.count == 7)
    #expect(summary.bars.reduce(0) { $0 + $1.totalTokens } == summary.tokens)
    #expect(summary.longestStreak == 2)
    let future = StatsSummary.build(usage: Array(usage.suffix(1)), stats: [], allDays: ["2026-11-02"], range: .all, prices: .empty, now: now, calendar: calendar)
    #expect(future.firstDay == future.lastDay)
    #expect(future.tokens == 0)
    #expect(future.longestStreak == 0)
}

@Test func statsIncludeTodayAfterAMidnightDSTTransition() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Havana")!
    let now = calendar.date(from: DateComponents(year: 2026, month: 3, day: 14, hour: 12))!
    let usage = [DailyUsage(day: "2026-03-14", provider: .claude, model: "m", tokens: TokenCounts(input: 10))]
    let summary = StatsSummary.build(usage: usage, stats: [], allDays: ["2026-03-14"], range: .week, prices: .empty, now: now, calendar: calendar)
    #expect(summary.bars.count == 7)
    #expect(summary.bars.last?.start == "2026-03-14")
    #expect(summary.bars.reduce(0) { $0 + $1.totalTokens } == summary.tokens)
}

@Test func statsMarkPartialCostsWithoutDiscardingKnownPrices() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 15))!
    let prices = PriceTable(prices: [.claude: ["known": ModelPrice(input: 2, output: 10)]], fetchedAt: nil)
    let usage = [
        DailyUsage(day: "2026-10-15", provider: .claude, model: "known", tokens: TokenCounts(input: 1_000_000)),
        DailyUsage(day: "2026-10-15", provider: .claude, model: "unknown", tokens: TokenCounts(input: 1_000_000)),
        DailyUsage(day: "2026-10-14", provider: .claude, model: "known", tokens: TokenCounts(input: 1_000_000)),
    ]
    let summary = StatsSummary.build(usage: usage, stats: [], allDays: ["2026-10-14", "2026-10-15"], range: .week, prices: prices, now: now, calendar: calendar)
    #expect(summary.cost == 4)
    #expect(summary.hasUnpriced)
    #expect(summary.bars.last?.cost == 2)
    #expect(summary.bars.last?.hasUnpriced == true)
    #expect(summary.bars.dropLast().allSatisfy { !$0.hasUnpriced })
    let known = StatsSummary.build(usage: usage, stats: [], allDays: ["2026-10-14", "2026-10-15"], range: .week, model: "known", prices: prices, now: now, calendar: calendar)
    #expect(known.cost == 4)
    #expect(!known.hasUnpriced)
    let unknown = StatsSummary.build(usage: usage, stats: [], allDays: ["2026-10-14", "2026-10-15"], range: .week, model: "unknown", prices: prices, now: now, calendar: calendar)
    #expect(unknown.cost == nil)
    #expect(unknown.hasUnpriced)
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
