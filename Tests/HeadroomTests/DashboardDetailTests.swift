import Foundation
import Testing
@testable import Headroom
@testable import UsageCore

private func hourly(_ hour: Int, _ tokens: Double, cost: Double) -> Activity {
    var activity = Activity(cost: cost, tokens: tokens)
    activity.hours[hour] = tokens
    return activity
}

/// The list reads as a ranking, by whichever measure is shown, and models without a price go last by cost.
@Test func modelsAreRankedByUse() {
    let day = Date(timeIntervalSince1970: 1_800_000_000)
    let data = DashboardData(range: .week, days: [
        DashboardData.Day(date: day, weekday: 0, models: [
            .opus: Activity(cost: 10, tokens: 1_000),
            .sonnet: Activity(cost: 2, tokens: 5_000),
            .gpt: Activity(cost: 6, tokens: 3_000),
            .other: Activity(cost: 0, tokens: 9_000),
        ]),
    ])
    #expect(data.ranked(by: .cost).map(\.family) == [.opus, .gpt, .sonnet, .other])
    #expect(data.ranked(by: .tokens).map(\.family) == [.other, .sonnet, .gpt, .opus])
    #expect(Set(data.ranked(by: .cost).map(\.family)) == Set(data.familyTotals().map(\.family)))
}

/// One square's details add up over the same weekday only, split by model, with the busiest date.
@Test func aSquaresDetailsAddUp() throws {
    let monday = Date(timeIntervalSince1970: 1_800_000_000)
    let days = [
        DashboardData.Day(date: monday, weekday: 0, models: [.opus: hourly(14, 300, cost: 3), .sonnet: hourly(14, 100, cost: 1)]),
        DashboardData.Day(date: monday.addingTimeInterval(86_400), weekday: 1, models: [.opus: hourly(14, 999, cost: 9)]),
        DashboardData.Day(date: monday.addingTimeInterval(7 * 86_400), weekday: 0, models: [.sonnet: hourly(14, 700, cost: 7)]),
        DashboardData.Day(date: monday.addingTimeInterval(14 * 86_400), weekday: 0, models: [.opus: hourly(9, 50, cost: 1)]),
    ]
    let cell = HeatGrid.Cell(day: 0, hour: 14)
    let all = HeatGrid.Detail(days: days, cell: cell, only: nil)
    #expect(all.tokens == 1_100)
    #expect(abs(all.cost - 11) < 1e-9)
    #expect(all.parts == [.init(family: .sonnet, tokens: 800), .init(family: .opus, tokens: 300)])
    #expect(all.activeDays == 2 && all.sameDays == 3)
    #expect(all.busiest == monday.addingTimeInterval(7 * 86_400))

    let opus = HeatGrid.Detail(days: days, cell: cell, only: .opus)
    #expect(opus.tokens == 300 && opus.parts.map(\.family) == [.opus] && opus.activeDays == 1 && opus.busiest == monday)
}

@Test func grokAndPerLoginHistoryRollIntoRankingAndHeatGridDetail() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    let now = Date(timeIntervalSince1970: 1_800_000_000) // fixed reference day
    let day = DayKey.string(for: now, calendar: cal)
    let weekday = (cal.component(.weekday, from: now) + 5) % 7

    // Main login + second Grok login combined into DashboardLoader.build.
    let usage = [
        DailyUsage(day: day, provider: .grok, model: "grok-4", tokens: TokenCounts(input: 400, output: 100), reportedCost: 1.5),
        DailyUsage(day: day, provider: .grok, model: "grok-4", tokens: TokenCounts(input: 200, output: 50), reportedCost: 0.75),
        DailyUsage(day: day, provider: .claude, model: "claude-opus-5-5", tokens: TokenCounts(input: 1_000_000)),
    ]
    let stats = [
        DailyStat(day: day, provider: .grok, model: "grok-4", key: "\(StatKey.hourTokensPrefix)14", value: 500),
        DailyStat(day: day, provider: .grok, model: "grok-4", key: "\(StatKey.hourTokensPrefix)14", value: 250),
        DailyStat(day: day, provider: .claude, model: "claude-opus-5-5", key: "\(StatKey.hourTokensPrefix)14", value: 1_000_000),
    ]
    let prices = PriceTable(prices: [.claude: ["claude-opus-5-5": ModelPrice(input: 5, output: 25)]], fetchedAt: now)
    let data = DashboardLoader.build(usage: usage, stats: stats, prices: prices, range: .week, now: now, calendar: cal)

    #expect(abs(data.totalCost(.grok) - 2.25) < 1e-9)
    #expect(data.totalTokens(.grok) == 750)
    #expect(data.ranked(by: .cost).map(\.family) == [.opus, .grok])

    let detail = HeatGrid.Detail(days: data.days, cell: HeatGrid.Cell(day: weekday, hour: 14), only: nil)
    #expect(detail.tokens == 1_000_750)
    #expect(abs(detail.cost - 7.25) < 1e-9)
    #expect(detail.parts == [.init(family: .opus, tokens: 1_000_000), .init(family: .grok, tokens: 750)])
}
