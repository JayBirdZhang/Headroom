import Foundation
import Testing
@testable import UsageCore
@testable import Headroom

private func gmt(_ zone: String = "GMT") -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

private func usage(_ day: String, _ model: String, _ provider: ProviderID = .claude, input: Int64 = 1_000_000) -> DailyUsage {
    DailyUsage(day: day, provider: provider, model: model, tokens: TokenCounts(input: input))
}

private func stat(_ day: String, _ key: String, _ value: Int64, model: String = "claude-opus-5-5") -> DailyStat {
    DailyStat(day: day, provider: .claude, model: model, key: key, value: value)
}

private let prices = PriceTable(prices: [
    .claude: ["claude-opus-5-5": ModelPrice(input: 5, output: 25), "claude-sonnet-5-5": ModelPrice(input: 3, output: 15)],
    .antigravity: ["gemini-4-neon": ModelPrice(input: 2, output: 8)],
], fetchedAt: nil)

@Test func dashboardTotalsFiltersAndDaysAgree() {
    // 2026-12-11 is a Friday; 2026-12-07 (index 2) is Monday.
    let now = parseISODate("2026-12-11T18:00:00Z")!
    let data = DashboardLoader.build(
        usage: [
            usage("2026-12-11", "claude-opus-5-5"), usage("2026-12-11", "gemini-4-neon", .antigravity),
            usage("2026-12-05", "claude-sonnet-5-5"), usage("2026-12-06", "mystery-model"),
            usage("2026-12-04", "claude-opus-5-5"), usage("2026-12-12", "claude-opus-5-5"),
        ],
        stats: [
            stat("2026-12-11", StatKey.hourTokens(9), 40),
            stat("2026-12-06", StatKey.hourTokens(23), 7, model: "claude-sonnet-5-5"),
            stat("2026-12-11", StatKey.tool("Bash"), 3),
            stat("2026-12-10", StatKey.tool("Edit"), 2, model: "claude-sonnet-5-5"),
            stat("2026-12-10", StatKey.linesAdded, 12),
            stat("2026-12-10", StatKey.linesRemoved, 4, model: "claude-sonnet-5-5"),
            stat("2026-12-10", StatKey.agentMillis, 90_000),
            stat("2026-12-04", StatKey.linesAdded, 500),
            stat("2026-12-12", StatKey.linesRemoved, 99),
        ],
        prices: prices, range: .week, now: now, calendar: gmt())

    #expect(data.days.count == 7)
    #expect(data.days[2].weekday == 0)
    #expect(data.days.map(\.weekday) == [5, 6, 0, 1, 2, 3, 4])
    #expect(data.days.reduce(into: Activity()) { $0 += $1.total() } == data.total())

    let all = data.total()
    #expect(all.cost == 10)  // The day before the range and tomorrow are left out.
    #expect(all.tokens == 4_000_000)
    #expect(all.toolCalls == 5)
    #expect(all.linesAdded == 12)
    #expect(all.linesRemoved == 4)
    #expect(all.agentSeconds == 90)

    #expect(data.days[6].models[.opus]?.cost == 5)
    #expect(data.days[6].models[.neon]?.cost == 2)
    #expect(data.days[6].total().toolCalls == 3)
    #expect(data.days[6].total().hours[9] == 40)
    #expect(data.days[5].total().toolCalls == 2)
    #expect(data.days[5].total().linesAdded == 12)
    #expect(data.days[5].total().linesRemoved == 4)
    #expect(data.days[5].total().agentSeconds == 90)
    #expect(data.days[1].total().hours[23] == 7)

    let opus = data.total(.opus)
    #expect(opus.cost == 5)
    #expect(opus.tokens == 1_000_000)
    #expect(opus.toolCalls == 3)
    #expect(opus.linesAdded == 12)
    #expect(opus.linesRemoved == 0)
    #expect(opus.agentSeconds == 90)
    #expect(opus.hours[9] == 40)
    #expect(opus.hours[23] == 0)

    #expect(data.heat()[4][9] == 40)       // Friday
    #expect(data.heat()[6][23] == 7)       // Sunday
    #expect(data.heat(.opus)[4][9] == 40)
    #expect(data.heat(.opus)[6][23] == 0)
    #expect(data.families == [.opus, .sonnet, .neon, .other])
    #expect(data.hasUnpriced)

    let pricedOnly = DashboardLoader.build(
        usage: [usage("2026-12-11", "claude-opus-5-5")], stats: [], prices: prices, range: .week, now: now, calendar: gmt())
    #expect(!pricedOnly.hasUnpriced)
}

@Test func dashboardHasEveryDayAcrossAClockChange() {
    // Clocks change on 8 March 2026 in Los Angeles; in Santiago the change happens at midnight.
    for zone in ["America/Los_Angeles", "America/Santiago"] {
        let data = DashboardLoader.build(
            usage: [], stats: [], prices: prices, range: .month, now: parseISODate("2026-03-20T20:00:00Z")!, calendar: gmt(zone))
        #expect(Set(data.days.map { DayKey.string(for: $0.date, calendar: gmt(zone)) }).count == 30)
    }
}

@Test func partsWeightByCostAndDropTinyShares() {
    let weighted = DashboardLoader.parts(
        [usage("2026-12-11", "claude-opus-5-5"), usage("2026-12-11", "claude-sonnet-5-5")], prices: prices)
    #expect(weighted.map(\.family) == [.opus, .sonnet])
    #expect(abs(weighted[0].share - 5.0 / 8.0) < 1e-9)
    #expect(abs(weighted[1].share - 3.0 / 8.0) < 1e-9)
    #expect(abs(weighted.map(\.share).reduce(0, +) - 1) < 1e-9)

    let withTiny = DashboardLoader.parts([
        usage("2026-12-11", "claude-opus-5-5"),
        usage("2026-12-11", "claude-sonnet-5-5"),
        usage("2026-12-11", "gemini-4-neon", .antigravity, input: 50_000),  // $0.10 of $8.10 (< 2%)
    ], prices: prices)
    #expect(withTiny.map(\.family) == [.opus, .sonnet])
    #expect(abs(withTiny.map(\.share).reduce(0, +) - 8.0 / 8.1) < 1e-9)

    #expect(DashboardLoader.parts([usage("2026-12-11", "mystery-model")], prices: prices).isEmpty)
    #expect(DashboardLoader.parts([], prices: prices).isEmpty)
}

@Test func modelNamesFindTheirColour() {
    #expect(ModelFamily(model: "claude-opus-5-5-high") == .opus)
    #expect(ModelFamily(model: "claude-sonnet-5-5") == .sonnet)
    #expect(ModelFamily(model: "claude-fable-5-2") == .fable)
    #expect(ModelFamily(model: "gemini-4-neon") == .neon)
    #expect(ModelFamily(model: "gemini-4-carbon") == .carbon)
    #expect(ModelFamily(model: "gpt-x") == .other)
}

@Test func headlinePicksTheMostUrgentStory() {
    let now = parseISODate("2026-12-11T12:00:00Z")!
    let cal = gmt()

    #expect(Headline.make([], now: now, calendar: cal) == Headline(rest: "No limits chosen in Settings"))
    #expect(Headline.make([Gauge(id: "claude-weekly", name: "Claude")], now: now, calendar: cal) == Headline(rest: "Reading your limits"))
    #expect(
        Headline.make([Gauge(id: "claude-weekly", name: "Claude", problem: "Offline")], now: now, calendar: cal)
            == Headline(rest: "Couldn't read your limits"))
    #expect(
        Headline.make([Gauge(id: "claude-weekly", name: "Claude", used: 0.4, resetsAt: now + 3 * 86400)], now: now, calendar: cal)
            == Headline(rest: "Everything lasts until it resets"))

    let earlyDays = Gauge(id: "a", name: "Claude", used: 0.7, resetsAt: now + 4 * 3600 + 3 * 86400, runsOutAt: now + 4 * 3600)
    #expect(
        Headline.make([earlyDays], now: now, calendar: cal)
            == Headline(subject: "Claude", warning: "runs out today, 3 days early"))

    let earlyHours = Gauge(id: "a", name: "Claude", used: 0.8, resetsAt: now + 8 * 3600, runsOutAt: now + 2 * 3600)
    #expect(
        Headline.make([earlyHours], now: now, calendar: cal)
            == Headline(subject: "Claude", warning: "runs out today, 6 hours early"))

    // Under a day it's hours, and the weekday follows the calendar it was given, not the Mac's.
    let sunday = parseISODate("2026-12-13T01:00:00Z")!
    let earlyMost = Gauge(id: "a", name: "Claude", used: 0.8, resetsAt: sunday + 18 * 3600, runsOutAt: sunday)
    #expect(Headline.make([earlyMost], now: now, calendar: cal).warning.hasSuffix("18 hours early"))
    #expect(When.day(sunday, now: now, calendar: cal) == sunday.formatted(Date.FormatStyle(timeZone: cal.timeZone).weekday(.wide)))

    let earlyOneHour = Gauge(id: "a", name: "Claude", used: 0.9, resetsAt: now + 24 * 3600 + 30 * 60, runsOutAt: now + 24 * 3600)
    #expect(
        Headline.make([earlyOneHour], now: now, calendar: cal)
            == Headline(subject: "Claude", warning: "runs out tomorrow, 1 hour early"))

    let second = Gauge(id: "b", name: "Gemini", place: "Antigravity", used: 0.7, resetsAt: now + 4 * 86400, runsOutAt: now + 2 * 86400)
    #expect(
        Headline.make([second, earlyDays], now: now, calendar: cal)
            == Headline(subject: "Claude and Gemini in Antigravity", warning: "run out early"))

    let third = Gauge(id: "c", name: "Claude", place: "Antigravity", used: 0.7, resetsAt: now + 5 * 86400, runsOutAt: now + 3 * 86400)
    #expect(
        Headline.make([earlyDays, second, third], now: now, calendar: cal)
            == Headline(subject: "3 limits", warning: "run out early"))

    let usedUp = Gauge(id: "u", name: "Gemini", used: 1.0, resetsAt: now + 86400)
    #expect(
        Headline.make([earlyDays, usedUp], now: now, calendar: cal)
            == Headline(subject: "Gemini", warning: "is used up until tomorrow"))

    let blocked = Gauge(id: "p", name: "Claude", place: "Antigravity", used: 0.2, blockedUntil: now + 3600)
    let paused = Headline.make([earlyDays, usedUp, blocked], now: now, calendar: cal)
    #expect(paused.subject == "Claude in Antigravity")
    #expect(paused.warning.hasPrefix("is paused until "))
    #expect(paused.rest.isEmpty)
}

@Test func alertsFireOncePerWeekAndRespectGuards() throws {
    let resets = Date(timeIntervalSince1970: 1_800_000_000)
    var gauge = Gauge(id: "claude-weekly", name: "Claude", used: 0.5, resetsAt: resets, runsOutAt: resets - 86400)

    let first = Alerts.due([gauge], sent: [:])
    #expect(first.count == 1)
    let key = try #require(first.first?.1)
    #expect(Alerts.due([gauge], sent: [gauge.id: key]).isEmpty)

    // Small reset-time wobble does not fire a second alert in the same week.
    gauge.resetsAt = resets + 1
    #expect(Alerts.due([gauge], sent: [gauge.id: key]).isEmpty)
    gauge.resetsAt = resets - 1
    #expect(Alerts.due([gauge], sent: [gauge.id: key]).isEmpty)

    gauge.resetsAt = resets + 1800.5  // Across the half hour too.
    #expect(Alerts.due([gauge], sent: [gauge.id: resets + 1799.5]).isEmpty)

    // The following reset week fires again with a new key.
    gauge.resetsAt = resets + 7 * 86400
    let nextWeek = Alerts.due([gauge], sent: [gauge.id: key])
    #expect(nextWeek.count == 1 && nextWeek[0].1 != key)

    gauge.resetsAt = resets
    gauge.used = 0.24
    #expect(Alerts.due([gauge], sent: [:]).isEmpty)
    gauge.used = nil
    #expect(Alerts.due([gauge], sent: [:]).isEmpty)
    gauge.used = 0.25
    #expect(Alerts.due([gauge], sent: [:]).count == 1)
    #expect(Alerts.due([gauge], sent: [:], hidden: [gauge.id]).isEmpty)
}

@Test func barLevelsStackCleanlyAndCombineWithZero() {
    let values: [[ModelFamily: Double]] = [
        [:],
        [.neon: 0.01],
        [.opus: 1.4, .sonnet: 1.4, .fable: 1.4, .neon: 1.4, .carbon: 1.4],
        [.opus: 12.3, .sonnet: 4.7, .fable: 0.2, .neon: 8.1, .carbon: 2.9, .other: 0.8],
    ]
    let block = 2.0
    let byFamily = ModelFamily.allCases.map { Steps(values, family: $0, block: block) }

    for i in values.indices {
        var cursor = 0.0
        for levels in byFamily {
            let from = levels.values[i * 2], to = levels.values[i * 2 + 1]
            #expect(from == cursor)
            #expect(to >= from)
            cursor = to
        }
        let total = values[i].values.reduce(0, +)
        let expected = total > 0 ? max((total / block).rounded(), 1) : 0
        #expect(cursor == expected)
        if total > 0 { #expect(cursor >= 1) }
    }

    let opus = byFamily[0]
    #expect(opus + .zero == opus)
    #expect(.zero + opus == opus)
    #expect(opus - .zero == opus)
    #expect((.zero - opus).values == opus.values.map { -$0 })
    #expect((opus - opus).magnitudeSquared == 0)

    let shorter = Steps(Array(values.prefix(2)), family: .opus, block: block)
    #expect((opus + shorter).values.count == opus.values.count)
    #expect((shorter - opus).values.count == opus.values.count)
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
    #expect(under.runsOutAt == nil && !under.needsAttention)
    // One point over an even pace is rounding, not a warning.
    let borderline = cache(used: 51, elapsed: 0.5, at: now).gauges(now: now)[0]
    #expect(borderline.runsOutAt == nil && !borderline.needsAttention)
    let over = cache(used: 80, elapsed: 0.5, at: now).gauges(now: now)[0]
    #expect(abs(try #require(over.runsOutAt).timeIntervalSince(now) - 3.5 * 86400 / 4) < 1)
    #expect(over.needsAttention)
}

@Test func gaugeHidesANumberFromBeforeTheReset() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(cache(used: 80, elapsed: 0.9, at: now).gauges(now: now + 86400)[0].used == nil)
}

@Test func gaugeSaysWhenTheFiveHourLimitIsWhatStopsYou() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(cache(used: 10, elapsed: 0.5, sessionUsed: 100, at: now).gauges(now: now)[0].blockedUntil == now + 3600)
}

@Test func geminiStaysHiddenUntilEnabledAndIdsMatchSources() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var cache = cache(.gemini, used: 10, elapsed: 0.5, at: now)
    let withoutGemini = cache.gauges(now: now)
    #expect(!withoutGemini.contains { $0.id == "gemini-weekly" })
    #expect(withoutGemini.map(\.id) == LimitCache.sources.filter { $0.id != "gemini-weekly" }.map(\.id))

    cache.usesGemini = true
    let withGemini = cache.gauges(now: now)
    #expect(withGemini.map(\.id) == LimitCache.sources.map(\.id))
    #expect(withGemini.first { $0.id == "gemini-weekly" }?.used == 0.1)
}
