import Foundation
@testable import UsageCore
import Testing

@Test func dailyUsageByModelIncludesEmptyDaysSortsTotalsByCostAndHandlesUnpriced() throws {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let now = cal.date(from: DateComponents(year: 2026, month: 10, day: 15, hour: 12))!

    let prices = try PriceTable.parse(Data(#"""
    {
      "anthropic": {
        "models": {
          "claude-sonnet-4-6": {"cost": {"input": 3, "output": 15}},
          "claude-opus-4-6": {"cost": {"input": 15, "output": 75}}
        }
      },
      "google": {
        "models": {
          "gemini-4-neon": {"cost": {"input": 2, "output": 10}}
        }
      }
    }
    """#.utf8), fetchedAt: nil)

    let rows = [
        // Outside the 5-day window (2026-10-11..2026-10-15): ignored.
        DailyUsage(day: "2026-10-10", provider: .claude, model: "claude-opus-4-6", tokens: TokenCounts(input: 1_000_000)),
        DailyUsage(day: "2026-10-16", provider: .claude, model: "claude-opus-4-6", tokens: TokenCounts(input: 1_000_000)),
        // Day 1 (Oct 11): Sonnet ($3) + Gemini ($4)
        DailyUsage(day: "2026-10-11", provider: .claude, model: "claude-sonnet-4-6", tokens: TokenCounts(input: 1_000_000)),
        DailyUsage(day: "2026-10-11", provider: .antigravity, model: "gemini-4-neon", tokens: TokenCounts(input: 2_000_000)),
        // Day 2 (Oct 12): empty
        // Day 3 (Oct 13): Opus via Antigravity ($15, priced from anthropic table) + unpriced model
        DailyUsage(day: "2026-10-13", provider: .antigravity, model: "claude-opus-4-6", tokens: TokenCounts(input: 1_000_000)),
        DailyUsage(day: "2026-10-13", provider: .antigravity, model: "gemini-3.8-flash-n", tokens: TokenCounts(input: 5_000_000)),
        // Day 4 (Oct 14): empty
        // Day 5 (Oct 15): Sonnet again ($6) -> total Sonnet $9
        DailyUsage(day: "2026-10-15", provider: .claude, model: "claude-sonnet-4-6", tokens: TokenCounts(input: 2_000_000)),
    ]

    let result = dailyUsageByModel(rows, prices: prices, days: 5, now: now, calendar: cal)

    #expect(result.days.map(\.day) == ["2026-10-11", "2026-10-12", "2026-10-13", "2026-10-14", "2026-10-15"])
    #expect(result.days[1].models.isEmpty)
    #expect(result.days[3].models.isEmpty)

    // Oct 11 has Gemini ($4) before Sonnet ($3).
    #expect(result.days[0].models.map(\.id) == ["antigravity:gemini-4-neon", "claude:claude-sonnet-4-6"])
    #expect(result.days[0].totalCost == 7)
    #expect(!result.days[0].hasUnpriced)

    // Oct 13 has priced Opus ($15) before unpriced model (nil).
    #expect(result.days[2].models.map(\.id) == ["antigravity:claude-opus-4-6", "antigravity:gemini-3.8-flash-n"])
    #expect(result.days[2].models[0].cost == 15)
    #expect(result.days[2].models[1].cost == nil)
    #expect(result.days[2].models[1].hasUnpriced)
    #expect(result.days[2].hasUnpriced)
    #expect(result.days[2].totalCost == 15)

    // Totals sorted by cost descending: Opus ($15), Sonnet ($9), Gemini ($4), unpriced (nil).
    #expect(result.totals.map(\.id) == [
        "antigravity:claude-opus-4-6",
        "claude:claude-sonnet-4-6",
        "antigravity:gemini-4-neon",
        "antigravity:gemini-3.8-flash-n",
    ])
    #expect(result.totals.map(\.cost) == [15, 9, 4, nil])
    #expect(result.totals.map(\.tokens) == [1_000_000, 3_000_000, 2_000_000, 5_000_000])
    #expect(result.totalTokens == 11_000_000)
    #expect(result.totalCost == 28)
    #expect(result.hasUnpriced)
}

@Test func dailyUsageByModelSeparatesSameModelAcrossProvidersAndHandlesOnlyUnpriced() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let now = cal.date(from: DateComponents(year: 2026, month: 10, day: 15, hour: 12))!

    let rows = [
        DailyUsage(day: "2026-10-15", provider: .claude, model: "mystery", tokens: TokenCounts(input: 100)),
        DailyUsage(day: "2026-10-15", provider: .antigravity, model: "mystery", tokens: TokenCounts(input: 300)),
    ]
    let result = dailyUsageByModel(rows, prices: .empty, days: 1, now: now, calendar: cal)
    #expect(result.days.count == 1)
    #expect(result.totals.map(\.id) == ["antigravity:mystery", "claude:mystery"])
    #expect(result.totalTokens == 400)
    #expect(result.totalCost == nil)
    #expect(result.hasUnpriced)
}
