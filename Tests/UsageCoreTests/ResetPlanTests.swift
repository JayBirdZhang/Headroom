import Foundation
import Testing
@testable import UsageCore

// What a five-hour window is worth, and what can still be used before the week resets. All made up.

private let hour: TimeInterval = 3600
private let start = Date(timeIntervalSinceReferenceDate: 820_000_000)

private func reading(
    _ at: Date, session: Double?, sessionResets: Date?, week: Double?, weekResets: Date?, plan: String? = "Max 20x"
) -> ProviderSnapshot {
    var windows: [LimitWindow] = []
    if let session { windows.append(LimitWindow(id: "session", title: "5-hour", usedPercent: session, resetsAt: sessionResets, durationSeconds: 18000)) }
    if let week { windows.append(LimitWindow(id: "weekly", title: "Weekly", usedPercent: week, resetsAt: weekResets, durationSeconds: 604800)) }
    // A model's own week never counts.
    windows.append(LimitWindow(id: "opus-weekly", title: "Opus Weekly", usedPercent: 99, resetsAt: weekResets, durationSeconds: 604800, isModelSpecific: true))
    return ProviderSnapshot(provider: .claude, plan: plan, windows: windows, fetchedAt: at)
}

/// Windows one after another, each used from 0 to `session` in four hours, taking `week` points with it.
private func learned(
    _ windows: [(session: Double, week: Double)], plan: String? = "Max 20x", from: Date = start, into old: WindowHistory = WindowHistory()
) -> WindowHistory {
    var history = old
    var week = 0.0
    for (i, window) in windows.enumerated() {
        let opens = from + Double(i) * 6 * hour, resets = opens + 5 * hour, weekResets = from + 7 * 24 * hour
        history.add(reading(opens + 60, session: 0, sessionResets: resets, week: week, weekResets: weekResets, plan: plan))
        week += window.week
        history.add(reading(opens + 60 + 4 * hour, session: window.session, sessionResets: resets + 1, week: week, weekResets: weekResets - 1, plan: plan))
    }
    return history
}

private let sevenPoints = learned([(100, 7), (100, 7)])
/// When the made-up plans below are asked about.
private let now = start + 6 * 24 * hour

private func plan(
    _ session: Double?, resetsIn: TimeInterval?, week: Double?, weekResetsIn: TimeInterval, history: WindowHistory = sevenPoints,
    plan: String? = "Max 20x", age: TimeInterval = 0
) -> ResetPlan? {
    ResetPlan(
        reading(now - age, session: session, sessionResets: resetsIn.map { now + $0 }, week: week, weekResets: now + weekResetsIn, plan: plan),
        history: history, now: now)
}

private func isClose(_ a: Double?, _ b: Double, within: Double = 0.01) -> Bool { a.map { abs($0 - b) < within } ?? false }

// MARK: What a window is worth

@Test func aWindowsWorthIsMeasured() {
    #expect(sevenPoints.samples.count == 2)
    #expect(isClose(sevenPoints.windowWorth(plan: "Max 20x"), 7))
    // Half windows say as much about a whole one.
    #expect(isClose(learned([(50, 6), (50, 6)]).windowWorth(plan: "Max 20x"), 12))
}

@Test func tooFewReadingsSayNothing() {
    #expect(WindowHistory().windowWorth(plan: nil) == nil)
    // One reading of a window, or a week that moved by a rounding step or two.
    var once = WindowHistory()
    once.add(reading(start, session: 40, sessionResets: start + hour, week: 30, weekResets: start + 48 * hour))
    #expect(once.windowWorth(plan: "Max 20x") == nil)
    #expect(learned([(20, 1)]).windowWorth(plan: "Max 20x") == nil)
    #expect(learned([(30, 2), (30, 2)]).windowWorth(plan: "Max 20x") == nil)
    #expect(learned([(60, 0), (60, 0)]).windowWorth(plan: "Max 20x") == nil)
}

@Test func theOddRoundingStepEvensOut() {
    // 7% a window, read in whole steps.
    #expect(isClose(learned([(40, 3), (60, 4), (50, 3), (50, 4)]).windowWorth(plan: "Max 20x"), 7))
}

@Test func aChangedPlanStartsOver() {
    let changed = learned([(20, 5)], plan: "Pro", from: start + 48 * hour, into: sevenPoints)
    #expect(isClose(changed.windowWorth(plan: "Pro"), 25))
    // Going back to the old plan doesn't bring its old windows back.
    #expect(changed.windowWorth(plan: "Max 20x") == nil)
    #expect(plan(0, resetsIn: hour, week: 50, weekResetsIn: 5 * hour, history: sevenPoints, plan: "Pro") == nil)
}

@Test func limitsThatChangeUnderTheSamePlanFollowTheNewestWindows() {
    let changed = learned([(80, 16)], from: start + 48 * hour, into: sevenPoints)
    #expect(isClose(changed.windowWorth(plan: "Max 20x"), 20))
}

@Test func aPlanThatChangesInsideAWindowIsAnotherSample() {
    var history = WindowHistory()
    let resets = start + 5 * hour, week = start + 48 * hour
    history.add(reading(start, session: 10, sessionResets: resets, week: 10, weekResets: week, plan: "Pro"))
    history.add(reading(start + hour, session: 60, sessionResets: resets, week: 20, weekResets: week, plan: "Pro"))
    history.add(reading(start + 2 * hour, session: 60, sessionResets: resets, week: 20, weekResets: week, plan: "Max 5x"))
    history.add(reading(start + 3 * hour, session: 80, sessionResets: resets, week: 25, weekResets: week, plan: "Max 5x"))
    #expect(history.samples.count == 2)
    #expect(isClose(history.windowWorth(plan: "Max 5x"), 25))
}

@Test func aFallingPercentageOrANewWeekIsAnotherSample() {
    var history = WindowHistory()
    let resets = start + 5 * hour
    history.add(reading(start, session: 10, sessionResets: resets, week: 80, weekResets: start + hour))
    history.add(reading(start + 1800, session: 40, sessionResets: resets, week: 84, weekResets: start + hour))
    // The week reset inside the window.
    history.add(reading(start + 2 * hour, session: 60, sessionResets: resets, week: 1, weekResets: start + 169 * hour))
    history.add(reading(start + 3 * hour, session: 90, sessionResets: resets, week: 5, weekResets: start + 169 * hour))
    #expect(history.samples.map(\.week) == [4, 4])
    // The five hours were given back early.
    history.add(reading(start + 4 * hour, session: 0, sessionResets: resets, week: 5, weekResets: start + 169 * hour))
    #expect(history.samples.count == 3)
}

@Test func aFullWindowStopsCounting() {
    var history = WindowHistory()
    let resets = start + 5 * hour, week = start + 48 * hour
    history.add(reading(start, session: 0, sessionResets: resets, week: 10, weekResets: week))
    history.add(reading(start + hour, session: 100, sessionResets: resets, week: 18, weekResets: week))
    history.add(reading(start + 2 * hour, session: 100, sessionResets: resets, week: 25, weekResets: week))
    #expect(isClose(history.windowWorth(plan: "Max 20x"), 8))
}

@Test func theHistoryStaysSmall() throws {
    var history = WindowHistory()
    for i in 0..<60 { history = learned([(50, 4)], from: start + Double(i) * 6 * hour, into: history) }
    #expect(history.samples.count == WindowHistory.limit)
    #expect(try JSONEncoder().encode(history).count < 8000)
    // A reset that keeps sliding while nothing is used leaves one sample behind.
    var idle = WindowHistory()
    for i in 0..<30 {
        let at = start + Double(i) * hour
        idle.add(reading(at, session: 0, sessionResets: at + 5 * hour, week: 10, weekResets: start + 160 * hour))
    }
    #expect(idle.samples.count == 1)
    // A month away, and the old ones go.
    let later = learned([(50, 4)], from: start + 90 * 24 * hour, into: history)
    #expect(later.samples.count == 1)
}

// MARK: What can still be used

@Test func theFiveHoursAreWhatHoldsYouBack() throws {
    // 24% of the week left. The current window has 43% to go, and then there's 4 hr 10 min before the week resets.
    let plan = try #require(plan(57, resetsIn: 2.5 * hour, week: 76, weekResetsIn: 2.5 * hour + 4 * hour + 600))
    #expect(plan.heldBackBy == .fiveHours)
    #expect(plan.weekLeft == 24)
    #expect(plan.windows == 2)
    #expect(isClose(plan.usable, 10, within: 0.05))
    #expect(isClose(plan.lost, 14, within: 0.05))
}

@Test func theWeekIsWhatHoldsYouBack() throws {
    let plan = try #require(plan(20, resetsIn: 3 * hour, week: 88, weekResetsIn: 20 * hour))
    #expect(plan.heldBackBy == .week)
    #expect(plan.usable == 12)
    #expect(plan.lost == 0)
}

@Test func fullWindowsAndTheLastPartOfOne() throws {
    // An hour of this one, two whole ones, and one cut off after 2 hours. 25% an hour is the fastest seen.
    let plan = try #require(plan(80, resetsIn: hour, week: 10, weekResetsIn: 13 * hour))
    #expect(plan.windows == 4)
    #expect(isClose(plan.usable, (20 + 200 + 50) * 0.07))
}

@Test func theWeekResetsInsideTheCurrentWindow() throws {
    let plan = try #require(plan(10, resetsIn: 4 * hour, week: 60, weekResetsIn: 2 * hour))
    #expect(plan.windows == 1)
    // 90% of the window is left, but two hours can only get through 50% of it.
    #expect(isClose(plan.usable, 3.5))
}

@Test func aUsedUpWindowIsWaitedOut() throws {
    let plan = try #require(plan(100, resetsIn: 2 * hour, week: 60, weekResetsIn: 7 * hour))
    #expect(plan.windows == 1)
    #expect(isClose(plan.usable, 7))
    #expect(usedUpUntilTheWeekResets?.usable == 0)
}

/// Nothing can be used any more, so there's nothing to bring up.
private let usedUpUntilTheWeekResets = plan(100, resetsIn: 3 * hour, week: 60, weekResetsIn: 2 * hour)

@Test func aWindowThatHasNotStartedIsAllThere() {
    #expect(isClose(plan(0, resetsIn: nil, week: 60, weekResetsIn: 5 * hour)?.usable, 7))
    // It ended since the reading.
    #expect(isClose(plan(90, resetsIn: -60, week: 60, weekResetsIn: 5 * hour, age: 300)?.usable, 7))
}

/// Claude's answer has no five-hour limit at all while it's empty. What was learned before still counts.
@Test func anEmptyFiveHourLimitLeftOutByClaudeIsAllThere() throws {
    let usage = try ClaudeUsageAPI.decodeUsage(Data(#"{"five_hour":null,"seven_day":{"utilization":60,"resets_at":"2027-01-07T12:00:00Z"}}"#.utf8))
    let resets = try #require(usage.sevenDay?.resetsAt.flatMap(parseISODate))
    let at = resets - 5 * hour
    let idle = ClaudeUsageAPI.snapshot(from: usage, plan: "Max 20x", now: at)
    #expect(idle.windows.map(\.id) == ["weekly"])
    var history = learned([(100, 7), (100, 7)], from: at - 24 * hour)
    history.add(idle)
    #expect(history.samples.count == 2)
    #expect(isClose(ResetPlan(idle, history: history, now: at)?.usable, 7))
    #expect(ResetPlan(idle, history: WindowHistory(), now: at) == nil)
    // Only Claude does that. For another app, no five-hour limit means there isn't one.
    var other = idle
    other.provider = .codex
    #expect(ResetPlan(other, history: history, now: at) == nil)
}

@Test func nothingRatherThanAGuess() {
    #expect(plan(10, resetsIn: hour, week: nil, weekResetsIn: 5 * hour) == nil)
    #expect(plan(10, resetsIn: hour, week: 60, weekResetsIn: 5 * hour, history: WindowHistory()) == nil)
    #expect(plan(10, resetsIn: hour, week: 60, weekResetsIn: -60) == nil)
    #expect(plan(10, resetsIn: hour, week: 100, weekResetsIn: 5 * hour) == nil)
    #expect(plan(10, resetsIn: hour, week: 60, weekResetsIn: 5 * hour, age: 3600) == nil)
}

@Test func itDoesNotMatterHowFarOffTheResetIs() throws {
    let plan = try #require(plan(10, resetsIn: hour, week: 40, weekResetsIn: 6 * 24 * hour))
    #expect(plan.usable == 60)
    #expect(plan.lost == 0)
}

@Test func aWindowThatHasBarelyStartedKeepsWhatIsKnown() {
    // Whole steps: one good window, then a small one that alone could mean anything.
    #expect(isClose(learned([(26, 4), (8, 1)]).windowWorth(plan: "Max 20x"), 4.0 / 26 * 100))
    #expect(learned([(8, 1)]).windowWorth(plan: "Max 20x") == nil)
}

@Test func exactSharesNeedLessUse() {
    // Not in whole steps, so half a point of the week is enough to measure by.
    #expect(isClose(learned([(12.5, 0.625)]).windowWorth(plan: "Max 20x"), 5))
    // The five hours still are, and 13 of them can't be far off.
    #expect(isClose(learned([(13, 0.624)]).windowWorth(plan: "Max 20x"), 4.8))
}
