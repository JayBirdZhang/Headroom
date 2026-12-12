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

    /// The stats, plus hours for models that have none. Claude's advisor calls are saved with tokens but
    /// without a time, so they're spread over the hours that provider was busy that day.
    static func withEveryHour(_ stats: [DailyStat], usage: [DailyUsage]) -> [DailyStat] {
        struct Day: Hashable { var day: String, provider: ProviderID }
        var busy: [Day: [String: Double]] = [:], known: [Day: Set<String>] = [:]
        for stat in stats where stat.value > 0 && stat.key.hasPrefix(StatKey.hourTokensPrefix) {
            let day = Day(day: stat.day, provider: stat.provider)
            busy[day, default: [:]][stat.key, default: 0] += Double(stat.value)
            known[day, default: []].insert(stat.model)
        }
        return stats + usage.flatMap { row -> [DailyStat] in
            let day = Day(day: row.day, provider: row.provider)
            guard !row.tokens.isZero, let hours = busy[day], known[day]?.contains(row.model) == false else { return [] }
            let total = hours.values.reduce(0, +)
            return hours.map { DailyStat(day: row.day, provider: row.provider, model: row.model, key: $0, value: Int64((Double(row.tokens.total) * $1 / total).rounded())) }
        }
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
        for stat in withEveryHour(stats, usage: usage) {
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

    /// An estimate: the limits themselves only report one percentage. It weighs what ran on this
    /// Mac during a limit's window by each model's estimated hourly cost. Keyed like the limits: "claude.session".
    static func parts(
        of snapshots: [ProviderID: ProviderSnapshot],
        now: Date = Date(), calendar: Calendar = .current
    ) async -> [String: [Gauge.Part]] {
        guard let store = openStore() else { return [:] }
        let prices = await PricingService().current()
        var result: [String: [Gauge.Part]] = [:]
        for source in LimitCache.sources where source.provider != .gemini {
            let windows = (snapshots[source.provider]?.windows ?? []).filter { ["session", "weekly"].contains($0.id) }
            guard let first = windows.compactMap({ Self.range(of: $0, now: now)?.lowerBound }).min() else { continue }
            let since = DayKey.string(for: first, calendar: calendar)
            guard let rows = try? await store.daily(since: since, provider: source.provider),
                  let stats = try? await store.stats(since: since).filter({ $0.provider == source.provider })
            else { continue }
            for window in windows {
                let split = parts(rows, stats: stats, prices: prices, window: window, now: now, calendar: calendar)
                if !split.isEmpty { result["\(source.id).\(window.id)"] = split }
            }
        }
        return result
    }

    private static func range(of window: LimitWindow?, now: Date) -> Range<Date>? {
        guard let window, let resets = window.resetsAt, resets > now,
              let length = window.durationSeconds, length > 0
        else { return nil }
        return resets.addingTimeInterval(-TimeInterval(length))..<resets
    }

    static func parts(
        _ rows: [DailyUsage], stats: [DailyStat], prices: PriceTable,
        window: LimitWindow?, now: Date = Date(), calendar: Calendar = .current
    ) -> [Gauge.Part] {
        guard let range = Self.range(of: window, now: now) else { return [] }

        struct DayHour: Hashable { var day: String; var hour: Int }
        var weights: [DayHour: Double] = [:]
        var cursor = calendar.dateInterval(of: .hour, for: range.lowerBound)?.start ?? range.lowerBound
        while cursor < range.upperBound {
            let interval = calendar.dateInterval(of: .hour, for: cursor)
            let next = interval.map { $0.end > cursor ? $0.end : cursor.addingTimeInterval(3600) } ?? cursor.addingTimeInterval(3600)
            let from = max(cursor, range.lowerBound)
            let fraction = next.timeIntervalSince(from) / next.timeIntervalSince(cursor)
            let slot = DayHour(day: DayKey.string(for: cursor, calendar: calendar), hour: calendar.component(.hour, from: cursor))
            weights[slot] = min((weights[slot] ?? 0) + fraction, 1)
            cursor = next
        }

        struct ModelDay: Hashable { var day: String; var provider: ProviderID; var model: String }
        var hourTokens: [ModelDay: [Int: Double]] = [:]
        for stat in withEveryHour(stats, usage: rows) where stat.value > 0 && stat.key.hasPrefix(StatKey.hourTokensPrefix) {
            guard let hour = Int(stat.key.dropFirst(StatKey.hourTokensPrefix.count)), (0..<24).contains(hour) else { continue }
            let key = ModelDay(day: stat.day, provider: stat.provider, model: stat.model)
            hourTokens[key, default: [:]][hour, default: 0] += Double(stat.value)
        }

        var costs: [ModelFamily: Double] = [:]
        for row in rows {
            if row.provider == .antigravity, row.model.lowercased().contains("claude") { continue }
            guard let cost = prices.cost(row), cost > 0 else { continue }
            guard let byHour = hourTokens[ModelDay(day: row.day, provider: row.provider, model: row.model)] else { continue }
            let dayTotal = byHour.values.reduce(0, +)
            guard dayTotal > 0 else { continue }
            var windowTokens = 0.0
            for (hour, tokens) in byHour {
                if let weight = weights[DayHour(day: row.day, hour: hour)] {
                    windowTokens += tokens * weight
                }
            }
            guard windowTokens > 0 else { continue }
            costs[ModelFamily(model: row.model), default: 0] += cost * windowTokens / dayTotal
        }

        let total = costs.values.reduce(0, +)
        guard total > 0 else { return [] }
        // Under 2% is less than a pixel.
        return ModelFamily.allCases.compactMap { f in costs[f].map { Gauge.Part(family: f, share: $0 / total) } }.filter { $0.share >= 0.02 }
    }
}
