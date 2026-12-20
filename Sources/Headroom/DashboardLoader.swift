import Foundation
import UsageCore

/// Turns the saved daily totals into what the views show.
enum DashboardLoader {
    private static let pricing = PricingService()
    private static let hourTokensPrefixBytes = StatKey.hourTokensPrefix.utf8.count

    /// Asks for new prices when the saved ones are a day old. Returns whether there are any.
    static func refreshPrices() async -> Bool {
        guard await pricing.isDue() else { return false }
        let before = await pricing.current().fetchedAt
        return await pricing.refreshIfNeeded().fetchedAt != before
    }

    /// With the prices there are: a download never holds up the dashboard. nil only if the history store can't be opened.
    static func load(_ range: DashboardRange, accounts: [Account] = []) async -> DashboardData? {
        let main = HistoryImport.mainStoreURL
        guard let store = try? UsageStore(path: main) else { return nil }
        let since = DayKey.daysAgo(range.rawValue - 1)
        guard var usage = try? await store.daily(since: since), var stats = try? await store.stats(since: since) else { return nil }
        let fm = FileManager.default
        for account in accounts {
            let path = UsageStore.accountPath(account.id, beside: main)
            guard fm.fileExists(atPath: path.path), let accountStore = try? UsageStore(path: path) else { continue }
            if let moreUsage = try? await accountStore.daily(since: since),
               let moreStats = try? await accountStore.stats(since: since)
            {
                usage.append(contentsOf: moreUsage)
                stats.append(contentsOf: moreStats)
            }
        }
        if usage.isEmpty { return empty(range: range) }
        return build(usage: usage, stats: stats, prices: await pricing.current(), range: range)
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
        try? UsageStore(path: HistoryImport.mainStoreURL)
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
        let slotStride = 7 // ProviderID.allCases.count
        @inline(__always)
        func providerSlot(_ p: ProviderID) -> Int {
            switch p {
            case .claude: 0
            case .antigravity: 1
            case .gemini: 2
            case .codex: 3
            case .cursor: 4
            case .copilot: 5
            case .grok: 6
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
            let cost: Double?
            if row.provider == .grok {
                cost = row.reportedCost
                if row.hasUnpricedTokens || cost == nil { data.hasUnpriced = true }
            } else {
                let pk = PriceKey(provider: row.provider, model: row.model)
                let modelPrice: ModelPrice?
                if let cached = priceCache[pk] {
                    modelPrice = cached
                } else {
                    let resolved = prices.price(provider: row.provider, model: row.model)
                    priceCache[pk] = resolved
                    modelPrice = resolved
                }
                cost = modelPrice?.cost(row.tokens, long: row.long)
                if cost == nil { data.hasUnpriced = true }
            }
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

    /// An estimate for one provider's windows: the limits themselves only report one percentage, so this
    /// weighs what ran on this Mac during each window by estimated hourly cost. Keyed like "claude.session".
    static func parts(
        of snapshot: ProviderSnapshot, source: LimitCache.Source,
        now: Date = Date(), calendar: Calendar = .current
    ) async -> [String: [Gauge.Part]] {
        guard source.provider != .gemini, source.provider != .cursor, source.provider != .copilot else { return [:] }
        let windows = snapshot.windows.filter { !$0.isModelSpecific }
        guard let first = windows.compactMap({ Self.range(of: $0, now: now)?.lowerBound }).min(),
              let store = openStore()
        else { return [:] }
        let since = DayKey.string(for: first, calendar: calendar)
        guard let rows = try? await store.daily(since: since, provider: source.provider),
              let stats = try? await store.stats(since: since, provider: source.provider, keyPrefix: StatKey.hourTokensPrefix),
              !rows.isEmpty, !stats.isEmpty
        else { return [:] }
        let prices = await pricing.current()
        let hourTokens = buildHourTokens(withEveryHour(stats, usage: rows))
        var result: [String: [Gauge.Part]] = [:]
        for window in windows {
            let split = parts(rows, hourTokens: hourTokens, prices: prices, window: window, now: now, calendar: calendar)
            if !split.isEmpty { result["\(source.id).\(window.id)"] = split }
        }
        return result
    }

    static func parts(
        _ rows: [DailyUsage], stats: [DailyStat], prices: PriceTable,
        window: LimitWindow?, now: Date = Date(), calendar: Calendar = .current
    ) -> [Gauge.Part] {
        guard Self.range(of: window, now: now) != nil, !rows.isEmpty, !stats.isEmpty else { return [] }
        return parts(rows, hourTokens: buildHourTokens(withEveryHour(stats, usage: rows)), prices: prices, window: window, now: now, calendar: calendar)
    }

    private static func range(of window: LimitWindow?, now: Date) -> Range<Date>? {
        guard let window, let resets = window.resetsAt, resets > now,
              let length = window.durationSeconds, length > 0
        else { return nil }
        return resets.addingTimeInterval(-TimeInterval(length))..<resets
    }

    /// Spreads models with tokens but no hourly stats (e.g. Claude advisor calls) over the hours the provider was busy.
    private static func withEveryHour(_ stats: [DailyStat], usage: [DailyUsage]) -> [DailyStat] {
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

    private struct ModelDay: Hashable {
        var day: String
        var provider: ProviderID
        var model: String
    }

    private struct HourTokens {
        var rows: [ModelDay: Int] = [:]
        var matrix = HourMatrix()
        var isEmpty: Bool { rows.isEmpty }
    }

    private struct WindowWeights {
        var days: [String: Int] = [:]
        var matrix = HourMatrix()
    }

    private static func buildHourTokens(_ expandedStats: [DailyStat]) -> HourTokens {
        var out = HourTokens()
        for stat in expandedStats where stat.value > 0 {
            guard let hour = parseHourTokensKey(stat.key) else { continue }
            let key = ModelDay(day: stat.day, provider: stat.provider, model: stat.model)
            let row = out.rows[key] ?? {
                let r = out.matrix.appendRow()
                out.rows[key] = r
                return r
            }()
            out.matrix.add(Double(stat.value), row: row, hour: hour)
        }
        return out
    }

    private static func windowWeights(for range: Range<Date>, calendar: Calendar) -> WindowWeights {
        var out = WindowWeights()
        var cursor = calendar.dateInterval(of: .hour, for: range.lowerBound)?.start ?? range.lowerBound
        while cursor < range.upperBound {
            let interval = calendar.dateInterval(of: .hour, for: cursor)
            let next = interval.map { $0.end > cursor ? $0.end : cursor.addingTimeInterval(3600) } ?? cursor.addingTimeInterval(3600)
            let from = max(cursor, range.lowerBound)
            let fraction = next.timeIntervalSince(from) / next.timeIntervalSince(cursor)
            let day = DayKey.string(for: cursor, calendar: calendar)
            let hour = calendar.component(.hour, from: cursor)
            if (0..<24).contains(hour) {
                let row = out.days[day] ?? {
                    let r = out.matrix.appendRow()
                    out.days[day] = r
                    return r
                }()
                out.matrix.addCapped(fraction, row: row, hour: hour)
            }
            cursor = next
        }
        return out
    }

    private static func parts(
        _ rows: [DailyUsage], hourTokens: HourTokens, prices: PriceTable,
        window: LimitWindow?, now: Date, calendar: Calendar
    ) -> [Gauge.Part] {
        guard let range = Self.range(of: window, now: now), !rows.isEmpty, !hourTokens.isEmpty else { return [] }
        let weights = windowWeights(for: range, calendar: calendar)
        var costs: [ModelFamily: Double] = [:]
        for row in rows {
            if row.provider == .antigravity, row.model.lowercased().contains("claude") { continue }
            guard let weightRow = weights.days[row.day],
                  let tokenRow = hourTokens.rows[ModelDay(day: row.day, provider: row.provider, model: row.model)]
            else { continue }
            let dayTotal = hourTokens.matrix.sums[tokenRow]
            guard dayTotal > 0, let cost = prices.cost(row), cost > 0 else { continue }
            let windowTokens = hourTokens.matrix.dot(row: tokenRow, with: weights.matrix, otherRow: weightRow)
            guard windowTokens > 0 else { continue }
            costs[ModelFamily(model: row.model), default: 0] += cost * windowTokens / dayTotal
        }
        let total = costs.values.reduce(0, +)
        guard total > 0 else { return [] }
        let kept = ModelFamily.allCases.compactMap { f in costs[f].map { Gauge.Part(family: f, share: $0 / total) } }.filter { $0.share >= 0.02 }
        let keptSum = kept.reduce(0) { $0 + $1.share }
        guard keptSum > 0 else { return [] }
        return kept.map { Gauge.Part(family: $0.family, share: $0.share / keptSum) }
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

        mutating func addCapped(_ fraction: Double, row: Int, hour: Int) {
            let i = row * 24 + hour
            values[i] = min(values[i] + fraction, 1)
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

        func dot(row: Int, with other: HourMatrix, otherRow: Int) -> Double {
            var mask = masks[row] & other.masks[otherRow]
            guard mask != 0 else { return 0 }
            let aBase = row * 24, bBase = otherRow * 24
            var total = 0.0
            while mask != 0 {
                let h = mask.trailingZeroBitCount
                total += values[aBase + h] * other.values[bBase + h]
                mask &= mask &- 1
            }
            return total
        }
    }
}

private extension Activity {
    mutating func addUsage(cost: Double, tokens: Double) {
        self.cost += cost
        self.tokens += tokens
    }
}
