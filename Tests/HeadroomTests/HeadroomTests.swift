import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import UsageCore
@testable import Headroom

private typealias Gauge = Headroom.Gauge

private func gmt(_ zone: String = "GMT") -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

private func usage(_ day: String, _ model: String, _ provider: ProviderID = .claude, input: Int64 = 1_000_000) -> DailyUsage {
    DailyUsage(day: day, provider: provider, model: model, tokens: TokenCounts(input: input))
}

private func stat(_ day: String, _ key: String, _ value: Int64, model: String = "claude-opus-5-5", provider: ProviderID = .claude) -> DailyStat {
    DailyStat(day: day, provider: provider, model: model, key: key, value: value)
}

private let prices = PriceTable(prices: [
    .claude: ["claude-opus-5-5": ModelPrice(input: 5, output: 25), "claude-sonnet-5-5": ModelPrice(input: 3, output: 15)],
    .antigravity: [
        "gemini-4-neon": ModelPrice(input: 2, output: 8),
        "gemini-4-carbon": ModelPrice(input: 1, output: 4),
        "claude-opus-5-5": ModelPrice(input: 5, output: 25),
    ],
], fetchedAt: nil)

private func makeGauge(
    id: String = "claude",
    name: String = "Claude",
    fiveHour: Limit? = nil,
    week: Limit? = nil,
    others: [Limit] = [],
    problem: ReadingProblem? = nil,
    fetchedAt: Date? = nil
) -> Gauge {
    Gauge(
        id: id,
        name: name,
        fiveHour: fiveHour ?? Limit(id: "\(id).session", name: name, window: .fiveHour),
        week: week ?? Limit(id: "\(id).weekly", name: name, window: .week),
        others: others,
        problem: problem,
        fetchedAt: fetchedAt)
}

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
            stat("2026-12-11", StatKey.hourTokens(14), 60),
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
    #expect(data.days[6].total().hours[14] == 60)
    #expect(data.days[5].total().toolCalls == 2)
    #expect(data.days[5].total().linesAdded == 12)
    #expect(data.days[5].total().linesRemoved == 4)
    #expect(data.days[5].total().agentSeconds == 90)
    // The other model that day has no hours of its own, so it follows the one that does.
    #expect(data.days[1].total().hours[23] == 1_000_007)
    #expect(data.days[1].models[.sonnet]?.hours[23] == 7)

    // Estimated hourly cost splits daily cost by hour tokens, and is 0 without hourly data or out of range.
    let opusToday = data.days[6].models[.opus]!
    #expect(abs(opusToday.cost(atHour: 9) - 2.0) < 1e-9)
    #expect(abs(opusToday.cost(atHour: 14) - 3.0) < 1e-9)
    #expect(opusToday.cost(atHour: 10) == 0)
    #expect(opusToday.cost(atHour: -1) == 0)
    #expect(opusToday.cost(atHour: 24) == 0)
    #expect(abs((0..<24).reduce(0) { $0 + opusToday.cost(atHour: $1) } - opusToday.cost) < 1e-9)
    #expect(data.days[6].models[.neon]!.cost(atHour: 9) == 0)  // Cost without hourly tokens -> 0.

    let opus = data.total(.opus)
    #expect(opus.cost == 5)
    #expect(opus.tokens == 1_000_000)
    #expect(opus.toolCalls == 3)
    #expect(opus.linesAdded == 12)
    #expect(opus.linesRemoved == 0)
    #expect(opus.agentSeconds == 90)
    #expect(opus.hours[9] == 40)
    #expect(opus.hours[14] == 60)
    #expect(opus.hours[23] == 0)

    #expect(data.heat()[4][9] == 40)       // Friday
    #expect(data.heat()[4][14] == 60)
    #expect(data.heat()[6][23] == 1_000_007)  // Sunday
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

@MainActor @Test func theWeekTakesItsSuppliersColor() {
    let palette = Preferences.shared.palette
    #expect(Snapshot.sampleGauges(Date()).map(\.accent) == [palette.hex(.opus), palette.hex(.neon), palette.hex(.neon)])
    #expect(makeGauge(id: "cursor", name: "Cursor").accent == palette.hex(.sonnet))
    #expect(makeGauge(id: "copilot", name: "Copilot").accent == palette.hex(.carbon))
    #expect(makeGauge(id: "grok", name: "Grok").accent == palette.hex(.grok))
    #expect(makeGauge(id: "codex", name: "Codex").accent == palette.hex(.gpt))
}

@Test func modelNamesFindTheirColour() {
    #expect(ModelFamily(model: "claude-opus-5-5-high") == .opus)
    #expect(ModelFamily(model: "claude-sonnet-5-5") == .sonnet)
    #expect(ModelFamily(model: "claude-fable-5-2") == .fable)
    #expect(ModelFamily(model: "gemini-4-neon") == .neon)
    #expect(ModelFamily(model: "gemini-4-carbon") == .carbon)
    #expect(ModelFamily(model: "gpt-5.3-codex") == .gpt)
    #expect(ModelFamily(model: "gpt-5.4") == .gpt)
    #expect(ModelFamily(model: "gpt-6.2-astra") == .astra)
    #expect(ModelFamily(model: "GPT-6.2-Sol") == .sol)
    #expect(ModelFamily(model: "gpt-6.1-terra") == .terra)
    #expect(ModelFamily(model: "gpt-6-luna") == .luna)
    #expect(ModelFamily(model: "gpt-console") == .gpt)
    #expect(ModelFamily(model: "claude-haiku-5-5") == .haiku)
    #expect(ModelFamily(model: "gemini-helium") == .helium)
    #expect(ModelFamily(model: "gemini-4-argon") == .argon)
    #expect(ModelFamily(model: "gemini-4-hydrogen") == .hydrogen)
    #expect(ModelFamily(model: "gemini-3.8-flash") == .flash)
    #expect(ModelFamily(model: "codex-mini-latest") == .gpt)
    #expect(ModelFamily(model: "o3") == .gpt)
    #expect(ModelFamily(model: "o4-mini") == .gpt)
    #expect(ModelFamily(model: "grok-4.7-build-fast") == .grok)
    #expect(ModelFamily(model: "mystery-model") == .other)
}

@Test func headlineSpeaksUpOnlyWhenSomethingIsPressing() {
    let now = parseISODate("2026-12-11T12:00:00Z")!, cal = gmt()
    func limit(_ name: String, _ window: Limit.Window, _ used: Double, resets: Double, out: Double? = nil) -> Limit {
        Limit(id: name, name: name, window: window, used: used, resetsAt: now + resets * 3600, runsOutAt: out.map { now + $0 * 3600 })
    }
    func headline(_ gauges: Gauge...) -> Headline { Headline.make(gauges, now: now) }

    // Nothing to say while things are loading, unreadable or fine. Each gauge says that much itself.
    #expect(headline() == Headline(rest: "Choose what to show in Settings"))
    #expect(headline(makeGauge()).isEmpty)
    #expect(headline(makeGauge(problem: ReadingProblem(.offline))).isEmpty)
    #expect(headline(makeGauge(fiveHour: limit("Claude", .fiveHour, 0.4, resets: 3)), makeGauge(id: "gemini", name: "Gemini", problem: ReadingProblem(.signedOut))).isEmpty)

    // Claude inside Antigravity never takes the sentence.
    let claudeInside = makeGauge(id: "antigravity", name: "Antigravity", others: [
        limit("Claude in Antigravity", .week, 0.8, resets: 72, out: 1), limit("Claude in Antigravity", .fiveHour, 1, resets: 1),
    ])
    #expect(headline(claudeInside).isEmpty)

    // Whatever runs out first.
    let week = makeGauge(week: limit("Claude", .week, 0.7, resets: 76, out: 4))
    let later = makeGauge(id: "gemini", name: "Gemini", week: limit("Gemini", .week, 0.7, resets: 100, out: 50))
    #expect(headline(later, week, claudeInside) == Headline(subject: "Claude's week", warning: "runs out in 4 hr, 3 days early"))

    // A week that's used up beats any forecast.
    let usedUp = makeGauge(id: "gemini", name: "Gemini", week: limit("Gemini", .week, 1, resets: 24))
    #expect(headline(week, usedUp) == Headline(subject: "Gemini's week", warning: "is used up, back in 1 day"))

    // The five hours are in view, and say so under their own gauge.
    let paused = makeGauge(fiveHour: limit("Claude", .fiveHour, 1, resets: 0.7))
    let soon = makeGauge(id: "gemini", name: "Gemini", fiveHour: limit("Gemini", .fiveHour, 0.7, resets: 3, out: 2))
    #expect(headline(paused, soon).isEmpty)
    #expect(paused.status(week: false, now: now) == "Back in 42 min" && soon.status(week: false, now: now) == "Resets in 3 hr")
    #expect(soon.warns(week: false))

    // Alerts still name days and hours, in the calendar's own time zone.
    let sunday = parseISODate("2026-12-13T01:00:00Z")!
    #expect(When.day(sunday, now: now, calendar: cal) == sunday.formatted(Date.FormatStyle(calendar: cal, timeZone: cal.timeZone).weekday(.wide)))
    let nextMonth = parseISODate("2027-01-01T12:00:00Z")!
    let expectedMonthDay = nextMonth.formatted(Date.FormatStyle(calendar: cal, timeZone: cal.timeZone).month(.abbreviated).day())
    #expect(When.day(nextMonth, now: now, calendar: cal) == "on \(expectedMonthDay)")
    #expect(When.reset(sunday, now: now, calendar: cal) == When.hour(sunday, day: true, calendar: cal))
    #expect(When.reset(nextMonth, now: now, calendar: cal) == "on \(expectedMonthDay)")
    let half = parseISODate("2026-12-11T14:35:00Z")!
    #expect(When.hour(half, day: false, calendar: gmt("Asia/Kolkata")) != When.hour(half, day: false, calendar: cal))
}

@Test func timeLeftReadsAtAGlance() {
    let now = Date(timeIntervalSince1970: 0)
    func left(_ minutes: Double) -> String { When.left(until: now + minutes * 60, now: now) }
    #expect([-5, 0, 0.4, 45, 59.6].map(left) == ["1 min", "1 min", "1 min", "45 min", "1 hr"])
    #expect([60, 130, 1439.4].map(left) == ["1 hr", "2 hr 10 min", "23 hr 59 min"])
    #expect([1440, 1690, 2879].map(left) == ["1 day", "1 day 4 hr", "2 days"])
    #expect([2880, 7140].map(left) == ["2 days", "5 days"])
    #expect(When.length(55 * 60) == "1 hr" && When.length(23.5 * 3600) == "1 day" && When.length(60) == "10 min")

    func status(_ used: Double, resets: Double?, out: Double? = nil) -> String {
        makeGauge(fiveHour: Limit(id: "c", name: "Claude", window: .fiveHour, used: used, resetsAt: resets.map { now + $0 * 60 }, runsOutAt: out.map { now + $0 * 60 }))
            .status(week: false, now: now)
    }
    #expect(status(0.4, resets: 60) == "Resets in 1 hr")
    // When it's back, even if it won't last.
    let week = Limit(id: "w", name: "Claude", window: .week, used: 0.8, resetsAt: now + 3 * 86400, runsOutAt: now + 86400)
    #expect(makeGauge(week: week).status(week: true, now: now) == "Resets in 3 days")
    #expect(status(0.8, resets: 180, out: 70) == "Resets in 3 hr")
    #expect(status(1, resets: 25) == "Back in 25 min")
    #expect(status(0, resets: nil) == "Not started")
}

@Test func alertsFireOncePerWeekAndRespectGuards() throws {
    let cal = gmt()
    let now = parseISODate("2026-12-11T12:00:00Z")!
    let resets = parseISODate("2026-12-14T15:00:00Z")!
    var claude = makeGauge(
        id: "claude", name: "Claude",
        fiveHour: Limit(id: "claude.session", name: "Claude", window: .fiveHour, used: 0.85, resetsAt: now + 3600, runsOutAt: now + 1800),
        week: Limit(id: "claude.weekly", name: "Claude", window: .week, used: 0.5, resetsAt: resets, runsOutAt: resets - 86400))

    // Only the weekly limit fires; the five-hour limit never triggers an alert.
    let first = Alerts.due([claude], sent: [:])
    #expect(first.map(\.0.id) == ["claude.weekly"])
    let key = try #require(first.first?.1)
    #expect(Alerts.due([claude], sent: ["claude.weekly": key]).isEmpty)

    // Small reset-time wobble does not fire a second alert in the same week.
    claude.week.resetsAt = resets + 1
    #expect(Alerts.due([claude], sent: ["claude.weekly": key]).isEmpty)
    claude.week.resetsAt = resets - 1
    #expect(Alerts.due([claude], sent: ["claude.weekly": key]).isEmpty)
    claude.week.resetsAt = resets + 1800.5  // Across the half hour too.
    #expect(Alerts.due([claude], sent: ["claude.weekly": resets + 1799.5]).isEmpty)

    // The following reset week fires again with a new key.
    claude.week.resetsAt = resets + 7 * 86400
    let nextWeek = Alerts.due([claude], sent: ["claude.weekly": key])
    #expect(nextWeek.count == 1 && nextWeek[0].1 != key)

    // Minimum-used, hidden-gauge, and problem guards.
    claude.week.resetsAt = resets
    claude.week.used = 0.24
    #expect(Alerts.due([claude], sent: [:]).isEmpty)
    claude.week.used = nil
    #expect(Alerts.due([claude], sent: [:]).isEmpty)
    claude.week.used = 0.25
    #expect(Alerts.due([claude], sent: [:]).count == 1)
    #expect(Alerts.due([claude], sent: [:], hidden: ["claude"]).isEmpty)
    var errored = claude
    errored.problem = ReadingProblem(.offline)
    #expect(Alerts.due([errored], sent: [:]).isEmpty)

    // Antigravity's separate Claude weekly allowance alerts under its own id, and respects hiding Antigravity.
    let agy = makeGauge(
        id: "antigravity", name: "Antigravity",
        others: [
            Limit(id: "antigravity.third-party-weekly", name: "Claude in Antigravity", window: .week, used: 0.6, resetsAt: resets, runsOutAt: now + 86400),
            Limit(id: "antigravity.third-party-session", name: "Claude in Antigravity", window: .fiveHour, used: 0.9, resetsAt: now + 3600, runsOutAt: now + 600),
        ])
    let agyDue = Alerts.due([agy], sent: [:])
    #expect(agyDue.map(\.0.id) == ["antigravity.third-party-weekly"])
    #expect(Alerts.due([agy], sent: [:], hidden: ["antigravity"]).isEmpty)
    let text = Alerts.text(for: agyDue[0].0, now: now, calendar: cal)
    #expect(text.title == "Claude in Antigravity runs out tomorrow")
    #expect(text.body == "60% of the weekly limit is used. It resets \(When.hour(resets, calendar: cal)).")
}

@Test func barLevelsStackCleanlyAndCombineWithZero() {
    let values: [[ModelFamily: Double]] = [
        [:],
        [.neon: 0.01],
        [.opus: 1.4, .sonnet: 1.4, .fable: 1.4, .neon: 1.4, .carbon: 1.4],
        [.opus: 12.3, .sonnet: 4.7, .fable: 0.2, .neon: 8.1, .carbon: 2.9, .other: 0.8],
    ]
    let block = 2.0
    let ends = Steps(stacking: values, block: block), parts = ModelFamily.allCases.count

    for i in values.indices {
        let bar = ends.values[i * parts..<(i + 1) * parts]
        #expect(Array(bar) == bar.sorted() && bar.allSatisfy { $0 == $0.rounded() })
        let total = values[i].values.reduce(0, +)
        #expect(bar.last == (total > 0 ? max((total / block).rounded(), 1) : 0))
    }

    #expect(ends + .zero == ends)
    #expect(.zero + ends == ends)
    #expect(ends - .zero == ends)
    #expect((.zero - ends).values == ends.values.map { -$0 })
    #expect((ends - ends).magnitudeSquared == 0)

    let shorter = Steps(stacking: Array(values.prefix(2)), block: block)
    #expect((ends + shorter).values.count == ends.values.count)
    #expect((shorter - ends).values.count == ends.values.count)
}

@Test func modelsWithoutHoursFollowTheirProvidersDay() {
    // Fable was only an advisor: tokens, but no hours. Opus worked at 10 and 20.
    let rows = [usage("2026-12-11", "claude-opus-5-5"), usage("2026-12-11", "claude-fable-5-2")]
    let stats = [
        stat("2026-12-11", StatKey.hourTokens(10), 300, model: "claude-opus-5-5"),
        stat("2026-12-11", StatKey.hourTokens(20), 100, model: "claude-opus-5-5"),
    ]
    let fable = withEveryHour(stats, usage: rows).filter { $0.model == "claude-fable-5-2" }
    let tokens = Double(rows[1].tokens.total)
    #expect(fable.count == 2 && fable.map { Double($0.value) }.reduce(0, +) == tokens)
    #expect(fable.first { $0.key == StatKey.hourTokens(10) }.map { Double($0.value) } == tokens * 0.75)
}

@MainActor
@Test func pointingFindsTheGaugeUnderThePointer() {
    let middle: CGFloat = 120, wide = GlanceView.width
    #expect(GlanceView.gauge(at: CGPoint(x: 80, y: middle), count: 3) == 0)
    #expect(GlanceView.gauge(at: CGPoint(x: wide / 2, y: middle), count: 3) == 1)
    #expect(GlanceView.gauge(at: CGPoint(x: wide - GlanceView.padding - 1, y: middle), count: 3) == 2)
    // Not over the sentence, the buttons, the margins or an empty panel.
    for point in [CGPoint(x: 80, y: GlanceView.sentenceHeight - 16), CGPoint(x: 80, y: GlanceView.plainHeight + 10), CGPoint(x: 5, y: middle), CGPoint(x: wide - 5, y: middle)] {
        #expect(GlanceView.gauge(at: point, count: 3) == nil)
    }
    #expect(GlanceView.gauge(at: CGPoint(x: 80, y: middle), count: 0) == nil)

    // The panel has a curve at each side.
    #expect(GlanceShell.gauge(atPanel: CGPoint(x: GlanceView.padding + GlanceShell.flare - 1, y: middle), count: 3) == nil)
    #expect(GlanceShell.gauge(atPanel: CGPoint(x: GlanceView.padding + GlanceShell.flare, y: middle), count: 3) == 0)
}

@MainActor
@Test func clicksInTheGlanceGoWhereTheyLook() {
    let notch: CGFloat = 32
    // From the top right corner.
    func target(_ x: CGFloat, _ y: CGFloat, notch: CGFloat = notch) -> GlanceHover { GlanceView.target(at: CGPoint(x: x, y: y), notchHeight: notch) }
    func middle(_ range: ClosedRange<CGFloat>) -> CGFloat { (range.lowerBound + range.upperBound) / 2 }
    let gear = middle(GlanceView.gear), power = middle(GlanceView.power)
    #expect(target(gear, 16) == .settings && target(power, 16) == .quit)
    // The top of the screen counts, and so does a bar that's taller than a missing notch.
    #expect(target(gear, 0) == .settings && target(power, 0) == .quit && target(gear, 25, notch: 6) == .settings)
    // Between the two, a near miss never quits.
    #expect(target((GlanceView.gear.lowerBound + GlanceView.power.upperBound) / 2, 16) == .settings)
    #expect(target(middle(GlanceView.dashboard), 16) == .dashboard && target(middle(GlanceView.dashboard), 0) == .dashboard)
    // No button lights up anywhere else.
    for (x, y) in [(200.0, 16.0), (power, 40), (gear, 120), (2, 16), (350, 60)] { #expect(target(x, y) == .none) }
}

@MainActor
@Test func chartScaleUsesRoundAmountsAndWholeSegments() {
    #expect(Scale(peak: 0).lines.isEmpty)
    #expect(Scale(peak: 107).lines == [30, 60, 90, 120])
    #expect(Scale(peak: 100).lines == [25, 50, 75, 100])
    for peak in [0.013, 0.55, 3, 7.2, 41, 99.99, 1234, 8.7e8] {
        let scale = Scale(peak: peak)
        #expect(scale.top >= peak * 0.999 && (1...4).contains(scale.lines.count))
        #expect(scale.top < peak * 1.6)
        // Every line falls between two segments.
        #expect(Int(scale.rows) % scale.lines.count == 0)
    }
    #expect(BarChart.axis(0.4, measure: .cost) == "$0.40" && BarChart.axis(50, measure: .cost) == "$50")
    #expect(BarChart.axis(2.5e6, measure: .tokens) == "2.5M" && BarChart.axis(1500, measure: .tokens) == "1.5K")
}

private func cache(
    _ provider: ProviderID = .claude,
    weekUsed: Double = 30, weekElapsed: Double = 0.5,
    sessionUsed: Double = 0, sessionElapsed: Double = 0.5,
    extra: [LimitWindow] = [],
    at now: Date
) -> LimitCache {
    let five = 5 * 3600
    let week = 7 * 86400
    var cache = LimitCache()
    cache.snapshots[provider] = ProviderSnapshot(provider: provider, plan: nil, windows: [
        LimitWindow(id: "session", title: "", usedPercent: sessionUsed, resetsAt: now + Double(five) * (1 - sessionElapsed), durationSeconds: five),
        LimitWindow(id: "weekly", title: "", usedPercent: weekUsed, resetsAt: now + Double(week) * (1 - weekElapsed), durationSeconds: week),
    ] + extra, fetchedAt: now)
    return cache
}

@Test func limitCacheEnforcesPaceThresholdsResetsAndSources() throws {
    let now = parseISODate("2026-12-11T12:00:00Z")!

    // Weekly pace: under pace, within onPaceMargin (<= 3 pts), and clearly over pace.
    let under = cache(weekUsed: 30, weekElapsed: 0.5, at: now).gauges(now: now)[0].week
    #expect(abs(try #require(under.pace) - 0.5) < 0.001)
    #expect(under.runsOutAt == nil && !under.needsAttention)
    let weekAtMargin = cache(weekUsed: 50 + LimitWindow.onPaceMargin, weekElapsed: 0.5, at: now).gauges(now: now)[0].week
    #expect(weekAtMargin.runsOutAt == nil && !weekAtMargin.needsAttention)
    let weekOver = cache(weekUsed: 80, weekElapsed: 0.5, at: now).gauges(now: now)[0].week
    #expect(abs(try #require(weekOver.runsOutAt).timeIntervalSince(now) - 3.5 * 86400 / 4) < 1)
    #expect(weekOver.needsAttention)
    // Weekly can warn below 25% used when clearly over pace.
    let weekEarlyLow = cache(weekUsed: 20, weekElapsed: 0.1, at: now).gauges(now: now)[0].week
    #expect(weekEarlyLow.runsOutAt != nil && weekEarlyLow.needsAttention)

    // Five-hour pace: never warns below 25% used, never warns within onPaceMargin, warns past both.
    let fiveBelowMin = cache(sessionUsed: 24, sessionElapsed: 0.1, at: now).gauges(now: now)[0].fiveHour
    #expect(fiveBelowMin.runsOutAt == nil && !fiveBelowMin.needsAttention)
    let fiveAtMin = cache(sessionUsed: 25, sessionElapsed: 0.1, at: now).gauges(now: now)[0].fiveHour
    #expect(fiveAtMin.runsOutAt != nil && fiveAtMin.needsAttention)
    let fiveAtMargin = cache(sessionUsed: 50 + LimitWindow.onPaceMargin, sessionElapsed: 0.5, at: now).gauges(now: now)[0].fiveHour
    #expect(fiveAtMargin.runsOutAt == nil && !fiveAtMargin.needsAttention)
    let fivePastMargin = cache(sessionUsed: 54, sessionElapsed: 0.5, at: now).gauges(now: now)[0].fiveHour
    #expect(fivePastMargin.runsOutAt != nil && fivePastMargin.needsAttention)
    let fiveUsedUp = cache(sessionUsed: 100, sessionElapsed: 0.8, at: now).gauges(now: now)[0].fiveHour
    #expect(fiveUsedUp.isUsedUp && fiveUsedUp.resetsAt == now + 3600)

    // Ended windows: five-hour resets to 0 used with no reset time ; week shows nothing.
    let expired = cache(weekUsed: 80, weekElapsed: 0.9, sessionUsed: 75, sessionElapsed: 0.8, at: now)
    let afterFiveHours = expired.gauges(now: now + 3600)[0]
    #expect(afterFiveHours.fiveHour.used == 0 && afterFiveHours.fiveHour.resetsAt == nil && afterFiveHours.fiveHour.pace == nil)
    #expect(afterFiveHours.week.used == 0.8)  // Week hasn't ended yet.
    let afterWeek = expired.gauges(now: now + 86400)[0]
    #expect(afterWeek.week.used == nil && afterWeek.week.resetsAt == nil && afterWeek.week.pace == nil)

    // Antigravity carries Claude's separate allowance named "Claude in Antigravity".
    let agyCache = cache(
        .antigravity, weekUsed: 10, sessionUsed: 20,
        extra: [
            LimitWindow(id: "third-party-weekly", title: "", usedPercent: 45, resetsAt: now + 3 * 86400, durationSeconds: 7 * 86400, isModelSpecific: true),
            LimitWindow(id: "third-party-session", title: "", usedPercent: 100, resetsAt: now + 1800, durationSeconds: 5 * 3600, isModelSpecific: true),
        ],
        at: now)
    let agy = try #require(agyCache.gauges(now: now).first { $0.id == "antigravity" })
    #expect(agy.others.map(\.name) == ["Claude in Antigravity", "Claude in Antigravity"])
    #expect(agy.others.map(\.window) == [.week, .fiveHour])
    #expect(agy.others[0].used == 0.45 && agy.others[1].isUsedUp)

    // Gemini stays hidden until enabled; only found/known providers appear; recent reading hides problem.
    var geminiCache = cache(.gemini, weekUsed: 10, sessionUsed: 15, at: now)
    geminiCache.problems[.gemini] = ReadingProblem(.offline, detail: "notConnectedToInternet")
    let withoutGemini = geminiCache.gauges(now: now)
    #expect(withoutGemini.isEmpty)

    geminiCache.usesGemini = true
    let withGemini = geminiCache.gauges(now: now)
    #expect(withGemini.map(\.id) == ["gemini"])
    let gemini = try #require(withGemini.first { $0.id == "gemini" })
    #expect(gemini.fiveHour.used == 0.15 && gemini.week.used == 0.1 && gemini.problem == nil)
    let staleGemini = try #require(geminiCache.gauges(now: now + 1800).first { $0.id == "gemini" })
    #expect(staleGemini.problem == ReadingProblem(.offline, detail: "notConnectedToInternet"))
    #expect(staleGemini.status(week: false, now: now + 1800) == "Offline · 30m ago")
}

private func rgbaBytes(of image: CGImage) -> [UInt8] {
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    bytes.withUnsafeMutableBytes { ptr in
        guard let ctx = CGContext(
            data: ptr.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}

private struct PixelDiff {
    var mae: Double
    var maxDiff: Int
    var tileMAE: Double
    var tileMaxDiff: Int
    var backgroundMAE: Double
    var textMAE: Double
}

private func compareGreetingPixels(appKit: CGImage, swiftUI: CGImage, notchHeight: CGFloat, scale: Int) -> PixelDiff {
    let a = rgbaBytes(of: appKit)
    let b = rgbaBytes(of: swiftUI)
    let width = appKit.width, height = appKit.height
    var totalAbs = 0, maxDiff = 0
    var tileAbs = 0, tileCount = 0, tileMax = 0
    var textAbs = 0, textCount = 0
    var bgAbs = 0, bgCount = 0

    let contentTopY = Int(notchHeight) * scale
    let tileTopY = (Int(notchHeight) + 3) * scale
    let tileBottomY = (Int(notchHeight) + 35) * scale
    let textRightX = 180 * scale
    let tileLeftX = 198 * scale
    let tileRightX = 256 * scale

    for y in 0..<height {
        for x in 0..<width {
            let idx = (y * width + x) * 4
            var pixelMax = 0
            var pixelAbs = 0
            for c in 0..<4 {
                let d = abs(Int(a[idx + c]) - Int(b[idx + c]))
                pixelAbs += d
                if d > pixelMax { pixelMax = d }
            }
            totalAbs += pixelAbs
            if pixelMax > maxDiff { maxDiff = pixelMax }

            if y >= tileTopY && y < tileBottomY && x >= tileLeftX && x < tileRightX {
                tileAbs += pixelAbs
                tileCount += 4
                if pixelMax > tileMax { tileMax = pixelMax }
            } else if y >= contentTopY && x >= 24 * scale && x < textRightX {
                textAbs += pixelAbs
                textCount += 4
            } else {
                bgAbs += pixelAbs
                bgCount += 4
            }
        }
    }

    return PixelDiff(
        mae: Double(totalAbs) / Double(max(a.count, 1)),
        maxDiff: maxDiff,
        tileMAE: Double(tileAbs) / Double(max(tileCount, 1)),
        tileMaxDiff: tileMax,
        backgroundMAE: Double(bgAbs) / Double(max(bgCount, 1)),
        textMAE: Double(textAbs) / Double(max(textCount, 1)))
}

@MainActor @Test func greetingPanelViewMatchesSwiftUIGreetingPixels() throws {
    let preferences = Preferences.shared
    preferences.isTemporary = true
    let savedPalette = preferences.palette
    defer {
        preferences.palette = savedPalette
    }

    let now = parseISODate("2026-12-11T12:00:00Z")!
    let gauges = Snapshot.sampleGauges(now)
    let notch = CGSize(width: 185, height: 32)
    let panelSize = CGSize(width: Greeting.size.width + 2 * GlanceShell.flare, height: Greeting.size.height + notch.height)
    let scale: CGFloat = 2

    do {
        preferences.palette = .tokyoNight

        let state = GlanceState()
        state.notch = notch
        state.content = Greeting.size
        state.isGreeting = true
        state.isOpen = true

        var swiftUIImage: CGImage?
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            let view = GlanceShell(model: UsageModel(showing: gauges), state: state)
                .frame(width: panelSize.width, height: panelSize.height)
                .environment(\.colorScheme, .dark)
            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            swiftUIImage = renderer.cgImage
        }
        let expected = try #require(swiftUIImage)

        let appKitView = GreetingPanelView(gauges: gauges, notch: notch, backingScale: scale)
        appKitView.setOpen(true, animated: false)
        let actual = try #require(appKitView.renderCGImage(scale: scale))

        #expect(actual.width == expected.width)
        #expect(actual.height == expected.height)

        let diff = compareGreetingPixels(appKit: actual, swiftUI: expected, notchHeight: notch.height, scale: Int(scale))
        print("MAE=\(String(format: "%.4f", diff.mae)) maxDiff=\(diff.maxDiff) tileMAE=\(String(format: "%.4f", diff.tileMAE)) tileMax=\(diff.tileMaxDiff) textMAE=\(String(format: "%.4f", diff.textMAE)) bgMAE=\(String(format: "%.4f", diff.backgroundMAE))")

        #expect(diff.mae < 0.25, "overall MAE \(diff.mae) exceeded 0.25/255")
        #expect(diff.textMAE < 0.2, "text MAE \(diff.textMAE) exceeded 0.2/255")
        #expect(diff.tileMAE < 1.0, "tile MAE \(diff.tileMAE) exceeded 1.0/255")
        #expect(diff.backgroundMAE < 0.1, "background MAE \(diff.backgroundMAE) exceeded 0.1/255")

        // Verify exact byte-for-byte interior colors on lit and unlit tiles across all 3 gauges.
        let aBytes = rgbaBytes(of: actual), bBytes = rgbaBytes(of: expected)
        for (colX, rowY) in [(418, 126), (418, 78), (454, 126), (454, 106), (490, 126), (490, 78)] {
            let idx = (rowY * expected.width + colX) * 4
            #expect(Array(aBytes[idx..<idx + 4]) == Array(bBytes[idx..<idx + 4]))
        }

        // Accessibility exposes combined greeting label.
        #expect(appKitView.isAccessibilityElement())
        #expect(appKitView.accessibilityLabel() == "Headroom is on, Point at the notch")
    }

    // Empty gauges render cleanly without crashing.
    let emptyView = GreetingPanelView(gauges: [], notch: notch, backingScale: scale)
    emptyView.setOpen(true, animated: false)
    #expect(GreetingPanelView(gauges: [], notch: CGSize(width: 200, height: 3), backingScale: scale).accessibilityLabel() == "Headroom is on, Point here to open")
    #expect(emptyView.renderCGImage(scale: scale) != nil)
    emptyView.setOpen(false, animated: false)
    #expect(!emptyView.isOpen)
}

@Test func notchShapeCGPathMatchesSwiftUIPath() {
    let cases: [(CGRect, CGFloat, CGFloat)] = [
        (CGRect(x: 0, y: 0, width: 280, height: 78), 8, 22),
        (CGRect(x: 39.5, y: 0, width: 201, height: 32), 8, 10),
        (CGRect(x: 0, y: 0, width: 536, height: 289), 8, 30),
    ]
    for (rect, flare, radius) in cases {
        let swiftPath = NotchShape(flare: flare, radius: radius).path(in: rect).cgPath
        let cgPath = NotchShape.cgPath(in: rect, flare: flare, radius: radius)
        #expect(swiftPath.boundingBoxOfPath == cgPath.boundingBoxOfPath)
        #expect(swiftPath == cgPath)
    }
}

/// A display without a notch opens the panel from its top edge, so the shape passes through every height.
@MainActor @Test func theNotchShapeStaysInsideItselfAtEveryHeight() {
    func parts(_ path: CGPath) -> [Int32] {
        var kinds: [Int32] = []
        path.applyWithBlock { kinds.append($0.pointee.type.rawValue) }
        return kinds
    }
    let open = parts(NotchShape.cgPath(in: CGRect(x: 0, y: 0, width: 280, height: 78), flare: 8, radius: 22))
    for radius in [10.0, 22, 24, 26] {
        for height in stride(from: 0.0, through: 60, by: 0.5) {
            let rect = CGRect(x: 0, y: 0, width: 201, height: height)
            let path = NotchShape.cgPath(in: rect, flare: 8, radius: radius), box = path.boundingBoxOfPath
            #expect(rect.insetBy(dx: -0.02, dy: -0.02).contains(box) && abs(box.height - height) < 0.02, "\(height) pt, radius \(radius)")
            // The same parts, or the greeting can't animate from one to the other.
            #expect(parts(path) == open, "\(height) pt, radius \(radius)")
        }
    }
    #expect(GlanceShell.closed(CGSize(width: 185, height: 6)).height == 0)
    #expect(GlanceShell.closed(CGSize(width: 185, height: 32)) == CGSize(width: 185, height: 32))
}

/// Longer captions used to wrap, and the window grew and shrank while pointing along the chart.
@MainActor @Test func pointingAtTheDashboardNeverResizesIt() {
    let preferences = Preferences.shared
    preferences.isTemporary = true
    let before = (preferences.measure, preferences.chart)
    defer { (preferences.measure, preferences.chart) = before }
    // Late September has the longest dates.
    let now = parseISODate("2026-09-30T18:00:00Z")!
    let data = Snapshot.sampleDashboard(now, range: .month, models: [.opus, .sonnet, .fable]), last = data.days.count - 1
    func size(only: ModelFamily? = nil, pointed: Int? = nil, open: Int? = nil, hour: Int? = nil) -> CGSize {
        NSHostingView(rootView: DashboardView(data: data, range: .constant(.month), only: only, pointedDay: pointed, openDay: open, pointedHour: hour)).fittingSize
    }
    for chart in [ChartStyle.line, .bars] {
        preferences.chart = chart
        for measure in Measure.allCases {
            preferences.measure = measure
            let rest = size()
            for only: ModelFamily? in [nil, .sonnet] {
                for day in (last - 7)...last { #expect(size(only: only, pointed: day) == rest) }
                for hour in [nil, 0, 11, 23] { #expect(size(only: only, open: last, hour: hour) == rest) }
            }
        }
    }
}

/// Waits for something to be so, as long as a slow Mac needs. Whether it is, the caller still checks.
@MainActor func until(_ isSo: () -> Bool) async throws {
    for _ in 0..<500 where !isSo() { try await Task.sleep(for: .milliseconds(10)) }
}

@MainActor @Test func notchControllerGreetingLifecycleAndHandoff() async throws {
    let preferences = Preferences.shared
    preferences.isTemporary = true

    // Only run live screen-dependent controller transitions if a screen is present.
    guard !NSScreen.screens.isEmpty else { return }

    let model = UsageModel(showing: Snapshot.sampleGauges(Date()))

    // 1. Normal greeting lifecycle on .solid: greet -> open -> auto-close, never hosting SwiftUI.
    let controller = NotchController(model: model, openDashboard: {}, openSettings: {}, quit: {}, menu: { NSMenu() }, present: false)
    controller.greet(duration: .milliseconds(400))
    #expect(controller.isShowingPanel)
    #expect(controller.isShowingGreeting)
    #expect(controller.isShowingAppKitGreeting)
    #expect(!controller.isHostingSwiftUI)

    try await until { controller.isOpen }
    #expect(controller.isOpen)
    #expect(!controller.isHostingSwiftUI)

    try await until { !controller.isShowingPanel }
    #expect(!controller.isShowingPanel)
    #expect(!controller.isShowingGreeting)
    #expect(!controller.isShowingAppKitGreeting)
    #expect(!controller.isHostingSwiftUI)
    #expect(!controller.isOpen)

    // 2. Handoff: pointer arrives during AppKit greeting -> cleanly hands off to SwiftUI Glance.
    controller.greet(duration: .seconds(20))
    try await until { controller.isOpen }
    #expect(controller.isShowingAppKitGreeting)
    #expect(!controller.isHostingSwiftUI)
    #expect(controller.isOpen)

    controller.open()
    #expect(controller.isShowingPanel)
    #expect(!controller.isShowingAppKitGreeting)
    #expect(controller.isHostingSwiftUI)

    try await until { !controller.isShowingGreeting }
    #expect(!controller.isShowingGreeting)
    #expect(controller.isOpen)
    #expect(controller.isHostingSwiftUI)

    controller.close()
    try await until { !controller.isShowingPanel }
    #expect(!controller.isShowingPanel)
    #expect(!controller.isHostingSwiftUI)
    #expect(!controller.isShowingGreeting)

    // 3. Pointer arrives while AppKit greeting is closing -> replaces with SwiftUI Glance cleanly.
    controller.greet(duration: .seconds(20))
    try await until { controller.isOpen }
    controller.close()
    #expect(controller.isShowingAppKitGreeting && !controller.isOpen)
    controller.open()
    #expect(controller.isHostingSwiftUI && !controller.isShowingAppKitGreeting && !controller.isShowingGreeting)
    try await until { controller.isOpen }
    #expect(controller.isOpen && controller.isHostingSwiftUI)
    controller.close()
    try await until { !controller.isShowingPanel }
    #expect(!controller.isShowingPanel && !controller.isHostingSwiftUI)

    // 4. A window turns into the greeting: ready before it lands, over the same spot with room to bounce, and gone after.
    controller.greet(landing: CACurrentMediaTime() + 0.1, duration: .milliseconds(200))
    let greeting = try #require(NotchController.greetingFrame), panel = try #require(controller.window).frame
    #expect(controller.isOpen && controller.isShowingAppKitGreeting)
    #expect(panel.midX == greeting.midX && panel.maxY == greeting.maxY && panel.minY == greeting.minY - GreetingPanelView.room)
    try await until { !controller.isShowingPanel }
    #expect(!controller.isShowingPanel && !controller.isOpen)
}

@MainActor @Test func heatGridMatrixParityAndHourLabelCaching() throws {
    let now = parseISODate("2026-12-11T18:00:00Z")!
    let data = Snapshot.sampleDashboard(now, range: .month)

    for only: ModelFamily? in [nil, .opus, .sonnet, .neon, .other] {
        let matrix = HeatGrid.Matrix(days: data.days, only: only)
        let expectedGrid = data.heat(only)
        var expectedPeak = 1.0
        for weekday in 0..<7 {
            let sameDays = data.days.filter { $0.weekday == weekday }
            #expect(matrix.weekdayCounts[weekday] == sameDays.count)
            for hour in 0..<24 {
                let entry = matrix[weekday, hour]
                #expect(abs(entry.total - expectedGrid[weekday][hour]) < 1e-6)
                expectedPeak = max(expectedPeak, expectedGrid[weekday][hour])

                let expectedActive = sameDays.filter { $0.total(only).hours[hour] > 0 }.count
                #expect(entry.activeDays == expectedActive)

                var byFamily: [ModelFamily: Double] = [:]
                for day in sameDays {
                    for (family, activity) in day.models where only == nil || only == family {
                        if activity.hours[hour] > 0 { byFamily[family, default: 0] += activity.hours[hour] }
                    }
                }
                let expectedLeader = ModelFamily.allCases.filter { (byFamily[$0] ?? 0) > 0 }
                    .max { (byFamily[$0] ?? 0) < (byFamily[$1] ?? 0) }
                #expect(entry.leader == expectedLeader)
            }
        }
        #expect(abs(matrix.peak - expectedPeak) < 1e-6)
    }

    // Equatable skips redundant redraws when days & filter are unchanged.
    #expect(HeatGrid(days: data.days, only: nil) == HeatGrid(days: data.days, only: nil))
    #expect(HeatGrid(days: data.days, only: nil) != HeatGrid(days: data.days, only: .opus))

    // Draws cleanly both idle and with a pointed edge cell (row 0, col 23).
    let prefs = Preferences.shared
    prefs.isTemporary = true
    prefs.palette = .tokyoNight
    let idleRenderer = ImageRenderer(content: HeatGrid(days: data.days, only: nil).frame(width: 536).environment(\.colorScheme, .dark))
    idleRenderer.scale = 2
    let idleImage = try #require(idleRenderer.cgImage)
    #expect(idleImage.width == 1072 && idleImage.height > 100)

    let pointedRenderer = ImageRenderer(content: HeatGrid(days: data.days, only: nil, initialPointed: .init(day: 0, hour: 23)).frame(width: 536).environment(\.colorScheme, .dark))
    pointedRenderer.scale = 2
    let pointedImage = try #require(pointedRenderer.cgImage)
    #expect(pointedImage.width == idleImage.width && pointedImage.height == idleImage.height)

    // hourLabel & cached When day formatters match uncached Foundation formatting.
    let anchor = Calendar.current.startOfDay(for: Date())
    for h in 0...48 {
        let expected = When.time(Calendar.current.date(bySettingHour: h % 24, minute: 0, second: 0, of: anchor)!)
            .replacingOccurrences(of: ":00 ", with: " ")
        #expect(hourLabel(h) == expected)
        #expect(hourLabel(h) == expected) // cache hit
    }
    for day in data.days.prefix(7) {
        #expect(When.wideDate(day.date) == day.date.formatted(.dateTime.weekday(.wide).month(.wide).day()))
        #expect(When.shortWeekday(day.date) == day.date.formatted(.dateTime.weekday(.abbreviated)))
        #expect(When.shortMonthDay(day.date) == day.date.formatted(.dateTime.month(.abbreviated).day()))
    }
}

@MainActor @Test func dashboardFastScalarTotalsMatchFullActivityTotals() {
    let now = parseISODate("2026-12-11T18:00:00Z")!
    var data = Snapshot.sampleDashboard(now, range: .month)
    // Add an unpriced model (cost == 0, tokens > 0) and a tiny-cost model (< total / 1000).
    data.days[0].models[.other] = Activity(cost: 0, tokens: 50_000)
    data.days[1].models[.fable] = Activity(cost: 0.0001, tokens: 100)

    for only: ModelFamily? in [nil] + ModelFamily.allCases.map(Optional.some) {
        let full = data.total(only)
        #expect(abs(data.totalCost(only) - full.cost) < 1e-9)
        #expect(abs(data.totalTokens(only) - full.tokens) < 1e-6)
        #expect(abs(data.value(for: .cost, only: only) - full.cost) < 1e-9)
        #expect(abs(data.value(for: .tokens, only: only) - full.tokens) < 1e-6)

        for day in data.days {
            let dayFull = day.total(only)
            #expect(abs(day.totalCost(only) - dayFull.cost) < 1e-9)
            #expect(abs(day.totalTokens(only) - dayFull.tokens) < 1e-6)
            #expect(abs(day.value(for: .cost, only: only) - dayFull.cost) < 1e-9)
            #expect(abs(day.value(for: .tokens, only: only) - dayFull.tokens) < 1e-6)
        }
    }

    let totals = data.familyTotals()
    #expect(totals.map(\.family) == data.families)
    for item in totals {
        let full = data.total(item.family)
        #expect(abs(item.cost - full.cost) < 1e-9)
        #expect(abs(item.tokens - full.tokens) < 1e-6)
    }
}

@MainActor @Test func stepsStackingMatchesReferenceAndInPlaceVectorArithmetic() {
    func referenceStacking(_ bars: [[ModelFamily: Double]], block: Double) -> [Double] {
        bars.flatMap { bar -> [Double] in
            let total = bar.values.reduce(0, +), count = total > 0 ? max((total / block).rounded(), 1) : 0
            guard total > 0 else { return ModelFamily.allCases.map { _ in 0 } }
            let exact = ModelFamily.allCases.map { (bar[$0] ?? 0) / total * count }
            var segments = exact.map { $0.rounded(.down) }
            let spare = Int((count - segments.reduce(0, +)).rounded())
            for i in exact.indices.sorted(by: { exact[$0] - segments[$0] > exact[$1] - segments[$1] }).prefix(spare) { segments[i] += 1 }
            var sum = 0.0
            return segments.map { (n: Double) -> Double in sum += n; return sum }
        }
    }

    let now = parseISODate("2026-12-11T18:00:00Z")!
    let sample = Snapshot.sampleDashboard(now, range: .quarter)
    let sampleBars = sample.days.map { $0.models.mapValues(\.cost) }
    let edgeBars: [[ModelFamily: Double]] = [
        [:],
        [.other: 0.0001],
        // Exact equal ties across all 6 families to verify stable tie-breaking order.
        [.opus: 1, .sonnet: 1, .fable: 1, .neon: 1, .carbon: 1, .other: 1],
        [.opus: 1.5, .sonnet: 1.5, .fable: 1.5, .neon: 1.5, .carbon: 1.5, .other: 1.5],
        [.opus: 0.3, .sonnet: 0.3, .fable: 0.3, .neon: 10.0],
    ]
    let allBars = edgeBars + sampleBars
    let scale = Scale(peak: allBars.map { $0.values.reduce(0, +) }.max() ?? 1)
    let actual = Steps(stacking: allBars, block: scale.block)
    let expected = referenceStacking(allBars, block: scale.block)
    #expect(actual.values == expected)

    // Verify in-place += / -= match + / - across mismatched lengths.
    var a = Steps([1, 2])
    let b = Steps([3, 4, 5])
    a += b
    #expect(a == Steps([1, 2]) + b)
    a -= Steps([1, 1])
    #expect(a == (Steps([1, 2]) + b) - Steps([1, 1]))
}

struct StubUsageProvider: UsageProvider {
    let id: ProviderID
    var configured: Bool = true
    let onFetch: @Sendable () async throws -> ProviderSnapshot
    func isConfigured() -> Bool { configured }
    func fetch() async throws -> ProviderSnapshot { try await onFetch() }
}

@MainActor @Test func antigravitySignInOpensURLForgetsItAndRefreshesImmediately() async throws {
    let now = Date()
    let signInURL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth?state=synthetic")!
    var initial = LimitCache()
    // Recent snapshot (within 300 s maxAge) plus a long backoff — sign-in success must skip both.
    initial.snapshots[.antigravity] = ProviderSnapshot(
        provider: .antigravity, plan: nil,
        windows: [LimitWindow(id: "session", title: "5-hour", usedPercent: 10, resetsAt: now + 3600, durationSeconds: 5 * 3600)],
        source: .cliProcess, fetchedAt: now)
    initial.problems[.antigravity] = ReadingProblem(.signedOut)

    final class FetchCounter: @unchecked Sendable {
        let lock = NSLock()
        var count = 0
        func increment() { lock.withLock { count += 1 } }
        func value() -> Int { lock.withLock { count } }
    }
    let fetches = FetchCounter()
    let refreshedSnapshot = ProviderSnapshot(
        provider: .antigravity, plan: nil,
        windows: [LimitWindow(id: "session", title: "5-hour", usedPercent: 42, resetsAt: now + 3600, durationSeconds: 5 * 3600)],
        source: .cliProcess, fetchedAt: now)

    final class SignInGate: @unchecked Sendable {
        let lock = NSLock()
        private var cont: CheckedContinuation<Bool, Never>?
        var isWaiting: Bool { lock.withLock { cont != nil } }
        func store(_ c: CheckedContinuation<Bool, Never>) { lock.withLock { cont = c } }
        func resume(_ value: Bool) {
            let c = lock.withLock {
                let next = cont
                cont = nil
                return next
            }
            c?.resume(returning: value)
        }
    }

    var opened: [URL] = []
    let gate = SignInGate()
    let model = UsageModel(
        limits: initial,
        notBefore: [.antigravity: now.addingTimeInterval(3600)],
        makeProviders: { _, _ in
            [(StubUsageProvider(id: .antigravity) {
                fetches.increment()
                return refreshedSnapshot
            }, 300)]
        },
        runAntigravitySignIn: { onURL in
            onURL(signInURL)
            return await withCheckedContinuation { gate.store($0) }
        },
        openURL: { opened.append($0) })

    #expect(model.antigravityNeedsSignIn)
    #expect(!model.isSigningInAntigravity)
    #expect(model.antigravitySignInURL == nil)

    model.signInAntigravity()
    #expect(model.isSigningInAntigravity)

    for _ in 0..<50 where !gate.isWaiting || model.antigravitySignInURL == nil {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.antigravitySignInURL == signInURL)
    #expect(opened == [signInURL])

    // Sign-in fails first: forgets URL, stays signed out, does not refresh.
    gate.resume(false)
    for _ in 0..<50 where model.isSigningInAntigravity {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!model.isSigningInAntigravity)
    #expect(model.antigravitySignInURL == nil)
    #expect(model.antigravityNeedsSignIn)
    #expect(fetches.value() == 0)

    // Sign-in succeeds: forgets URL, skips both wait times, refreshes immediately.
    model.signInAntigravity()
    for _ in 0..<50 where !gate.isWaiting || model.antigravitySignInURL == nil {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.antigravitySignInURL == signInURL)
    gate.resume(true)
    for _ in 0..<100 where model.isSigningInAntigravity || fetches.value() == 0 || model.gauges.first(where: { $0.id == "antigravity" })?.fiveHour.used != 0.42 {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!model.isSigningInAntigravity)
    #expect(model.antigravitySignInURL == nil)
    #expect(!model.antigravityNeedsSignIn)
    #expect(fetches.value() == 1)
    #expect(model.gauges.first(where: { $0.id == "antigravity" })?.fiveHour.used == 0.42)
}

@MainActor @Test func geminiSaysWhoseLimitsItShows() {
    var cache = LimitCache()
    func model(_ cache: LimitCache, forget: @escaping () -> Void = {}) -> UsageModel {
        UsageModel(limits: cache, makeProviders: { _, _ in [] }, forgetGemini: forget)
    }
    #expect(model(cache).gemini == .off)
    cache.usesGemini = true
    cache.geminiEmail = "a@b.c"
    #expect(model(cache).gemini == .signedIn("a@b.c"))
    cache.problems[.gemini] = ReadingProblem(.signedOut)
    #expect(model(cache).gemini == .signedOut)

    var forgotten = 0
    let chosen = model(cache) { forgotten += 1 }
    chosen.useBrowserForGemini()
    #expect(chosen.gemini == .browser && chosen.gauges.contains { $0.id == "gemini" && $0.problem == nil })
    chosen.turnOffGemini()
    #expect(chosen.gemini == .off && !chosen.gauges.contains { $0.id == "gemini" } && forgotten == 2)
}

@MainActor @Test func theGlanceGrowsForItsFirstWarningAndNeverShrinksWhileOpen() async throws {
    guard let screen = NSScreen.screens.first(where: \.hasNotch) ?? NSScreen.screens.first else { return }
    let notch = GlanceView.bar(screen.notchSize.height)
    let calm = Snapshot.sampleGauges(Date())
    var pressing = calm
    pressing[0].week.used = 1
    let model = UsageModel(showing: calm)
    let controller = NotchController(model: model, openDashboard: {}, openSettings: {}, quit: {}, menu: { NSMenu() }, present: false)
    func expect(_ height: CGFloat) { #expect(controller.heights.panel == height + notch && controller.heights.content == height + notch) }

    controller.open()
    try await until { controller.isOpen }
    expect(GlanceView.plainHeight)
    model.setGauges(pressing)
    try await until { controller.heights.panel == GlanceView.sentenceHeight + notch }
    expect(GlanceView.sentenceHeight)
    model.setGauges(calm)
    try await Task.sleep(for: .milliseconds(40))
    expect(GlanceView.sentenceHeight)
    controller.close()
    try await until { !controller.isShowingPanel }
    // The next time, it fits again.
    controller.open()
    expect(GlanceView.plainHeight)
    controller.close()
}

@Test func aForecastThatHasPassedIsNotAWarning() {
    let read = parseISODate("2026-12-11T12:00:00Z")!, resets = read + 3 * 86400
    var cache = LimitCache()
    cache.snapshots[.claude] = ProviderSnapshot(provider: .claude, plan: nil, windows: [
        LimitWindow(id: "weekly", title: "Weekly", usedPercent: 99, resetsAt: resets, durationSeconds: 7 * 86400),
    ], fetchedAt: read)
    let soon = cache.gauges(now: read + 60), late = cache.gauges(now: read + 2.5 * 3600)
    #expect(soon[0].week.runsOutAt != nil && !Headline.make(soon, now: read + 60).isEmpty)
    #expect(late[0].week.runsOutAt == nil && Headline.make(late, now: read + 2.5 * 3600).isEmpty)
    #expect(late[0].week.used == 0.99)
    // The same when time passes with the glance open.
    #expect(Headline.make(soon, now: read + 2.5 * 3600).isEmpty)
}

@MainActor @Test func aReadingFromBeforeASignInDoesNotUndoIt() async throws {
    actor Agy {
        var calls = 0
        var isSignedIn = false
        func signIn() { isSignedIn = true }
        func read() async throws -> ProviderSnapshot {
            calls += 1
            let wasSignedIn = isSignedIn
            if calls == 1 { try await Task.sleep(for: .milliseconds(250)) }
            guard wasSignedIn else { throw ProviderError.loginExpired }
            return ProviderSnapshot(provider: .antigravity, plan: nil, windows: [
                LimitWindow(id: "session", title: "5-hour", usedPercent: 42, resetsAt: Date() + 3600, durationSeconds: 5 * 3600),
            ], source: .cliProcess)
        }
    }
    let agy = Agy()
    let model = UsageModel(
        limits: LimitCache(), makeProviders: { _, _ in [(StubUsageProvider(id: .antigravity) { try await agy.read() }, 300)] },
        runAntigravitySignIn: { _ in await agy.signIn(); return true })
    model.refreshLimits()
    while await agy.calls == 0 { try await Task.sleep(for: .milliseconds(5)) }
    model.signInAntigravity()
    for _ in 0..<100 where model.gauges.first(where: { $0.id == "antigravity" })?.fiveHour.used != 0.42 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.gauges.first { $0.id == "antigravity" }?.fiveHour.used == 0.42)
    #expect(!model.antigravityNeedsSignIn)
}

@MainActor @Test func theFirstWarningFitsEvenWhenOpeningChangesTheReadings() async throws {
    guard let screen = NSScreen.screens.first(where: \.hasNotch) ?? NSScreen.screens.first else { return }
    let notch = GlanceView.bar(screen.notchSize.height)
    @Sendable nonisolated func reading(_ used: Double, resets: TimeInterval) -> ProviderSnapshot {
        ProviderSnapshot(provider: .claude, plan: nil, windows: [
            LimitWindow(id: "weekly", title: "Weekly", usedPercent: used, resetsAt: Date() + resets, durationSeconds: 7 * 86400),
        ], fetchedAt: Date() - 600)
    }
    // Used up when last seen, but that window ends before the glance opens.
    var cache = LimitCache()
    cache.snapshots[.claude] = reading(100, resets: 0.2)
    cache.everFound = [.claude, .antigravity]
    let model = UsageModel(limits: cache, makeProviders: { _, _ in
        [(StubUsageProvider(id: .claude) {
            try await Task.sleep(for: .milliseconds(150))
            return reading(100, resets: 3600)
        }, 60)]
    })
    #expect(!Headline.make(model.gauges).isEmpty)
    try await Task.sleep(for: .milliseconds(250))
    let controller = NotchController(model: model, openDashboard: {}, openSettings: {}, quit: {}, menu: { NSMenu() }, present: false)
    controller.open()
    #expect(controller.heights.panel == GlanceView.plainHeight(for: model.visibleGauges) + notch)
    try await until { controller.heights.panel == GlanceView.sentenceHeight(for: model.visibleGauges) + notch }
    #expect(controller.heights.panel == GlanceView.sentenceHeight(for: model.visibleGauges) + notch && controller.heights.content == controller.heights.panel)
    controller.close()
}

@MainActor @Test func typedProblemsDecodeLegacyLimitsJSONAndExplainEveryReason() throws {
    // Legacy limits.json encoded problems as plain strings in an alternating [ProviderID, String] array.
    let legacyJSON = #"""
    {
      "snapshots": [],
      "problems": ["claude", "Sign in", "gemini", "Offline", "antigravity", "Try later"],
      "usesGemini": true
    }
    """#
    let decoded = try JSONDecoder().decode(LimitCache.self, from: Data(legacyJSON.utf8))
    #expect(decoded.problems[.claude] == ReadingProblem(.signedOut))
    #expect(decoded.problems[.gemini] == ReadingProblem(.offline))
    #expect(decoded.problems[.antigravity] == ReadingProblem(.rateLimited))
    #expect(decoded.usesGemini)

    // Unknown future reason falls back gracefully instead of failing limits.json load.
    let futureJSON = Data(#"{"reason":"brandNewReason","detail":"HTTP 418"}"#.utf8)
    let future = try JSONDecoder().decode(ReadingProblem.self, from: futureJSON)
    #expect(future == ReadingProblem(.unavailable, detail: "HTTP 418"))

    // Typed problem round-trips with retryAt and safe technical detail.
    let now = parseISODate("2026-12-12T12:00:00Z")!
    var cache = LimitCache()
    cache.problems[.claude] = ReadingProblem(.rateLimited, retryAt: now + 900, detail: "HTTP 429")
    cache.problems[.antigravity] = ReadingProblem(.badFormat, detail: "missing usage groups")
    let roundTripped = try JSONDecoder().decode(LimitCache.self, from: JSONEncoder().encode(cache))
    #expect(roundTripped.problems == cache.problems)

    // Mapping ProviderError preserves safe technical details and never leaks arbitrary unexpected strings.
    let cases: [(ProviderError, ReadingProblem.Reason, String?)] = [
        (.notInstalled, .notInstalled, "CLI not found"),
        (.notConfigured, .signedOut, "no login"),
        (.loginExpired, .signedOut, "login expired"),
        (.unauthorized(status: 401), .signedOut, "HTTP 401"),
        (.unauthorized(status: 403), .signedOut, "HTTP 403"),
        (.rateLimited(retryAfter: 900), .rateLimited, "HTTP 429"),
        (.network("notConnectedToInternet"), .offline, "notConnectedToInternet"),
        (.unexpectedFormat("HTML instead of JSON"), .badFormat, "HTML instead of JSON"),
        (.httpStatus(503), .unavailable, "HTTP 503"),
        (.cliFailed("agy timed out"), .unavailable, "agy timed out"),
        (.unexpected("/Users/secret/token=abc123"), .unavailable, "unexpected error"),
    ]
    for (error, expectedReason, expectedDetail) in cases {
        let (problem, wait) = UsageModel.explain(error, now: now)
        #expect(problem.reason == expectedReason)
        #expect(problem.detail == expectedDetail)
        #expect(wait > 0)
        #expect(!(problem.detail ?? "").contains("secret"))
    }
    let (rl, rlWait) = UsageModel.explain(ProviderError.rateLimited(retryAfter: 900), now: now)
    #expect(rl.retryAt == now + 900 && rlWait == 900)
    let (rlShort, rlShortWait) = UsageModel.explain(ProviderError.rateLimited(retryAfter: 30), now: now)
    #expect(rlShort.retryAt == now + 300 && rlShortWait == 300)
    let (rlNone, rlNoneWait) = UsageModel.explain(ProviderError.rateLimited(retryAfter: nil), now: now)
    #expect(rlNone.retryAt == nil && rlNoneWait == 300)
}

@Test func staleReadingsShowAgeAndEachReasonHasGlanceAndSettingsWords() {
    let now = parseISODate("2026-12-12T12:00:00Z")!

    // Without a reading, the glance shows each reason's short label.
    #expect(makeGauge(problem: ReadingProblem(.signedOut)).status(week: false, now: now) == "Sign in")
    #expect(makeGauge(problem: ReadingProblem(.notInstalled)).status(week: false, now: now) == "Not installed")
    #expect(makeGauge(problem: ReadingProblem(.offline)).status(week: false, now: now) == "Offline")
    #expect(makeGauge(problem: ReadingProblem(.rateLimited, retryAt: now + 900)).status(week: false, now: now) == "Try in 15 min")
    #expect(makeGauge(problem: ReadingProblem(.rateLimited, retryAt: now - 60)).status(week: false, now: now) == "Try later")
    #expect(makeGauge(problem: ReadingProblem(.rateLimited)).status(week: false, now: now) == "Try later")
    #expect(makeGauge(problem: ReadingProblem(.badFormat, detail: "missing pools")).status(week: false, now: now) == "Format changed")
    #expect(makeGauge(problem: ReadingProblem(.unavailable, detail: "HTTP 503")).status(week: false, now: now) == "Unavailable")

    // With a stale reading (>= 30m), the glance shows the reason and how old the number is.
    let stale5h = Limit(id: "c5", name: "Claude", window: .fiveHour, used: 0.4, resetsAt: now + 3600)
    let stale2h = makeGauge(fiveHour: stale5h, problem: ReadingProblem(.offline), fetchedAt: now - 2 * 3600)
    #expect(stale2h.status(week: false, now: now) == "Offline · 2h ago")
    let stale30m = makeGauge(fiveHour: stale5h, problem: ReadingProblem(.signedOut), fetchedAt: now - 1800)
    #expect(stale30m.status(week: false, now: now) == "Sign in · 30m ago")
    let stale2d = makeGauge(fiveHour: stale5h, problem: ReadingProblem(.badFormat), fetchedAt: now - 2 * 86400)
    #expect(stale2d.status(week: false, now: now) == "Changed · 2d ago")

    // Failed refresh within 30 minutes hides the problem and keeps showing the reset time.
    var cache = cache(.claude, weekUsed: 20, sessionUsed: 40, at: now)
    cache.problems[.claude] = ReadingProblem(.offline)
    let fresh = cache.gauges(now: now + 1799)[0]
    #expect(fresh.problem == nil)
    #expect(fresh.status(week: false, now: now + 1799).hasPrefix("Resets in "))
    let stale = cache.gauges(now: now + 1800)[0]
    #expect(stale.problem?.reason == .offline)
    #expect(stale.status(week: false, now: now + 1800) == "Offline · 30m ago")

    // Stale errored weekly limits do not raise a red headline.
    var usedUpStale = cache
    usedUpStale.snapshots[.claude]?.windows[1].usedPercent = 100
    let staleGauges = usedUpStale.gauges(now: now + 1800)
    #expect(Headline.make(staleGauges, now: now + 1800).isEmpty)

    // Settings detail and retryability cover every reason.
    #expect(ReadingProblem(.signedOut).settingsDetail(for: .claude) == "Signed out. Run claude to sign in.")
    #expect(ReadingProblem(.signedOut).settingsDetail(for: .antigravity) == "Signed out")
    #expect(ReadingProblem(.signedOut).settingsDetail(for: .gemini, usesBrowser: true) == "Signed out. Sign in at gemini.google.com.")
    #expect(ReadingProblem(.notInstalled).settingsDetail(for: .antigravity) == "Not installed. Install agy to see limits.")
    #expect(!ReadingProblem(.notInstalled).canRetry(now: now))
    #expect(ReadingProblem(.offline).settingsDetail(for: .claude) == "Offline. Check your connection.")
    #expect(ReadingProblem(.offline).canRetry(now: now))
    #expect(ReadingProblem(.rateLimited, retryAt: now + 900).settingsDetail(for: .claude, now: now) == "Rate limited. Try again in 15 min.")
    #expect(!ReadingProblem(.rateLimited, retryAt: now + 900).canRetry(now: now))
    #expect(ReadingProblem(.rateLimited, retryAt: now - 10).canRetry(now: now))
    #expect(ReadingProblem(.badFormat, detail: "invalid JSON").settingsDetail(for: .claude) == "Response format changed. Check for a Headroom update.")
    #expect(ReadingProblem(.badFormat, detail: "invalid JSON").settingsDetail(for: .antigravity) == "Response format changed. Update agy or Headroom.")
    #expect(ReadingProblem(.unavailable, detail: "HTTP 503").settingsDetail(for: .claude) == "Service error (HTTP 503). Try again later.")
    #expect(ReadingProblem(.unavailable, detail: "HTTP 503").bugReportSummary == "unavailable (HTTP 503)")

    // When.shortAgo boundaries.
    #expect(When.shortAgo(now - 60, now: now) == "1m ago")
    #expect(When.shortAgo(now - 30 * 60, now: now) == "30m ago")
    #expect(When.shortAgo(now - 59 * 60, now: now) == "59m ago")
    #expect(When.shortAgo(now - 60 * 60, now: now) == "1h ago")
    #expect(When.shortAgo(now - 23 * 3600, now: now) == "23h ago")
    #expect(When.shortAgo(now - 24 * 3600, now: now) == "1d ago")
    #expect(When.shortAgo(now - 72 * 3600, now: now) == "3d ago")
}

/// For tests that count on the shared settings while they wait for something.
@MainActor private var settingsAreTaken = false
@MainActor func withSettings(_ body: () async throws -> Void) async throws {
    while settingsAreTaken { try await Task.sleep(for: .milliseconds(5)) }
    settingsAreTaken = true
    defer { settingsAreTaken = false }
    try await body()
}

@MainActor @Test func providerDetectionVisibilityOrderingAndCap() async throws {
    try await withSettings(checkProviders)
}

@MainActor private func checkProviders() async throws {
    let prefs = Preferences.shared
    prefs.isTemporary = true
    let savedHidden = prefs.hiddenGauges
    let savedShown = prefs.shownGauges
    let savedOrder = prefs.gaugeOrder
    prefs.hiddenGauges = []
    prefs.shownGauges = []
    prefs.gaugeOrder = []
    defer {
        prefs.hiddenGauges = savedHidden
        prefs.shownGauges = savedShown
        prefs.gaugeOrder = savedOrder
    }

    // 1. Someone who has never had any provider sees no gauges and triggers no fetches.
    final class Calls: @unchecked Sendable {
        let lock = NSLock()
        var ids: [ProviderID] = []
        func record(_ id: ProviderID) { lock.withLock { ids.append(id) } }
        func all() -> [ProviderID] { lock.withLock { ids } }
    }
    let calls = Calls()
    let emptyModel = UsageModel(limits: LimitCache(), makeProviders: { _, _ in
        [
            (StubUsageProvider(id: .claude, configured: false) { calls.record(.claude); throw ProviderError.notInstalled }, 60),
            (StubUsageProvider(id: .antigravity, configured: false) { calls.record(.antigravity); throw ProviderError.notInstalled }, 300),
        ]
    })
    emptyModel.refreshLimits()
    try await Task.sleep(for: .milliseconds(40))
    #expect(emptyModel.visibleGauges.isEmpty)
    #expect(emptyModel.foundSources.isEmpty)
    #expect(emptyModel.otherSources.count == LimitCache.sources.count)
    #expect(calls.all().isEmpty)

    // 2. Detected provider appears; once everFound, signing out / losing config keeps it visible with "Sign in".
    let now = Date()
    var configuredClaude = true
    let claudeSnap = ProviderSnapshot(
        provider: .claude, plan: "Pro",
        windows: [LimitWindow(id: "session", title: "5-hour", usedPercent: 20, resetsAt: now + 3600, durationSeconds: 5 * 3600)],
        fetchedAt: now)
    let model = UsageModel(limits: LimitCache(), makeProviders: { _, _ in
        let isConfigured = configuredClaude
        return [
            (StubUsageProvider(id: .claude, configured: isConfigured) {
                calls.record(.claude)
                if isConfigured { return claudeSnap }
                throw ProviderError.loginExpired
            }, 60),
            (StubUsageProvider(id: .antigravity, configured: false) {
                calls.record(.antigravity)
                throw ProviderError.notInstalled
            }, 300),
        ]
    })
    model.detectProviders()
    #expect(model.foundSources.map(\.id) == ["claude"])
    #expect(model.otherSources.map(\.id) == ["codex", "gemini", "antigravity", "cursor", "copilot", "grok"])
    #expect(model.visibleGauges.map(\.id) == ["claude"])

    // Simulate user getting signed out later: no longer detected, but still in everFound.
    configuredClaude = false
    model.detectProviders()
    #expect(model.foundSources.map(\.id) == ["claude"])
    #expect(model.visibleGauges.map(\.id) == ["claude"])

    // 3. Settings choices always win over detection (turning OFF a found provider, turning ON an unfound one).
    let claudeSource = try #require(LimitCache.sources.first { $0.provider == .claude })
    let agySource = try #require(LimitCache.sources.first { $0.provider == .antigravity })
    model.setProviderEnabled(claudeSource, false)
    #expect(!model.isProviderEnabled(claudeSource))
    #expect(model.visibleGauges.isEmpty)
    // Stays in foundSources so the user can turn it back on.
    #expect(model.foundSources.map(\.id) == ["claude"])

    model.setProviderEnabled(agySource, true)
    #expect(model.isProviderEnabled(agySource))
    #expect(model.visibleGauges.map(\.id) == ["antigravity"])
    #expect(model.foundSources.map(\.id) == ["claude", "antigravity"])

    // Removing goes further than off: out of the list while it's still found, until it's added back.
    defer { Preferences.shared.removedGauges = [] }
    model.remove(claudeSource)
    model.detectProviders()
    #expect(model.foundSources.map(\.id) == ["antigravity"])
    #expect(model.visibleGauges.map(\.id) == ["antigravity"])
    #expect(model.sourcesToAdd.contains { $0.id == "claude" })

    // 4. Reordering swaps within foundSources and updates visibleGauges order.
    model.setProviderEnabled(claudeSource, true)
    #expect(model.foundSources.map(\.id) == ["claude", "antigravity"])
    model.moveProvider("claude", to: "antigravity")
    #expect(model.foundSources.map(\.id) == ["antigravity", "claude"])
    #expect(model.visibleGauges.map(\.id) == ["antigravity", "claude"])

    // 5. Existing users' hiddenGauges & usesGemini carry over unchanged from an old limits.json.
    var legacy = LimitCache()
    legacy.snapshots[.claude] = claudeSnap
    legacy.snapshots[.antigravity] = ProviderSnapshot(provider: .antigravity, plan: nil, windows: [], source: .cliProcess, fetchedAt: now)
    legacy.usesGemini = true
    let carried = legacy.gauges(now: now, hidden: ["antigravity"], shown: [], order: [])
    #expect(carried.map(\.id) == ["claude", "gemini"])

    // 6. Glance shows every enabled gauge, up to LimitCache.maxDials, in order.
    let four = [
        makeGauge(id: "a", name: "A"),
        makeGauge(id: "b", name: "B"),
        makeGauge(id: "c", name: "C"),
        makeGauge(id: "d", name: "D"),
    ]
    prefs.hiddenGauges = []
    prefs.gaugeOrder = ["d", "b", "c", "a"]
    let demoModel = UsageModel(showing: four)
    #expect(demoModel.visibleGauges.map(\.id) == ["d", "b", "c", "a"])
}

@Test func flexibleWindowsLabelTruthfullyAndNeverStickOnReading() throws {
    let now = parseISODate("2026-12-12T12:00:00Z")!

    // Truthful window labels.
    #expect(When.windowLabel(durationSeconds: 5 * 3600) == "5 hours")
    #expect(When.windowLabel(durationSeconds: 7 * 86400) == "Week")
    #expect(When.windowLabel(durationSeconds: 30 * 86400) == "30 days")
    #expect(When.windowLabel(durationSeconds: 86400) == "1 day")
    #expect(When.windowLabel(durationSeconds: 3 * 3600) == "3 hours")
    #expect(When.windowLabel(durationSeconds: 3600) == "1 hour")
    #expect(When.windowLabel(durationSeconds: nil) == "Limit")

    // Cursor, Copilot and Grok are marked Beta in Settings sources.
    let betaProviders: Set<ProviderID> = [.cursor, .copilot, .grok]
    for source in LimitCache.sources {
        #expect(source.isBeta == betaProviders.contains(source.provider), "\(source.id)")
    }

    // 1. 30-day-only Codex plan: shows 30 days immediately via Gauge.windows == [.week], never "Reading", warns truthfully.
    var monthly = LimitCache()
    monthly.snapshots[.codex] = ProviderSnapshot(
        provider: .codex, plan: "Free",
        windows: [LimitWindow(id: "primary", title: "30-day", usedPercent: 80, resetsAt: now + 15 * 86400, durationSeconds: 30 * 86400)],
        fetchedAt: now)
    let monthlyGauge = try #require(monthly.gauges(now: now).first)
    #expect(monthlyGauge.windows == [.week])
    #expect(monthlyGauge.week.used == 0.8)
    #expect(monthlyGauge.week.windowLabel == "30 days")
    let monthlyDials = Dial.make([monthlyGauge])
    #expect(monthlyDials.count == 1 && monthlyDials[0].window == .week && monthlyDials[0].inView)
    #expect(monthlyDials[0].status(pointed: nil, now: now) != "Reading")
    #expect(monthlyDials[0].status(pointed: monthlyGauge.id, now: now) == monthlyDials[0].status(pointed: nil, now: now))
    let monthlyHeadline = Headline.make([monthlyGauge], now: now)
    #expect(monthlyHeadline.subject == "Codex's 30 days")
    let monthlyAlerts = Alerts.due([monthlyGauge], sent: [:])
    #expect(monthlyAlerts.count == 1)
    #expect(Alerts.text(for: monthlyAlerts[0].0, now: now).body.contains("30 days limit"))

    // 2. Weekly-only Codex plan: shows Week via Gauge.windows == [.week], never "Reading".
    var weeklyOnly = LimitCache()
    weeklyOnly.snapshots[.codex] = ProviderSnapshot(
        provider: .codex, plan: "Plus",
        windows: [LimitWindow(id: "weekly", title: "Weekly", usedPercent: 45, resetsAt: now + 4 * 86400, durationSeconds: 7 * 86400)],
        fetchedAt: now)
    let weeklyGauge = try #require(weeklyOnly.gauges(now: now).first)
    #expect(weeklyGauge.windows == [.week])
    #expect(weeklyGauge.week.used == 0.45 && weeklyGauge.week.windowLabel == "Week")
    let weeklyDial = try #require(Dial.make([weeklyGauge]).first)
    #expect(weeklyDial.window == .week && weeklyDial.status(pointed: nil, now: now) == "Resets in 4 days")

    // 3. 5-hour-only Codex plan: shows 5 hours via Gauge.windows == [.fiveHour], hovering does not flip to a blank "Reading" gauge.
    var fiveOnly = LimitCache()
    fiveOnly.snapshots[.codex] = ProviderSnapshot(
        provider: .codex, plan: "Team",
        windows: [LimitWindow(id: "session", title: "5-hour", usedPercent: 30, resetsAt: now + 2 * 3600, durationSeconds: 5 * 3600)],
        fetchedAt: now)
    let fiveGauge = try #require(fiveOnly.gauges(now: now).first)
    #expect(fiveGauge.windows == [.fiveHour])
    #expect(fiveGauge.fiveHour.used == 0.3 && fiveGauge.fiveHour.windowLabel == "5 hours")
    let fiveDial = try #require(Dial.make([fiveGauge]).first)
    #expect(fiveDial.window == .fiveHour && fiveDial.status(pointed: fiveGauge.id, now: now) == "Resets in 2 hr")
    #expect(Headline.make([fiveGauge], now: now).isEmpty)

    // 4. 5-hour + 30-day plan: primary is 5 hours, secondary is 30 days.
    var twoWindow = LimitCache()
    twoWindow.snapshots[.codex] = ProviderSnapshot(
        provider: .codex, plan: "Pro",
        windows: [
            LimitWindow(id: "secondary", title: "30-day", usedPercent: 50, resetsAt: now + 20 * 86400, durationSeconds: 30 * 86400),
            LimitWindow(id: "session", title: "5-hour", usedPercent: 15, resetsAt: now + 3 * 3600, durationSeconds: 5 * 3600),
        ],
        fetchedAt: now)
    let twoGauge = try #require(twoWindow.gauges(now: now).first)
    #expect(twoGauge.windows == [.fiveHour, .week])
    #expect(twoGauge.fiveHour.windowLabel == "5 hours" && twoGauge.fiveHour.used == 0.15)
    #expect(twoGauge.week.windowLabel == "30 days" && twoGauge.week.used == 0.50)
}

@Test func lagoonAndOrchidKeepEveryModelPairApartForColorBlindEyes() {
    func srgbToLin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    func linRGB(_ hex: UInt32) -> (Double, Double, Double) {
        (srgbToLin(Double((hex >> 16) & 0xFF) / 255),
         srgbToLin(Double((hex >> 8) & 0xFF) / 255),
         srgbToLin(Double(hex & 0xFF) / 255))
    }
    func matmul(_ m: [[Double]], _ v: (Double, Double, Double)) -> (Double, Double, Double) {
        func clamp(_ x: Double) -> Double { min(max(x, 0), 1) }
        return (
            clamp(m[0][0] * v.0 + m[0][1] * v.1 + m[0][2] * v.2),
            clamp(m[1][0] * v.0 + m[1][1] * v.1 + m[1][2] * v.2),
            clamp(m[2][0] * v.0 + m[2][1] * v.1 + m[2][2] * v.2))
    }
    func lab(_ rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let x = 0.4124564 * rgb.0 + 0.3575761 * rgb.1 + 0.1804375 * rgb.2
        let y = 0.2126729 * rgb.0 + 0.7151522 * rgb.1 + 0.0721750 * rgb.2
        let z = 0.0193339 * rgb.0 + 0.1191920 * rgb.1 + 0.9503041 * rgb.2
        func f(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : 7.787 * t + 16.0 / 116.0 }
        let fx = f(x / 0.95047), fy = f(y), fz = f(z / 1.08883)
        return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }
    func deltaE2000(_ p1: (Double, Double, Double), _ p2: (Double, Double, Double)) -> Double {
        let (L1, a1, b1) = p1, (L2, a2, b2) = p2
        let avgL = (L1 + L2) / 2
        let C1 = hypot(a1, b1), C2 = hypot(a2, b2), avgC = (C1 + C2) / 2
        let avgC7 = pow(avgC, 7)
        let G = 0.5 * (1 - sqrt(avgC7 / (avgC7 + pow(25.0, 7))))
        let a1p = a1 * (1 + G), a2p = a2 * (1 + G)
        let C1p = hypot(a1p, b1), C2p = hypot(a2p, b2), avgCp = (C1p + C2p) / 2
        var h1p = atan2(b1, a1p) * 180 / .pi; if h1p < 0 { h1p += 360 }
        var h2p = atan2(b2, a2p) * 180 / .pi; if h2p < 0 { h2p += 360 }
        let dLp = L2 - L1, dCp = C2p - C1p
        let dhp: Double, avgHp: Double
        if C1p * C2p == 0 {
            dhp = 0; avgHp = h1p + h2p
        } else {
            let dh = h2p - h1p
            dhp = abs(dh) <= 180 ? dh : (dh > 180 ? dh - 360 : dh + 360)
            avgHp = abs(h1p - h2p) <= 180 ? (h1p + h2p) / 2 : (h1p + h2p < 360 ? (h1p + h2p + 360) / 2 : (h1p + h2p - 360) / 2)
        }
        let dHp = 2 * sqrt(C1p * C2p) * sin(dhp * .pi / 360)
        let T = 1 - 0.17 * cos((avgHp - 30) * .pi / 180)
            + 0.24 * cos(2 * avgHp * .pi / 180)
            + 0.32 * cos((3 * avgHp + 6) * .pi / 180)
            - 0.20 * cos((4 * avgHp - 63) * .pi / 180)
        let SL = 1 + (0.015 * pow(avgL - 50, 2)) / sqrt(20 + pow(avgL - 50, 2))
        let SC = 1 + 0.045 * avgCp
        let SH = 1 + 0.015 * avgCp * T
        let dTheta = 30 * exp(-pow((avgHp - 275) / 25, 2))
        let avgCp7 = pow(avgCp, 7)
        let RC = 2 * sqrt(avgCp7 / (avgCp7 + pow(25.0, 7)))
        let RT = -RC * sin(2 * dTheta * .pi / 180)
        return sqrt(pow(dLp / SL, 2) + pow(dCp / SC, 2) + pow(dHp / SH, 2) + RT * (dCp / SC) * (dHp / SH))
    }

    // Machado 2009 severity=1.0 CVD simulation matrices in linear RGB.
    let matrices: [(String, [[Double]]?, Double)] = [
        ("normal", nil, 18.0),
        ("protan", [[0.152286, 1.052583, -0.204868], [0.114503, 0.786281, 0.099216], [-0.003882, -0.048116, 1.051998]], 11.5),
        ("deutan", [[0.367322, 0.860646, -0.227968], [0.280085, 0.672501, 0.047413], [-0.011820, 0.042940, 0.968881]], 9.4),
        ("tritan", [[1.255528, -0.076749, -0.178779], [-0.078411, 0.930809, 0.147602], [0.004733, 0.691367, 0.303900]], 8.5),
    ]

    let all = ModelFamily.allCases.filter { $0 != .other }
    // Every palette gives every model a color of its own.
    for palette in Palette.allCases {
        #expect(Set(all.map { palette.hex($0) }).count == all.count)
    }
    let families = ModelFamily.swatches

    for palette in [Palette.lagoon, Palette.orchid] {
        let lins = families.map { linRGB(palette.hex($0)) }
        for (mode, matrix, threshold) in matrices {
            let labs = lins.map { rgb in lab(matrix.map { m in matmul(m, rgb) } ?? rgb) }
            for i in 0..<labs.count {
                for j in (i + 1)..<labs.count {
                    let d = deltaE2000(labs[i], labs[j])
                    #expect(d >= threshold, "\(palette.name) \(mode) pair (\(families[i].name), \(families[j].name)) dE2000=\(d) < \(threshold)")
                }
            }
        }
    }
}

@Test func dashboardLoaderAggregatesCodexIntoGPTFamily() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let now = Date(timeIntervalSince1970: 1_774_008_000) // 2026-03-20T12:00:00Z
    let today = DayKey.string(for: now, calendar: cal)

    let prices = PriceTable(prices: [
        .claude: ["claude-sonnet-4-6": ModelPrice(input: 3, output: 15)],
        .codex: ["gpt-5.4": ModelPrice(input: 2.5, output: 15, cacheRead: 0.25)],
    ], fetchedAt: now)
    let usage = [
        DailyUsage(day: today, provider: .claude, model: "claude-sonnet-4-6", tokens: TokenCounts(input: 1000, output: 500)),
        DailyUsage(day: today, provider: .codex, model: "gpt-5.4", tokens: TokenCounts(input: 2000, output: 1000, cacheRead: 4000)),
    ]
    let stats = [
        DailyStat(day: today, provider: .codex, model: "gpt-5.4", key: StatKey.hourTokens(10), value: 7000),
        DailyStat(day: today, provider: .codex, model: "gpt-5.4", key: StatKey.tool("shell"), value: 3),
        DailyStat(day: today, provider: .codex, model: "gpt-5.4", key: StatKey.linesAdded, value: 42),
    ]

    let data = DashboardLoader.build(usage: usage, stats: stats, prices: prices, range: .week, now: now, calendar: cal)
    let gpt = data.days.last?.models[.gpt]
    #expect(gpt != nil)
    #expect(gpt?.tokens == 7000)
    #expect(gpt?.toolCalls == 3)
    #expect(gpt?.linesAdded == 42)
    #expect(gpt?.hours[10] == 7000)
    #expect(abs((gpt?.cost ?? 0) - 0.021) < 1e-9)
    #expect(data.days.last?.models[.sonnet]?.tokens == 1500)
    #expect(!data.hasUnpriced)
}

@Test @MainActor func codexApiKeyOnlyAndFileLoginSettingsCopy() {
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let (problem, wait) = UsageModel.explain(ProviderError.apiKeyOnly, now: now)
    #expect(problem.reason == .apiKeyOnly)
    #expect(problem.glanceLabel(now: now) == "API key")
    #expect(problem.settingsDetail(for: .codex, now: now) == "An API key has no limits to show.")
    #expect(!problem.canRetry(now: now))
    #expect(wait >= 300)

    let signedOutCodex = ReadingProblem(.signedOut).settingsDetail(for: .codex, now: now)
    #expect(signedOutCodex.contains("auth.json"))
}

@MainActor @Test func oneProviderShowsItsFiveHoursAndWeekSideBySide() {
    let now = parseISODate("2026-12-11T12:00:00Z")!
    let samples = Snapshot.sampleGauges(now)
    var claude = samples[0]
    claude.week.used = 0.8
    claude.week.runsOutAt = now + 2 * 86400

    // One provider with both windows splits into a pair; no sentence on top because the week is in view.
    let pair = Dial.make([claude])
    #expect(pair.count == 2 && Dial.arePair(pair))
    #expect(pair.map(\.window) == [.fiveHour, .week])
    #expect(pair.allSatisfy { $0.inView })
    #expect(GlanceView.headline([claude], now: now).isEmpty)
    #expect(GlanceView.size(for: [claude], notchHeight: 32) == CGSize(width: 340, height: GlanceView.narrowPlainHeight))
    #expect(GlanceView.width(for: [claude], notch: CGSize(width: 200, height: 32)) == 352)
    #expect(GlanceView.width(for: [claude], notch: CGSize(width: 185, height: 6)) == 300)
    // It's coral when it won't last, but still says when it resets. VoiceOver can't see coral, so it hears the forecast.
    #expect(pair[1].status(pointed: nil, now: now).hasPrefix("Resets in "))
    #expect(pair[1].warns(pointed: nil))
    #expect(GaugeColumn.spoken(pair[1], now: now).contains("runs out in 2 days") && !GaugeColumn.spoken(pair[0], now: now).contains("runs out"))

    // A provider that lacks a week or lacks five hours gets only the one gauge it has.
    var fiveHourOnly = claude
    fiveHourOnly.windows = [.fiveHour]
    let only5 = Dial.make([fiveHourOnly])
    #expect(only5.count == 1 && !Dial.arePair(only5) && only5[0].window == .fiveHour)
    #expect(GlanceView.width(for: [fiveHourOnly], notch: CGSize(width: 185, height: 6)) == 228)

    var weekOnly = claude
    weekOnly.windows = [.week]
    let onlyWeek = Dial.make([weekOnly])
    #expect(onlyWeek.count == 1 && !Dial.arePair(onlyWeek) && onlyWeek[0].window == .week)
    #expect(onlyWeek[0].status(pointed: nil, now: now).hasPrefix("Resets in ") && onlyWeek[0].warns(pointed: nil))

    // Two providers use the narrow panel; three stay at 400 pt.
    let multi = Dial.make([claude, samples[1]])
    #expect(multi.count == 2 && !Dial.arePair(multi))
    #expect(multi.allSatisfy { $0.window == nil && !$0.inView })
    #expect(!GlanceView.headline([claude, samples[1]], now: now).isEmpty)
    #expect(GlanceView.width(for: [claude, samples[1]]) == 340)
    #expect(GlanceView.width(for: samples) == GlanceView.width)

    // VoiceOver speaks each dial's own window, includes Claude-in-Antigravity only on its week, and names problems cleanly.
    let antigravityPair = Dial.make([samples[2]])
    #expect(!GaugeColumn.spoken(antigravityPair[0]).contains("Claude"))
    #expect(GaugeColumn.spoken(antigravityPair[1]).contains("Claude 50% of its week"))
    let signedOut = makeGauge(problem: ReadingProblem(.signedOut))
    #expect(GaugeColumn.spoken(Dial.make([signedOut])[0]) == "Sign in")
    #expect(!signedOut.warns(week: false, inView: true))

    // LimitCache derives windows from whichever limits a snapshot actually contains.
    var cache = LimitCache()
    cache.snapshots[.claude] = ProviderSnapshot(provider: .claude, plan: nil, windows: [
        LimitWindow(id: "session", title: "5-hour", usedPercent: 20, resetsAt: now + 3600, durationSeconds: 5 * 3600),
    ], fetchedAt: now)
    let fromCache = cache.gauges(now: now).first { $0.id == "claude" }
    #expect(fromCache?.windows == [.fiveHour])
}

@MainActor @Test func hitAreasMatchOneProviderPairsAndMultipleWidths() {
    let now = Date()
    let samples = Snapshot.sampleGauges(now)
    let claude = samples[0]
    let narrow = GlanceView.width(for: [claude])
    let middle: CGFloat = 100
    let pairLeft = (narrow - 2 * GaugeRow.pairPitch) / 2
    let pairRight = pairLeft + 2 * GaugeRow.pairPitch

    // Pair hit-testing covers both dials and excludes the side margins and bar.
    #expect(GlanceView.gauge(at: CGPoint(x: pairLeft - 1, y: middle), gauges: [claude], width: narrow) == nil)
    #expect(GlanceView.gauge(at: CGPoint(x: pairLeft + 1, y: middle), gauges: [claude], width: narrow)?.id == "claude")
    #expect(GlanceView.gauge(at: CGPoint(x: narrow / 2, y: middle), gauges: [claude], width: narrow)?.id == "claude")
    #expect(GlanceView.gauge(at: CGPoint(x: pairRight - 1, y: middle), gauges: [claude], width: narrow)?.id == "claude")
    #expect(GlanceView.gauge(at: CGPoint(x: pairRight + 1, y: middle), gauges: [claude], width: narrow) == nil)
    #expect(GlanceView.gauge(at: CGPoint(x: narrow / 2, y: GlanceView.narrowPlainHeight + 1), gauges: [claude], width: narrow) == nil)

    // Pointing at a one-provider dial reveals its models only when that window has history.
    #expect(GlanceView.pointed(at: CGPoint(x: pairLeft + 40, y: middle), gauges: [claude], width: narrow) == "claude.fiveHour")
    #expect(GlanceView.pointed(at: CGPoint(x: pairRight - 40, y: middle), gauges: [claude], width: narrow) == "claude.week")
    #expect(GlanceShell.pointed(atPanel: CGPoint(x: pairRight - 40 + GlanceShell.flare, y: middle), gauges: [claude], width: narrow) == "claude.week")

    var noHistory = claude
    noHistory.parts = []
    noHistory.weekParts = []
    #expect(GlanceView.pointed(at: CGPoint(x: pairLeft + 40, y: middle), gauges: [noHistory], width: narrow) == nil)
    #expect(GlanceView.pointed(at: CGPoint(x: pairRight - 40, y: middle), gauges: [noHistory], width: narrow) == nil)

    var singleWindow = samples[1]
    singleWindow.windows = [.fiveHour]
    let mixed = [claude, singleWindow]
    let mixedWidth = GlanceView.width(for: mixed)
    #expect(GlanceView.pointed(at: CGPoint(x: 80, y: middle), gauges: mixed, width: mixedWidth) == "claude")
    #expect(GlanceView.pointed(at: CGPoint(x: mixedWidth - 80, y: middle), gauges: mixed, width: mixedWidth) == nil)
    #expect(GlanceView.gauge(at: CGPoint(x: mixedWidth - 80, y: middle), gauges: mixed, width: mixedWidth)?.id == "gemini")

    // Only the graphic reacts. Its name, its time and the gap to the next one don't, but still belong to the gauge.
    for x in [80, mixedWidth - 80] {
        #expect(GlanceView.pointed(at: CGPoint(x: x, y: 30), gauges: mixed, width: mixedWidth) == nil)
        #expect(GlanceView.gauge(at: CGPoint(x: x, y: 30), gauges: mixed, width: mixedWidth) != nil)
    }
    #expect(GlanceView.pointed(at: CGPoint(x: mixedWidth / 2 - 4, y: middle), gauges: mixed, width: mixedWidth) == nil)
    #expect(GlanceView.pointed(at: CGPoint(x: pairLeft + 67, y: 30), gauges: [claude], width: narrow) == nil)

    // Top bar targets match the icon Dashboard button in narrow mode and the text button in wide mode.
    let iconRange = GlanceView.dashboardRange(width: narrow, isNarrow: true)
    #expect(GlanceView.target(at: CGPoint(x: (iconRange.lowerBound + iconRange.upperBound) / 2, y: 16), width: narrow, notchHeight: 32, isNarrow: true) == .dashboard)
    #expect(GlanceView.target(at: CGPoint(x: narrow - 70, y: 16), width: narrow, notchHeight: 32, isNarrow: true) == .none)
    #expect(GlanceView.target(at: CGPoint(x: 25, y: 16), width: narrow, notchHeight: 32, isNarrow: true) == .quit)
    #expect(GlanceView.target(at: CGPoint(x: 53, y: 16), width: narrow, notchHeight: 32, isNarrow: true) == .settings)
}

@MainActor @Test func oneProviderPartsFormatAndEstimateOnlyForSingleProvider() async throws {
    // Added logins in Preferences would turn the model split off.
    try await withSettings {
        let prefs = Preferences.shared
        prefs.isTemporary = true
        let saved = (prefs.shownGauges, prefs.hiddenGauges, prefs.gaugeOrder, prefs.accounts, prefs.groupsAccounts)
        (prefs.shownGauges, prefs.hiddenGauges, prefs.gaugeOrder, prefs.accounts, prefs.groupsAccounts) = ([], [], [], [], false)
        defer { (prefs.shownGauges, prefs.hiddenGauges, prefs.gaugeOrder, prefs.accounts, prefs.groupsAccounts) = saved }

        #expect(Gauge.Part.summary([.init(family: .opus, share: 1)]) == "All Opus")
        #expect(Gauge.Part.summary([.init(family: .sonnet, share: 0.28), .init(family: .opus, share: 0.62), .init(family: .fable, share: 0.10)]) == "Opus 62% · Sonnet 28% · Fable 10%")
        #expect(Gauge.Part.summary([.init(family: .opus, share: 0.99), .init(family: .fable, share: 0.01)]) == "All Opus")
        #expect(Gauge.Part.summary([]) == "")

        // Cost-weighted parts estimation from hourly stats.
        let cal = gmt()
        let now = parseISODate("2026-12-11T12:00:00Z")!
        let session = LimitWindow(id: "session", title: "5-hour", usedPercent: 50, resetsAt: now + 3600, durationSeconds: 5 * 3600)
        let rows = [
            usage("2026-12-11", "claude-opus-5-5", input: 1_000_000),   // $5
            usage("2026-12-11", "claude-sonnet-5-5", input: 1_000_000), // $3
        ]
        let stats = [
            stat("2026-12-11", "\(StatKey.hourTokensPrefix)10", 1_000_000, model: "claude-opus-5-5"),
            stat("2026-12-11", "\(StatKey.hourTokensPrefix)11", 1_000_000, model: "claude-sonnet-5-5"),
        ]
        let parts = DashboardLoader.parts(rows, stats: stats, prices: prices, window: session, now: now, calendar: cal)
        #expect(parts.count == 2)
        #expect(parts[0].family == .opus && abs(parts[0].share - 5.0 / 8.0) < 0.01)
        #expect(parts[1].family == .sonnet && abs(parts[1].share - 3.0 / 8.0) < 0.01)

        // UsageModel.estimateParts skips work when two or more providers are visible, and runs when only one is.
        let liveSession = LimitWindow(id: "session", title: "5-hour", usedPercent: 50, resetsAt: Date() + 3600, durationSeconds: 5 * 3600)
        actor Counter { var calls = 0; func bump() { calls += 1 } }
        let counter = Counter()

        var twoCache = LimitCache()
        twoCache.detected = [.claude, .antigravity]
        twoCache.snapshots[.claude] = ProviderSnapshot(provider: .claude, plan: nil, windows: [liveSession], fetchedAt: Date())
        twoCache.snapshots[.antigravity] = ProviderSnapshot(provider: .antigravity, plan: nil, windows: [liveSession], fetchedAt: Date())
        let twoModel = UsageModel(
            limits: twoCache,
            makeProviders: { _, _ in [] },
            loadParts: { _, _ in await counter.bump(); return ["claude.session": parts] })
        await twoModel.estimateParts()
        #expect(await counter.calls == 0)

        var oneCache = LimitCache()
        oneCache.detected = [.claude]
        oneCache.snapshots[.claude] = ProviderSnapshot(provider: .claude, plan: nil, windows: [liveSession], fetchedAt: Date())
        let oneModel = UsageModel(
            limits: oneCache,
            makeProviders: { _, _ in [] },
            loadParts: { _, _ in await counter.bump(); return ["claude.session": parts] })
        await oneModel.estimateParts()
        #expect(await counter.calls == 1)
        #expect(oneModel.visibleGauges.first?.parts == parts)
    }
}

@MainActor @Test func greetingFollowsOneProviderRuleAndMatchesAppKitPixels() throws {
    let prefs = Preferences.shared
    prefs.isTemporary = true
    prefs.palette = .makers
    let claude = Snapshot.sampleGauges(Date())[0]

    // One provider: 5h white, week in supplier color.
    let cols = Greeting.columns(for: [claude])
    #expect(cols.count == 2)
    #expect(cols[0].hex == nil && cols[1].hex == claude.accent)

    // Three providers: 3 white columns.
    let multiCols = Greeting.columns(for: Snapshot.sampleGauges(Date()))
    #expect(multiCols.count == 3 && multiCols.allSatisfy { $0.hex == nil })

    // AppKit GreetingPanelView matches SwiftUI Greeting for one provider too.
    let notch = CGSize(width: 185, height: 32)
    let state = GlanceState()
    state.notch = notch
    state.content = Greeting.size
    state.isGreeting = true
    state.isOpen = true
    let swiftUIView = GlanceShell(model: UsageModel(showing: [claude]), state: state)
        .frame(width: Greeting.size.width + 2 * GlanceShell.flare, height: Greeting.size.height + notch.height)
        .environment(\.isSnapshot, true)
        .environment(\.colorScheme, .dark)
    let renderer = ImageRenderer(content: swiftUIView)
    renderer.scale = 2
    let swiftUIImg = try #require(renderer.cgImage)

    let panelView = GreetingPanelView(gauges: [claude], notch: notch, backingScale: 2)
    panelView.setOpen(true, animated: false)
    let appKitImg = try #require(panelView.renderCGImage(scale: 2))
    #expect(swiftUIImg.width == appKitImg.width && swiftUIImg.height == appKitImg.height)

    // Compare rendered pixels.
    let w = swiftUIImg.width, h = swiftUIImg.height
    func rgba(_ cg: CGImage) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return data
    }
    let a = rgba(swiftUIImg), b = rgba(appKitImg)
    var sum = 0
    for i in 0..<a.count { sum += abs(Int(a[i]) - Int(b[i])) }
    let mae = Double(sum) / Double(a.count)
    #expect(mae < 0.5, "One-provider AppKit greeting diverged from SwiftUI: MAE=\(mae)")
}

@Test func heatGridDetectsSingleModel() {
    let day = Date(timeIntervalSince1970: 1_700_000_000)
    var opus = Activity(cost: 5, tokens: 1000)
    opus.hours[10] = 1000
    var sonnet = Activity(cost: 2, tokens: 500)
    sonnet.hours[11] = 500

    let single = HeatGrid.Matrix(days: [DashboardData.Day(date: day, weekday: 0, models: [.opus: opus])], only: nil)
    #expect(single.singleFamily == .opus)

    let multi = HeatGrid.Matrix(days: [DashboardData.Day(date: day, weekday: 0, models: [.opus: opus, .sonnet: sonnet])], only: nil)
    #expect(multi.singleFamily == nil)

    let empty = HeatGrid.Matrix(days: [DashboardData.Day(date: day, weekday: 0)], only: nil)
    #expect(empty.singleFamily == nil)
}

@MainActor @Test func monthlyProvidersHeadlineAlertsAndGrokCostsWorkCleanly() async throws {
    let cal = gmt()
    let now = parseISODate("2026-12-12T12:00:00Z")!
    let monthEnd = parseISODate("2027-01-01T00:00:00Z")!
    let monthLen = 31 * 86400

    // 1. Copilot Paid -> "Month", .week semantics, calendar-month alert text.
    var cache = LimitCache()
    cache.snapshots[.copilot] = ProviderSnapshot(
        provider: .copilot, plan: "Pro",
        windows: [LimitWindow(id: "premium", title: "Premium", usedPercent: 75, resetsAt: monthEnd, durationSeconds: monthLen)],
        fetchedAt: monthEnd - 15 * 86400)
    // Re-evaluate near middle of month where pace is ~51%, used is 75%, runsOut before monthEnd.
    let copilotGauge = try #require(cache.gauges(now: now, shown: ["copilot"]).first)
    #expect(copilotGauge.windows == [.week])
    #expect(copilotGauge.week.windowLabel == "Month")
    let copilotAlert = try #require(Alerts.due([copilotGauge], sent: [:]).first)
    let copilotText = Alerts.text(for: copilotAlert.0, now: now, calendar: cal)
    #expect(copilotText.title.contains("runs out on "))
    #expect(copilotText.body.contains("75% of the monthly limit is used. It resets on "))

    // 2. Copilot Free -> two monthly windows ("Chat" + "Completions"), both keep .week semantics for Alerts and Headline.
    cache.snapshots[.copilot] = ProviderSnapshot(
        provider: .copilot, plan: "Free",
        windows: [
            LimitWindow(id: "chat", title: "Chat", usedPercent: 80, resetsAt: monthEnd, durationSeconds: monthLen),
            LimitWindow(id: "completions", title: "Completions", usedPercent: 20, resetsAt: monthEnd, durationSeconds: monthLen),
        ],
        fetchedAt: now)
    let freeGauge = try #require(cache.gauges(now: now, shown: ["copilot"]).first)
    #expect(freeGauge.windows == [.fiveHour, .week])
    #expect(freeGauge.fiveHour.windowLabel == "Chat" && freeGauge.fiveHour.window == .week)
    #expect(freeGauge.week.windowLabel == "Completions" && freeGauge.week.window == .week)
    #expect(Alerts.due([freeGauge], sent: [:]).map(\.0.id) == ["copilot.chat"])
    let freeHeadline = Headline.make([freeGauge], now: now)
    #expect(freeHeadline.subject == "Copilot's chat")

    // 3. Cursor -> "Month" main window, ignoring Auto / API models for main gauge slots.
    cache.snapshots[.cursor] = ProviderSnapshot(
        provider: .cursor, plan: "Pro",
        windows: [
            LimitWindow(id: "monthly", title: "Billing cycle", usedPercent: 40, resetsAt: monthEnd, durationSeconds: 30 * 86400),
            LimitWindow(id: "monthly-auto", title: "Auto", usedPercent: 10, resetsAt: monthEnd, durationSeconds: 30 * 86400, isModelSpecific: true),
        ],
        fetchedAt: now)
    let cursorGauge = try #require(cache.gauges(now: now, shown: ["cursor"]).first)
    #expect(cursorGauge.windows == [.week] && cursorGauge.week.windowLabel == "Month")

    // 3b. Unbounded Grok "credits" window (durationSeconds == nil) keeps long-window (.week) semantics.
    cache.snapshots[.grok] = ProviderSnapshot(
        provider: .grok, plan: "SuperGrok",
        windows: [LimitWindow(id: "credits", title: "Credits", usedPercent: 55, resetsAt: nil, durationSeconds: nil)],
        fetchedAt: now)
    let grokGauge = try #require(cache.gauges(now: now, shown: ["grok"]).first { $0.id == "grok" })
    #expect(grokGauge.windows == [.week] && grokGauge.week.windowLabel == "Limit")

    // 4. Grok reported costs in PriceTable and DashboardLoader.
    let grokRow = DailyUsage(
        day: "2026-12-11", provider: .grok, model: "grok-4.7-build-fast",
        tokens: TokenCounts(input: 1000, output: 200), reportedCost: 0.42, hasUnpricedTokens: false)
    #expect(prices.cost(grokRow) == 0.42)
    let built = DashboardLoader.build(usage: [grokRow], stats: [], prices: prices, range: .week, now: now, calendar: cal)
    #expect(!built.hasUnpriced)
    #expect(abs((built.days.first { DayKey.string(for: $0.date, calendar: cal) == "2026-12-11" }?.models[.grok]?.cost ?? 0) - 0.42) < 0.0001)

    let partialGrok = DailyUsage(
        day: "2026-12-11", provider: .grok, model: "grok-4.7-build-fast",
        tokens: TokenCounts(input: 1000, output: 200), reportedCost: 0.10, hasUnpricedTokens: true)
    #expect(DashboardLoader.build(usage: [partialGrok], stats: [], prices: prices, range: .week, now: now, calendar: cal).hasUnpriced)

    // 5. allowCursorKeychain opts Cursor in, clears Consent problem, and triggers a forced refresh.
    try await withSettings {
        let prefs = Preferences.shared
        prefs.isTemporary = true
        let saved = (prefs.shownGauges, prefs.hiddenGauges)
        (prefs.shownGauges, prefs.hiddenGauges) = ([], [])
        defer { (prefs.shownGauges, prefs.hiddenGauges) = saved }
        var consentCache = LimitCache()
        consentCache.detected = [.cursor]
        consentCache.problems[.cursor] = ReadingProblem(.needsConsent, detail: "encrypted login")
        final class FetchFlag: @unchecked Sendable { var called = false }
        let fetched = FetchFlag()
        let model = UsageModel(limits: consentCache, makeProviders: { _, _ in
            let opted = Preferences.shared.shownGauges.contains("cursor")
            return [(StubUsageProvider(id: .cursor, configured: true) {
                if opted { fetched.called = true }
                throw ProviderError.loginExpired
            }, 60)]
        })
        model.allowCursorKeychain()
        #expect(Preferences.shared.shownGauges.contains("cursor"))
        #expect(model.problems[.cursor] == nil)
        for _ in 0..<200 where !fetched.called { try await Task.sleep(for: .milliseconds(10)) }
        #expect(fetched.called)
    }
}

/// Where the graphics are drawn has to be where they react: the lit and unlit tiles are the only thing that reaches
/// their top and bottom, and everything under them is text.
@MainActor @Test func graphicsReactWhereTheyAreDrawn() {
    let samples = Snapshot.sampleGauges(Date())
    let wide = GlanceView.width(for: samples), column = (wide - 2 * GlanceView.padding) / 3
    for i in 0..<3 {
        let x = GlanceView.padding + (CGFloat(i) + 0.5) * column
        #expect(GlanceView.isOnGraphic(CGPoint(x: x, y: 156), gauges: samples, width: wide))
        #expect(GlanceView.isOnGraphic(CGPoint(x: x, y: 52), gauges: samples, width: wide))
        #expect(!GlanceView.isOnGraphic(CGPoint(x: x, y: 157), gauges: samples, width: wide))
        #expect(!GlanceView.isOnGraphic(CGPoint(x: x, y: 51), gauges: samples, width: wide))
        #expect(!GlanceView.isOnGraphic(CGPoint(x: x + 56, y: 100), gauges: samples, width: wide))
    }
    // Three above two.
    let five = (1...5).map { makeGauge(id: $0 == 1 ? "claude" : "claude-\($0)", name: "C\($0)") }
    let rows = DialGrid.rowHeight + DialGrid.rowGap, text = DialGrid.bottom + 10
    for (index, x, up) in [(0, wide / 2 - DialGrid.pitch, rows), (2, wide / 2 + DialGrid.pitch, rows), (3, wide / 2 - DialGrid.pitch / 2, 0), (4, wide / 2 + DialGrid.pitch / 2, 0)] {
        let top = DialGrid.bottom + DialGrid.rowHeight + up
        #expect(GlanceView.pointed(at: CGPoint(x: x, y: top - 1), gauges: five, width: wide) == five[index].id)
        #expect(GlanceView.pointed(at: CGPoint(x: x, y: top - GaugeGraphic.size + 1), gauges: five, width: wide) == five[index].id)
        #expect(GlanceView.pointed(at: CGPoint(x: x, y: text + up), gauges: five, width: wide) == nil)
        #expect(GlanceView.dial(at: CGPoint(x: x, y: text + up), gauges: five, width: wide)?.gauge.id == five[index].id)
    }
}

@MainActor @Test func onlyTheNotchOpensAClosingGlance() {
    let closed = CGRect(x: 663, y: 950, width: 185, height: 32)
    #expect(NotchController.isOnNotch(CGPoint(x: 755, y: 982), closed: closed))
    #expect(NotchController.isOnNotch(CGPoint(x: 663, y: 950), closed: closed))
    // Where the open panel was: beside the notch, over the menu bar, and under it.
    for point in [CGPoint(x: 600, y: 970), CGPoint(x: 900, y: 982), CGPoint(x: 755, y: 900)] {
        #expect(!NotchController.isOnNotch(point, closed: closed))
        #expect(!NotchController.comesBack(point, closed: closed, bar: 32, isClosing: true))
    }
    // Still open, it stays for a pointer that slipped off below the menu bar, not for one beside the notch.
    #expect(NotchController.comesBack(CGPoint(x: 600, y: 900), closed: closed, bar: 32, isClosing: false))
    #expect(!NotchController.comesBack(CGPoint(x: 600, y: 970), closed: closed, bar: 32, isClosing: false))
    for isClosing in [true, false] { #expect(NotchController.comesBack(CGPoint(x: 755, y: 982), closed: closed, bar: 32, isClosing: isClosing)) }
    // On its way along the menu bar, or there to stay.
    #expect(NotchController.isCrossing(from: CGPoint(x: 670, y: 980), to: CGPoint(x: 710, y: 978)))
    #expect(NotchController.isCrossing(from: CGPoint(x: 840, y: 980), to: CGPoint(x: 800, y: 980)))
    #expect(!NotchController.isCrossing(from: CGPoint(x: 750, y: 960), to: CGPoint(x: 760, y: 982)))
}

@MainActor @Test func droppedPalettesBecomeTokyoNight() throws {
    let name = "palette-\(UUID().uuidString)", store = try #require(UserDefaults(suiteName: name))
    defer { store.removePersistentDomain(forName: name) }
    #expect(Preferences(store: store).palette == .makers)
    for dropped in ["catppuccin", "apple"] {
        store.set(dropped, forKey: "palette")
        #expect(Preferences(store: store).palette == .tokyoNight)
    }
    store.set("lagoon", forKey: "palette")
    #expect(Preferences(store: store).palette == .lagoon)
}

/// The first and last columns and rows with anything drawn in them, at twice the size.
@MainActor private func ink(_ view: some View) throws -> [Int] {
    let renderer = ImageRenderer(content: view.foregroundStyle(.white).padding(20))
    renderer.scale = 2
    let image = try #require(renderer.cgImage), width = image.width, height = image.height
    var pixels = [UInt8](repeating: 0, count: width * height)
    let context = try #require(CGContext(
        data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let lit = pixels.indices.filter { pixels[$0] > 60 }
    let columns = lit.map { $0 % width }, rows = lit.map { $0 / width }
    return [width, height, try #require(columns.min()), try #require(columns.max()), try #require(rows.min()), try #require(rows.max())]
}

@MainActor @Test func aRollingNumberSettlesWhereItStands() throws {
    for text in ["62%", "100%", "$774.11", "$7,067.69", "1.7B"] {
        let digits = text.reversed().compactMap(\.wholeNumberValue).map(Double.init)
        func number(_ off: Double) -> some View {
            Odometer(text: text, font: .figure(42), digits: Steps(digits.map { $0 == 9 ? $0 - off : $0 + off }))
        }
        let resting = try ink(number(0)), rolling = try ink(number(0.002))
        for (a, b) in zip(resting, rolling) { #expect(abs(a - b) <= 1, "\(text): \(resting) \(rolling)") }
    }
}

@MainActor @Observable private final class ChangingNumber { var text = "62%" }
private struct ChangingNumberView: View {
    var number: ChangingNumber
    /// Inside another animation, as in the glance.
    var body: some View {
        VStack { RollingText(number.text, font: .figure(42)).foregroundStyle(.white) }
            .animation(.easeOut(duration: 0.22), value: number.text).padding(20).background(.black)
    }
}

/// Digits only ever slide: swapping one view for another would fade them instead. The window never goes on screen.
@MainActor @Test func aNumberSlidesWithoutFading() async throws {
    let number = ChangingNumber(), host = NSHostingView(rootView: ChangingNumberView(number: number))
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    func frame() throws -> [UInt8] {
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let drawn = try #require(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: drawn.width * drawn.height)
        let context = try #require(CGContext(
            data: &pixels, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: drawn.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
        return pixels
    }
    try await Task.sleep(for: .milliseconds(50))
    let before = try frame()
    number.text = "25%"
    func opacities(_ layer: CALayer) -> [Float] { [layer.opacity] + (layer.sublayers ?? []).flatMap(opacities) }
    var between: [[UInt8]] = []
    let start = ContinuousClock.now
    while ContinuousClock.now - start < .milliseconds(500) {
        try await Task.sleep(for: .milliseconds(12))
        let next = try frame()
        if next != before, next != between.last { between.append(next) }
        #expect(try #require(host.layer.map(opacities)).allSatisfy { $0 == 0 || $0 == 1 })
    }
    #expect(between.count > 3)
}

/// The accounts to add slide out of "Add" to the left, the nearest first, and all six fit on the row. The window never goes on screen.
@MainActor @Test func accountsToAddSlideOutOfTheButton() throws {
    let choices = [ProviderID.claude, .codex, .gemini, .antigravity, .copilot, .grok].map { AddRow.Choice(provider: $0, name: $0.displayName, label: $0.displayName) {} }
    let width = 496
    /// The columns with something bright in them, with the row this far open.
    func lit(_ progress: Double) throws -> [Int] {
        let host = NSHostingView(rootView: AddRow(choices: choices, progress: progress) {}.foregroundStyle(.white).frame(width: CGFloat(width)).background(.black))
        host.frame = CGRect(x: 0, y: 0, width: width, height: 36)
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let drawn = try #require(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: width * 36)
        let context = try #require(CGContext(
            data: &pixels, width: width, height: 36, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(drawn, in: CGRect(x: 0, y: 0, width: width, height: 36))
        return (0 ..< width).filter { x in (0 ..< 36).contains { pixels[$0 * width + x] > 50 } }
    }
    let closed = try lit(0), early = try lit(0.4), later = try lit(0.7), open = try lit(1)
    // The words on the left and the button on the right, and nothing between them.
    #expect(closed.contains { $0 < 90 } && !closed.contains { (110 ..< 430).contains($0) })
    let edges = try [early, later, open].map { try #require($0.first) }
    print("left edges: \(edges)")
    #expect(edges[0] > edges[1] && edges[1] > edges[2])
    // None is cut off.
    #expect(edges[2] >= 1)
}
