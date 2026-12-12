import Foundation
import UsageCore

/// Turns the saved daily totals into what the views show.
enum DashboardLoader {
    /// nil until some history has been read.
    static func load(_ range: DashboardRange) async -> DashboardData? {
        guard let store = openStore() else { return nil }
        let since = DayKey.daysAgo(range.rawValue - 1)
        guard let usage = try? await store.daily(since: since), let stats = try? await store.stats(since: since),
              !usage.isEmpty else { return nil }
        return build(usage: usage, stats: stats, prices: await PricingService().refreshIfNeeded(), range: range)
    }

    private static func openStore() -> UsageStore? {
        let path = ProcessInfo.processInfo.environment["HEADROOM_DB"].map { URL(fileURLWithPath: $0) }
        return try? path.map { try UsageStore(path: $0) } ?? UsageStore()
    }

    static func build(
        usage: [DailyUsage], stats: [DailyStat], prices: PriceTable, range: DashboardRange,
        now: Date = Date(), calendar: Calendar = .current
    ) -> DashboardData {
        let today = calendar.startOfDay(for: now)
        var data = DashboardData(range: range, days: (0..<range.rawValue).compactMap { i in
            calendar.date(byAdding: .day, value: i - range.rawValue + 1, to: today).map {
                // Calendar counts Sunday as 1; the grid starts on Monday.
                DashboardData.Day(date: $0, weekday: (calendar.component(.weekday, from: $0) + 5) % 7)
            }
        })
        let index = Dictionary(uniqueKeysWithValues: data.days.enumerated().map { (DayKey.string(for: $1.date, calendar: calendar), $0) })

        for row in usage {
            guard let i = index[row.day], !row.tokens.isZero else { continue }
            let cost = prices.cost(row)
            if cost == nil { data.hasUnpriced = true }
            data.days[i].models[ModelFamily(model: row.model), default: Activity()] += Activity(cost: cost ?? 0, tokens: Double(row.tokens.total))
        }
        for stat in stats {
            guard let i = index[stat.day] else { continue }
            var add = Activity()
            if stat.key.hasPrefix(StatKey.hourTokensPrefix) {
                guard let hour = Int(stat.key.dropFirst(StatKey.hourTokensPrefix.count)), (0..<24).contains(hour) else { continue }
                add.hours[hour] = Double(stat.value)
            } else if stat.key.hasPrefix(StatKey.toolPrefix) { add.toolCalls = Int(stat.value)
            } else if stat.key == StatKey.agentMillis { add.agentSeconds = Double(stat.value) / 1000
            } else if stat.key == StatKey.linesAdded { add.linesAdded = Int(stat.value)
            } else if stat.key == StatKey.linesRemoved { add.linesRemoved = Int(stat.value)
            } else { continue }
            data.days[i].models[ModelFamily(model: stat.model), default: Activity()] += add
        }
        return data
    }

    // MARK: Which models used a limit

    /// An estimate: the limits themselves only report one percentage. It knows what ran on this Mac,
    /// by whole days, and weighs models by cost, which is roughly how they count towards a limit.
    static func parts(of snapshots: [ProviderID: ProviderSnapshot]) async -> [String: [Gauge.Part]] {
        guard let store = openStore() else { return [:] }
        let prices = await PricingService().current()
        var result: [String: [Gauge.Part]] = [:]
        for source in LimitCache.sources where source.provider != .gemini {
            guard let window = snapshots[source.provider]?.windows.first(where: { $0.id == source.weekly }),
                  let resets = window.resetsAt, let length = window.durationSeconds,
                  let rows = try? await store.daily(since: DayKey.string(for: resets.addingTimeInterval(-Double(length))), provider: source.provider)
            else { continue }
            result[source.id] = parts(rows.filter { source.provider == .claude || $0.model.contains("claude") == source.isClaude }, prices: prices)
        }
        return result
    }

    static func parts(_ rows: [DailyUsage], prices: PriceTable) -> [Gauge.Part] {
        let costs = rows.reduce(into: [ModelFamily: Double]()) { $0[ModelFamily(model: $1.model), default: 0] += prices.cost($1) ?? 0 }
        let total = costs.values.reduce(0, +)
        guard total > 0 else { return [] }
        // Under 2% is less than a pixel.
        return ModelFamily.allCases.compactMap { f in costs[f].map { Gauge.Part(family: f, share: $0 / total) } }.filter { $0.share >= 0.02 }
    }
}
