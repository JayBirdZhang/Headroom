import Foundation
import UsageCore

/// Turns the saved daily totals into what the views show.
enum DashboardLoader {
    private static let pricing = PricingService()
    private static let hourTokensPrefixBytes = StatKey.hourTokensPrefix.utf8.count

    /// nil only if the history store can't be opened.
    static func load(_ range: DashboardRange) async -> DashboardData? {
        guard let store = openStore() else { return nil }
        let since = DayKey.daysAgo(range.rawValue - 1)
        guard let usage = try? await store.daily(since: since), let stats = try? await store.stats(since: since) else { return nil }
        if usage.isEmpty { return empty(range: range) }
        return build(usage: usage, stats: stats, prices: await pricing.refreshIfNeeded(), range: range)
    }

    static func empty(range: DashboardRange, now: Date = Date(), calendar: Calendar = .current) -> DashboardData {
        let today = calendar.startOfDay(for: now)
        let days = (0..<range.rawValue).compactMap { i in
            calendar.date(byAdding: .day, value: i - range.rawValue + 1, to: today).map {
                DashboardData.Day(date: $0, weekday: (calendar.component(.weekday, from: $0) + 5) % 7)
            }
        }
        return DashboardData(range: range, days: days)
    }

    private static func openStore() -> UsageStore? {
        let path = ProcessInfo.processInfo.environment["HEADROOM_DB"].map { URL(fileURLWithPath: $0) }
        return try? path.map { try UsageStore(path: $0) } ?? UsageStore()
    }

    private static func parseHourTokensKey(_ key: String) -> Int? {
        guard key.hasPrefix(StatKey.hourTokensPrefix) else { return nil }
        let utf8 = key.utf8
        var i = utf8.index(utf8.startIndex, offsetBy: hourTokensPrefixBytes)
        guard i < utf8.endIndex else { return nil }
        let b0 = utf8[i]
        guard b0 >= 0x30, b0 <= 0x39 else { return nil }
        var hour = Int(b0 - 0x30)
        utf8.formIndex(after: &i)
        if i < utf8.endIndex {
            let b1 = utf8[i]
            guard b1 >= 0x30, b1 <= 0x39 else { return nil }
            hour = hour * 10 + Int(b1 - 0x30)
            utf8.formIndex(after: &i)
            guard i == utf8.endIndex else { return nil }
        }
        return hour < 24 ? hour : nil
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

        struct PriceKey: Hashable { var provider: ProviderID; var model: String }
        var familyCache: [String: ModelFamily] = [:]
        familyCache.reserveCapacity(16)
        var priceCache: [PriceKey: ModelPrice?] = [:]
        priceCache.reserveCapacity(16)

        @inline(__always)
        func family(for model: String) -> ModelFamily {
            if let hit = familyCache[model] { return hit }
            let f = ModelFamily(model: model)
            familyCache[model] = f
            return f
        }

        // Track hourly token totals per (dayIndex, provider) and models that already have hours,
        // avoiding withEveryHour's full-array copy and nested dictionaries.
        let dayCount = data.days.count
        let slotStride = 4 // claude=0, antigravity=1, gemini=2, codex=3
        @inline(__always)
        func providerSlot(_ p: ProviderID) -> Int {
            switch p {
            case .claude: 0
            case .antigravity: 1
            case .gemini: 2
            case .codex: 3
            }
        }
        var busyMatrix = HourMatrix()
        var busySlotToRow = [Int](repeating: -1, count: dayCount * slotStride)
        var knownModels: [Int: Set<String>] = [:]
        var nonZeroUsage: [(dayIndex: Int, providerSlot: Int, model: String, family: ModelFamily, totalTokens: Int64)] = []
        nonZeroUsage.reserveCapacity(usage.count)

        var lastDay = ""
        var lastDayIdx: Int? = nil
        @inline(__always)
        func dayIndex(for day: String) -> Int? {
            if day == lastDay { return lastDayIdx }
            lastDay = day
            let idx = index[day]
            lastDayIdx = idx
            return idx
        }

        for row in usage {
            guard let i = dayIndex(for: row.day), !row.tokens.isZero else { continue }
            let pk = PriceKey(provider: row.provider, model: row.model)
            let modelPrice: ModelPrice?
            if let cached = priceCache[pk] {
                modelPrice = cached
            } else {
                let resolved = prices.price(provider: row.provider, model: row.model)
                priceCache[pk] = resolved
                modelPrice = resolved
            }
            let cost = modelPrice?.cost(row.tokens, long: row.long)
            if cost == nil { data.hasUnpriced = true }
            let fam = family(for: row.model)
            data.days[i].models[fam, default: Activity()]
                .addUsage(cost: cost ?? 0, tokens: Double(row.tokens.total))
            nonZeroUsage.append((i, providerSlot(row.provider), row.model, fam, row.tokens.total))
        }

        lastDay = ""
        lastDayIdx = nil
        for stat in stats {
            guard let i = dayIndex(for: stat.day) else { continue }
            if let hour = parseHourTokensKey(stat.key) {
                let fam = family(for: stat.model)
                data.days[i].models[fam, default: Activity()].hours[hour] += Double(stat.value)
                if stat.value > 0 {
                    let slot = i * slotStride + providerSlot(stat.provider)
                    let row = busySlotToRow[slot] >= 0 ? busySlotToRow[slot] : {
                        let r = busyMatrix.appendRow()
                        busySlotToRow[slot] = r
                        return r
                    }()
                    busyMatrix.add(Double(stat.value), row: row, hour: hour)
                    knownModels[slot, default: []].insert(stat.model)
                }
            } else if stat.key.hasPrefix(StatKey.toolPrefix) {
                let fam = family(for: stat.model)
                data.days[i].models[fam, default: Activity()].toolCalls += Int(stat.value)
            } else if stat.key == StatKey.agentMillis {
                let fam = family(for: stat.model)
                data.days[i].models[fam, default: Activity()].agentSeconds += Double(stat.value) / 1000
            } else if stat.key == StatKey.linesAdded {
                let fam = family(for: stat.model)
                data.days[i].models[fam, default: Activity()].linesAdded += Int(stat.value)
            } else if stat.key == StatKey.linesRemoved {
                let fam = family(for: stat.model)
                data.days[i].models[fam, default: Activity()].linesRemoved += Int(stat.value)
            }
        }

        // Spread models with tokens but no hourly stats (e.g. Claude advisor calls) across the hours
        // their provider was busy that day, matching withEveryHour's rounding exactly.
        for item in nonZeroUsage {
            let slot = item.dayIndex * slotStride + item.providerSlot
            let row = busySlotToRow[slot]
            guard row >= 0 else { continue }
            if knownModels[slot]?.contains(item.model) == true { continue }
            let total = busyMatrix.sums[row]
            guard total > 0 else { continue }
            let tokensDouble = Double(item.totalTokens)
            busyMatrix.forEachNonZeroHour(in: row) { h, hourValue in
                let spread = Int64((tokensDouble * hourValue / total).rounded())
                data.days[item.dayIndex].models[item.family, default: Activity()].hours[h] += Double(spread)
            }
        }
        return data
    }

    /// Flat 24-Double-per-row matrix so neither window weights nor per-model hourly token counts
    /// allocate a dictionary per day/model or copy 24-Double structs by value.
    private struct HourMatrix {
        private var values: [Double] = []
        private(set) var sums: [Double] = []
        private var masks: [UInt32] = []

        mutating func appendRow() -> Int {
            let row = sums.count
            values.append(contentsOf: repeatElement(0.0, count: 24))
            sums.append(0)
            masks.append(0)
            return row
        }

        mutating func add(_ value: Double, row: Int, hour: Int) {
            values[row * 24 + hour] += value
            sums[row] += value
            masks[row] |= (UInt32(1) << UInt32(hour))
        }

        func forEachNonZeroHour(in row: Int, _ body: (Int, Double) -> Void) {
            var mask = masks[row]
            let base = row * 24
            while mask != 0 {
                let h = mask.trailingZeroBitCount
                body(h, values[base + h])
                mask &= mask &- 1
            }
        }
    }
}

private extension Activity {
    mutating func addUsage(cost: Double, tokens: Double) {
        self.cost += cost
        self.tokens += tokens
    }
}
