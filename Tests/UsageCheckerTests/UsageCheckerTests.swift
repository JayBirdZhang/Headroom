import Foundation
import Testing
@testable import UsageCore
@testable import UsageChecker

private func gmt(_ zone: String = "GMT") -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

private func usage(_ day: String, _ model: String, _ provider: ProviderID = .claude, input: Int64 = 1_000_000) -> DailyUsage {
    DailyUsage(day: day, provider: provider, model: model, tokens: TokenCounts(input: input))
}

private func stat(_ day: String, _ key: String, _ value: Int64) -> DailyStat {
    DailyStat(day: day, provider: .claude, model: "claude-opus-5-5", key: key, value: value)
}

private let prices = PriceTable(prices: [
    .claude: ["claude-opus-5-5": ModelPrice(input: 5, output: 25), "claude-sonnet-5-5": ModelPrice(input: 3, output: 15)],
    .antigravity: ["gemini-4-neon": ModelPrice(input: 2, output: 8)],
], fetchedAt: nil)

@Test func dashboardTotalsSplitsAndDaysAgree() {
    // 2026-12-11 is a Friday.
    let now = parseISODate("2026-12-11T18:00:00Z")!
    let data = DashboardLoader.build(
        usage: [
            usage("2026-12-11", "claude-opus-5-5"), usage("2026-12-11", "gemini-4-neon", .antigravity),
            usage("2026-12-05", "claude-sonnet-5-5"), usage("2026-12-06", "mystery-model"),
            usage("2026-12-04", "claude-opus-5-5"), usage("2026-12-12", "claude-opus-5-5"),
        ],
        stats: [
            stat("2026-12-11", StatKey.hourTokens(9), 40), stat("2026-12-06", StatKey.hourTokens(23), 7),
            stat("2026-12-11", StatKey.tool("Bash"), 3), stat("2026-12-10", StatKey.tool("Edit"), 2),
            stat("2026-12-10", StatKey.linesAdded, 12), stat("2026-12-10", StatKey.agentMillis, 90_000),
            stat("2026-12-04", StatKey.linesAdded, 500),
        ],
        prices: prices, range: .week, now: now, calendar: gmt())

    #expect(data.days.count == 7)
    #expect(data.totalCost == 10)  // The day before the range and tomorrow are left out.
    #expect(data.days.reduce(0) { $0 + $1.total } == data.totalCost)
    #expect(data.days.last?.cost == [.opus: 5, .neon: 2])
    #expect(data.shares.map(\.family) == [.opus, .sonnet, .neon])
    #expect(data.hasUnpriced)
    #expect(data.heat[4][9] == 40)  // Friday
    #expect(data.heat[6][23] == 7)  // Sunday
    #expect(data.toolCalls == 5)
    #expect(data.linesAdded == 12)
    #expect(data.agentSeconds == 90)
}

@Test func dashboardHasEveryDayAcrossAClockChange() {
    // Clocks change on 8 March 2026 in Los Angeles; in Santiago the change happens at midnight.
    for zone in ["America/Los_Angeles", "America/Santiago"] {
        let data = DashboardLoader.build(
            usage: [], stats: [], prices: prices, range: .month, now: parseISODate("2026-03-20T20:00:00Z")!, calendar: gmt(zone))
        #expect(Set(data.days.map { DayKey.string(for: $0.date, calendar: gmt(zone)) }).count == 30)
    }
}

@Test func modelNamesFindTheirColour() {
    #expect(ModelFamily(model: "claude-opus-5-5-high") == .opus)
    #expect(ModelFamily(model: "claude-fable-5-2") == .fable)
    #expect(ModelFamily(model: "gemini-4-neon") == .neon)
    #expect(ModelFamily(model: "gemini-4-carbon") == .otherGemini)
    #expect(ModelFamily(model: "gpt-x") == .unknown)
}

private func cache(_ provider: ProviderID = .claude, used: Double, elapsed: Double, sessionUsed: Double = 0, at now: Date) -> LimitCache {
    let week = 7 * 86400
    var cache = LimitCache()
    cache.snapshots[provider] = ProviderSnapshot(provider: provider, plan: nil, windows: [
        LimitWindow(id: "session", title: "", usedPercent: sessionUsed, resetsAt: now + 3600, durationSeconds: 5 * 3600),
        LimitWindow(id: "weekly", title: "", usedPercent: used, resetsAt: now + Double(week) * (1 - elapsed), durationSeconds: week),
    ], fetchedAt: now)
    return cache
}

@Test func gaugeWarnsOnlyWhenClearlyOverPace() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let under = cache(used: 30, elapsed: 0.5, at: now).gauges(now: now)[0]
    #expect(abs(try #require(under.pace) - 0.5) < 0.001)
    #expect(!under.isOverPace)
    // One point over an even pace is rounding, not a warning.
    #expect(!cache(used: 51, elapsed: 0.5, at: now).gauges(now: now)[0].isOverPace)
    let over = cache(used: 80, elapsed: 0.5, at: now).gauges(now: now)[0]
    #expect(abs(try #require(over.runsOutAt).timeIntervalSince(now) - 3.5 * 86400 / 4) < 1)
}

@Test func gaugeHidesANumberFromBeforeTheReset() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(cache(used: 80, elapsed: 0.9, at: now).gauges(now: now + 86400)[0].used == nil)
}

@Test func gaugeSaysWhenTheFiveHourLimitIsWhatStopsYou() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(cache(used: 10, elapsed: 0.5, sessionUsed: 100, at: now).gauges(now: now)[0].blockedUntil == now + 3600)
}

@Test func geminiStaysOffUntilConnected() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var cache = cache(.gemini, used: 10, elapsed: 0.5, at: now)
    #expect(cache.gauges(now: now)[1].problem == "Not connected")
    #expect(cache.gauges(now: now)[1].used == nil)
    cache.usesGemini = true
    #expect(cache.gauges(now: now)[1].used == 0.1)
}
