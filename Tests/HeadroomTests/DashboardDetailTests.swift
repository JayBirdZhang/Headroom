import Foundation
import Testing
@testable import Headroom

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
