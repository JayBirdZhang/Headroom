import Foundation
import Testing
@testable import Headroom
@testable import UsageCore

// The readings each login keeps, and how the glance shows what can still be used. All made up.

private let hour: TimeInterval = 3600
private let start = Date(timeIntervalSinceReferenceDate: 820_000_000)

private func snapshot(_ at: Date, _ session: Double, _ week: Double) -> ProviderSnapshot {
    ProviderSnapshot(provider: .claude, plan: "Max 20x", windows: [
        LimitWindow(id: "session", title: "5-hour", usedPercent: session, resetsAt: start + 5 * hour, durationSeconds: 18000),
        LimitWindow(id: "weekly", title: "Weekly", usedPercent: week, resetsAt: start + 10 * hour, durationSeconds: 604800),
    ], fetchedAt: at)
}

@Test func everyLoginLearnsFromItsOwnReadings() throws {
    var cache = LimitCache()
    let now = start + 4 * hour
    cache.record("claude", snapshot: snapshot(start, 0, 50))
    cache.record("claude", snapshot: snapshot(now, 80, 58))
    cache.record("claude-2", snapshot: snapshot(start, 0, 10))
    cache.record("claude-2", snapshot: snapshot(now, 50, 30))
    cache.record("codex", snapshot: snapshot(now, 50, 30))
    #expect(cache.resetPlan("claude", now: now)?.windowWorth == 10)
    #expect(cache.resetPlan("claude-2", now: now)?.windowWorth == 40)
    #expect(cache.resetPlan("codex", now: now) == nil)
    #expect(cache.resetPlan("grok", now: now) == nil)

    // A failed reading keeps what was learned, and so does a restart.
    cache.record("claude-2", problem: ReadingProblem(.offline))
    var again = try JSONDecoder().decode(LimitCache.self, from: JSONEncoder().encode(cache))
    #expect(again.windowHistory == cache.windowHistory)
    // A removed login's goes with it.
    again.keepAccounts([])
    #expect(Set(again.windowHistory.keys) == ["claude", "codex"])
}

@Test func aDamagedHistoryDoesNotCostTheReadings() throws {
    var cache = LimitCache()
    cache.record("claude", snapshot: snapshot(start, 5, 50))
    var file = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(cache)) as? [String: Any])
    file["windowHistory"] = "?"
    let read = try JSONDecoder().decode(LimitCache.self, from: JSONSerialization.data(withJSONObject: file))
    #expect(read.windowHistory.isEmpty)
    #expect(read.snapshot("claude")?.windows.count == 2)
}

/// Claude and Codex hours before the week resets, once it's known what five hours are worth.
private func lastDay(_ now: Date) -> LimitCache {
    var cache = LimitCache()
    for id in ["claude", "claude-2"] {
        cache.record(id, snapshot: snapshot(start, 0, 50))
        cache.record(id, snapshot: snapshot(now, 80, 58))
    }
    cache.record("codex", snapshot: snapshot(now, 50, 30))
    return cache
}

@Test func whatIsUsableShowsOnlyWhilePointingAtTheWeek() throws {
    let now = start + 4 * hour
    // Two points of this window, then a whole one worth ten.
    let gauges = lastDay(now).gauges(now: now)
    #expect(gauges.map(\.id) == ["claude", "codex"])
    #expect(abs(try #require(gauges[0].usable) - 0.12) < 1e-9)
    #expect(gauges[1].usable == nil)

    // Several apps: pointing at a dial is what turns it to the week.
    let several = Dial.make(gauges)
    #expect(several[0].usable(pointed: nil) == nil)
    #expect(several[0].usable(pointed: "codex") == nil)
    #expect(several[0].usable(pointed: "claude") != nil)

    // One app: its week is always in view, and says nothing until it's pointed at. Its five hours never do.
    let one = Dial.make([gauges[0]])
    #expect(one[1].usable(pointed: nil) == nil)
    #expect(one[0].usable(pointed: one[0].id) == nil)
    #expect(one[1].usable(pointed: one[1].id) != nil)
    #expect(!one[0].reactsToPointing && one[1].reactsToPointing)
}

@Test func whatIsUsableStaysOutOfTheWayOtherwise() throws {
    let now = start + 4 * hour
    var cache = lastDay(now)
    // Days before the reset, it's all that's left.
    var early = snapshot(now, 80, 58)
    early.windows[1].resetsAt = now + 3 * 86400
    cache.snapshots[.claude] = early
    #expect(cache.gauges(now: now)[0].usable == 0.42)
    // Used up.
    early.windows[1].usedPercent = 100
    cache.snapshots[.claude] = early
    #expect(cache.gauges(now: now)[0].usable == nil)
    // An old reading.
    #expect(lastDay(now).gauges(now: now + 2000)[0].usable == nil)
    // A shared dial is a total of weeks that end at different times.
    let account = Account(id: "claude-2", provider: .claude, folder: "/Users/me/.claude-work")
    let all = lastDay(now).gauges(now: now, accounts: [account])
    #expect(all.filter { $0.usable != nil }.map(\.id) == ["claude", "claude-2"])
    let grouped = LimitCache.fitting(all, grouped: true)[0]
    #expect(grouped.usable == nil && grouped.members.allSatisfy { $0.usable != nil })
}

@MainActor @Test func whatIsUsableShowsWhileClaudesFiveHoursAreEmpty() throws {
    // Read again after the window ended, two hours before the week does. Claude leaves the empty one out.
    let now = start + 8 * hour
    var cache = lastDay(start + 4 * hour)
    var idle = snapshot(now, 0, 58)
    idle.windows.removeFirst()
    cache.record("claude", snapshot: idle)
    cache = try JSONDecoder().decode(LimitCache.self, from: JSONEncoder().encode(cache))
    let gauges = cache.gauges(now: now)
    #expect(gauges[0].usable != nil)
    for dials in [Dial.make(gauges), Dial.make([gauges[0]])] {
        #expect(dials[0].usable(pointed: nil) == nil)
        #expect(dials[0].usable(pointed: dials[0].id) != nil)
    }
    // The pointer gets there too, over the first of the two graphics.
    #expect(gauges[0].windows == [.week])
    let width = GlanceView.width(for: gauges), row = width - 2 * GlanceView.padding
    let point = CGPoint(x: GlanceView.padding + row / 4, y: GlanceView.plainHeight(for: gauges) - 40)
    #expect(GlanceView.pointed(at: point, gauges: gauges, width: width) == Dial.make(gauges)[0].id)
}
