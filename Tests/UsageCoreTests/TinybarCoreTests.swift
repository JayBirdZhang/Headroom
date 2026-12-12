import Foundation
@testable import UsageCore
import Testing

// MARK: Pricing

@Test func pricesCachedAndUnknownModels() throws {
    let json = Data(#"{"anthropic":{"models":{"claude-opus-4":{"cost":{"input":2,"output":10,"cache_read":0.2}}}}}"#.utf8)
    let table = try PriceTable.parse(json, fetchedAt: nil)
    let cost = table.cost(provider: .claude, model: "claude-opus-4", tokens: TokenCounts(input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000))
    #expect(abs((cost ?? 0) - 12.2) < 1e-9)
    #expect(table.cost(provider: .claude, model: "unknown-model", tokens: TokenCounts(input: 1)) == nil)
}

@Test func summaryMarksUnpriced() throws {
    let table = try PriceTable.parse(Data(#"{"anthropic":{"models":{"claude-opus-4":{"cost":{"input":1,"output":1}}}}}"#.utf8), fetchedAt: nil)
    let today = DayKey.string(for: Date())
    let rows = [
        DailyUsage(day: today, provider: .claude, model: "claude-opus-4", tokens: TokenCounts(input: 1_000_000)),
        DailyUsage(day: today, provider: .claude, model: "mystery", tokens: TokenCounts(input: 5)),
    ]
    let s = UsageSummary.build(rows: rows, range: .today, prices: table)
    #expect(s.hasUnpriced)
    #expect(s.cost == 1)
}

// MARK: Run-out forecast

private func fiveHour(used: Double, elapsedHours: Double, asOf: Date) -> LimitWindow {
    LimitWindow(
        id: "session", title: "5-hour", usedPercent: used,
        resetsAt: asOf.addingTimeInterval((5 - elapsedHours) * 3600), durationSeconds: 5 * 3600)
}

@Test func runOutFollowsTheWindowsAveragePace() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    // 50% in 2h: 25% an hour, so the other 50% lasts 2h, an hour before the reset.
    let fast = fiveHour(used: 50, elapsedHours: 2, asOf: now)
    #expect(fast.runOutTime(asOf: now) == now.addingTimeInterval(2 * 3600))
    #expect(fast.runsOutBeforeReset(now.addingTimeInterval(2 * 3600)))
    // 30% in 2h: 70% left needs 4h 40m, after the reset in 3h. Still forecast, so it's known to last.
    let slow = fiveHour(used: 30, elapsedHours: 2, asOf: now)
    let slowRunOut = now.addingTimeInterval(70.0 / 15 * 3600)
    #expect(slow.runOutTime(asOf: now) == slowRunOut)
    #expect(!slow.runsOutBeforeReset(slowRunOut))
}

@Test func reserveIsTheShareOfTheWindowPassedMinusTheShareUsed() throws {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    // 30% used with 40% of the window gone.
    let slow = try #require(fiveHour(used: 30, elapsedHours: 2, asOf: now).reservePercent(asOf: now))
    #expect(abs(slow - 10) < 0.001)
    // Runs out before the reset, or can't be forecast: nothing in reserve.
    #expect(fiveHour(used: 50, elapsedHours: 2, asOf: now).reservePercent(asOf: now) == nil)
    #expect(fiveHour(used: 0, elapsedHours: 2, asOf: now).reservePercent(asOf: now) == nil)
    #expect(fiveHour(used: 1, elapsedHours: 10.0 / 60, asOf: now).reservePercent(asOf: now) == nil)
    // Only a reserve that rounds to at least 1% is worth naming.
    #expect(Format.reserve(33.07) == "33% in reserve")
    #expect(Format.reserve(0.5) == "1% in reserve")
    #expect(Format.reserve(0.4) == nil)
}

@Test func paceShowsAsTimeToSpareAndAnEvenPaceMark() throws {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    // 30% used with 40% of a 5-hour window gone: 10% of 5 hours to spare.
    let slow = fiveHour(used: 30, elapsedHours: 2, asOf: now)
    #expect(abs(try #require(slow.evenPacePercent(asOf: now)) - 40) < 0.001)
    #expect(abs(try #require(slow.reserveSeconds(asOf: now)) - 1800) < 0.001)
    #expect(Format.spare(1800) == "30m to spare")
    #expect(Format.spare(2 * 86400 + 9 * 3600 + 120) == "2d 9h to spare")
    // Over pace: the mark stays, nothing to spare.
    let fast = fiveHour(used: 50, elapsedHours: 2, asOf: now)
    #expect(fast.evenPacePercent(asOf: now) != nil)
    #expect(fast.reserveSeconds(asOf: now) == nil)
    // No forecast, no mark: untouched, or too early in the window.
    #expect(fiveHour(used: 0, elapsedHours: 2, asOf: now).evenPacePercent(asOf: now) == nil)
    #expect(fiveHour(used: 1, elapsedHours: 10.0 / 60, asOf: now).evenPacePercent(asOf: now) == nil)
}

@Test func noRunOutWhenItCantBeForecast() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    // Too early: 10 minutes is under 5% of the window, however fast it went.
    #expect(fiveHour(used: 20, elapsedHours: 10.0 / 60, asOf: now).runOutTime(asOf: now) == nil)
    // Untouched, used up, or a reset time that doesn't fit the window.
    #expect(fiveHour(used: 0, elapsedHours: 2, asOf: now).runOutTime(asOf: now) == nil)
    #expect(fiveHour(used: 100, elapsedHours: 2, asOf: now).runOutTime(asOf: now) == nil)
    #expect(fiveHour(used: 50, elapsedHours: 6, asOf: now).runOutTime(asOf: now) == nil)
    var noDuration = fiveHour(used: 90, elapsedHours: 2, asOf: now)
    noDuration.durationSeconds = nil
    #expect(noDuration.runOutTime(asOf: now) == nil)
}

@Test func firstRunOutPicksTheEarliestWindowThatBinds() {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let weekly = LimitWindow(
        id: "weekly", title: "Weekly", usedPercent: 60,
        resetsAt: now.addingTimeInterval(4 * 86400), durationSeconds: 7 * 86400)  // runs out in 2d
    let session = fiveHour(used: 75, elapsedHours: 3, asOf: now)  // runs out in 1h, resets in 2h
    var opus = session
    opus.id = "opus"
    opus.usedPercent = 90  // runs out in 20m, but model-specific
    opus.isModelSpecific = true
    var ending = fiveHour(used: 90, elapsedHours: 4.75, asOf: now)  // runs out in 32m, but resets in 15m
    ending.id = "ending"
    let snapshot = ProviderSnapshot(
        provider: .claude, plan: nil, windows: [weekly, session, opus, ending], fetchedAt: now)
    #expect(snapshot.firstRunOut()?.window.id == "opus")
    #expect(snapshot.firstRunOut(includeModelSpecific: false)?.window.id == "session")
    #expect(snapshot.firstRunOut(includeModelSpecific: false)?.at == now.addingTimeInterval(3600))
}

@Test func parsesLogTimestampsWithoutAFormatter() throws {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    for raw in ["2026-10-15T07:52:26.877Z", "2024-02-29T23:59:59.001Z", "1999-12-31T00:00:00.5Z"] {
        #expect(parseUTCTimestamp(raw) == formatter.date(from: raw))
    }
    #expect(parseUTCTimestamp("2026-10-15T07:52:26Z") == ISO8601DateFormatter().date(from: "2026-10-15T07:52:26Z"))
    #expect(parseUTCTimestamp("2026-10-15T07:52:26+02:00") == nil)
    #expect(parseISODate("2026-10-15T07:52:26+02:00") != nil)
}
