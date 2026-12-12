import Foundation
import UsageCore

/// Turns the saved daily totals into what the dashboard shows. Every number comes from the same rows,
/// so the chart, the model split and the total always agree.
enum DashboardLoader {
    /// nil until some history has been read.
    static func load(_ range: DashboardRange) async -> DashboardData? {
        let path = ProcessInfo.processInfo.environment["USAGE_CHECKER_DB"].map { URL(fileURLWithPath: $0) }
        guard let store = try? path.map({ try UsageStore(path: $0) }) ?? UsageStore() else { return nil }
        let since = DayKey.daysAgo(range.rawValue - 1)
        guard let usage = try? await store.daily(since: since), let stats = try? await store.stats(since: since),
              !usage.isEmpty else { return nil }
        return build(usage: usage, stats: stats, prices: await PricingService().refreshIfNeeded(), range: range)
    }

    static func build(
        usage: [DailyUsage], stats: [DailyStat], prices: PriceTable, range: DashboardRange,
        now: Date = Date(), calendar: Calendar = .current
    ) -> DashboardData {
        let today = calendar.startOfDay(for: now)
        let dates = (0..<range.rawValue).compactMap { calendar.date(byAdding: .day, value: $0 - range.rawValue + 1, to: today) }
        var days = dates.map { DashboardData.Day(date: $0, cost: [:]) }
        let index = Dictionary(uniqueKeysWithValues: dates.enumerated().map { (DayKey.string(for: $1, calendar: calendar), $0) })

        var totals: [ModelFamily: Double] = [:]
        var unpriced = false
        for row in usage {
            guard let i = index[row.day] else { continue }
            guard let cost = prices.cost(row) else { unpriced = unpriced || !row.tokens.isZero; continue }
            let family = ModelFamily(model: row.model)
            days[i].cost[family, default: 0] += cost
            totals[family, default: 0] += cost
        }

        var heat = Array(repeating: Array(repeating: 0.0, count: 24), count: 7)
        var millis: Int64 = 0, tools: Int64 = 0, lines: Int64 = 0
        for stat in stats {
            guard let i = index[stat.day] else { continue }
            if stat.key.hasPrefix(StatKey.hourTokensPrefix) {
                guard let hour = Int(stat.key.dropFirst(StatKey.hourTokensPrefix.count)), (0..<24).contains(hour) else { continue }
                // Calendar counts Sunday as 1; the grid starts on Monday.
                heat[(calendar.component(.weekday, from: dates[i]) + 5) % 7][hour] += Double(stat.value)
            } else if stat.key.hasPrefix(StatKey.toolPrefix) { tools += stat.value
            } else if stat.key == StatKey.agentMillis { millis += stat.value
            } else if stat.key == StatKey.linesAdded { lines += stat.value }
        }

        return DashboardData(
            totalCost: totals.values.reduce(0, +), days: days,
            shares: ModelFamily.allCases.compactMap { f in totals[f].map { .init(family: f, cost: $0) } }.filter { $0.cost >= 0.005 },
            heat: heat, agentSeconds: Double(millis) / 1000, toolCalls: Int(tools), linesAdded: Int(lines), hasUnpriced: unpriced)
    }
}
