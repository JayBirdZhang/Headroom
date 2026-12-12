import Foundation

public enum UsageRange: String, CaseIterable, Sendable, Identifiable {
    case today, week, month

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .today: "Today"
        case .week: "7d"
        case .month: "30d"
        }
    }

    public var days: Int {
        switch self {
        case .today: 1
        case .week: 7
        case .month: 30
        }
    }
}

/// Usage summary for one range.
public struct UsageSummary: Sendable {
    public struct Line: Sendable, Identifiable {
        public var id: String
        public var name: String
        public var tokens: Int64
        /// Theoretical Cost; nil when any part of it is unpriced.
        public var cost: Double?
        /// Tokens per Provider.
        public var byProvider: [ProviderID: Int64]

        public init(name: String, tokens: Int64, cost: Double?, byProvider: [ProviderID: Int64] = [:], id: String? = nil) {
            self.id = id ?? name
            self.name = name
            self.tokens = tokens
            self.cost = cost
            self.byProvider = byProvider
        }
    }

    public struct DayBar: Sendable, Identifiable {
        public var id: String { "\(day)-\(provider.rawValue)" }
        public var day: String
        public var provider: ProviderID
        public var tokens: Int64
    }

    public var range: UsageRange
    public var totalTokens: Int64
    public var cost: Double?
    /// True when some tokens have no known price (cost excludes them).
    public var hasUnpriced: Bool
    public var models: [Line]
    public var days: [DayBar]

    public static func build(
        rows: [DailyUsage], range: UsageRange, prices: PriceTable, now: Date = Date(),
        calendar: Calendar = .current) -> UsageSummary
    {
        let since = DayKey.daysAgo(range.days - 1, from: now, calendar: calendar)
        let today = DayKey.string(for: now, calendar: calendar)
        let rows = rows.filter { $0.day >= since && $0.day <= today }

        var total: Int64 = 0
        var cost = 0.0
        var priced = false
        var unpriced = false
        var models: [String: Acc] = [:]
        var bars: [String: Int64] = [:]

        for r in rows {
            let t = r.tokens.total
            let c = prices.cost(r)
            total += t
            if let c { cost += c; priced = true }
            unpriced = unpriced || c == nil

            models[r.model, default: Acc()].add(r.provider, t, c)
            bars["\(r.day)|\(r.provider.rawValue)", default: 0] += t
        }

        let lines = models.map {
            Line(name: $0.key, tokens: $0.value.tokens, cost: $0.value.cost, byProvider: $0.value.byProvider, id: $0.key)
        }.sorted { ($0.cost ?? -1, $0.tokens) > ($1.cost ?? -1, $1.tokens) }

        return UsageSummary(
            range: range,
            totalTokens: total,
            cost: priced ? cost : nil,
            hasUnpriced: unpriced,
            models: lines,
            days: bars.map { key, tokens in
                let parts = key.split(separator: "|")
                return DayBar(day: String(parts[0]), provider: ProviderID(rawValue: String(parts[1])) ?? .claude, tokens: tokens)
            }.sorted { $0.day < $1.day })
    }

    private struct Acc {
        var tokens: Int64 = 0
        var cost: Double? = 0
        var byProvider: [ProviderID: Int64] = [:]

        mutating func add(_ provider: ProviderID, _ t: Int64, _ c: Double?) {
            tokens += t
            cost = UsageSummary.add(cost, c)
            byProvider[provider, default: 0] += t
        }
    }

    fileprivate static func add(_ a: Double?, _ b: Double?) -> Double? {
        guard let a, let b else { return nil }
        return a + b
    }
}

/// Daily usage broken down by provider and model over a range of N days ending today.
public struct DailyModelUsage: Sendable, Equatable {
    public struct ModelSlice: Sendable, Hashable, Identifiable {
        public var id: String { "\(provider.rawValue):\(model)" }
        public var provider: ProviderID
        public var model: String
        public var tokens: Int64
        /// API cost in USD, or nil if the model has no price.
        public var cost: Double?
        public var hasUnpriced: Bool

        public init(provider: ProviderID, model: String, tokens: Int64, cost: Double?, hasUnpriced: Bool = false) {
            self.provider = provider
            self.model = model
            self.tokens = tokens
            self.cost = cost
            self.hasUnpriced = hasUnpriced
        }
    }

    public struct Day: Sendable, Equatable, Identifiable {
        public var id: String { day }
        public var day: String  // yyyy-MM-dd
        public var models: [ModelSlice]

        public var totalTokens: Int64 { models.reduce(0) { $0 + $1.tokens } }
        public var totalCost: Double? {
            let priced = models.compactMap(\.cost)
            return priced.isEmpty ? nil : priced.reduce(0, +)
        }
        public var hasUnpriced: Bool { models.contains { $0.hasUnpriced || $0.cost == nil } }

        public init(day: String, models: [ModelSlice]) {
            self.day = day
            self.models = models
        }
    }

    /// One entry per day for the N days ending today, oldest first; empty days have no slices.
    public var days: [Day]
    /// Totals per (provider, model) across the range, sorted by cost descending (unpriced last).
    public var totals: [ModelSlice]
    public var totalTokens: Int64
    /// Sum of known API costs across the range, or nil when nothing in the range has a price.
    public var totalCost: Double?
    /// True when any usage in the range came from a model without a price.
    public var hasUnpriced: Bool

    public init(days: [Day], totals: [ModelSlice], totalTokens: Int64, totalCost: Double?, hasUnpriced: Bool) {
        self.days = days
        self.totals = totals
        self.totalTokens = totalTokens
        self.totalCost = totalCost
        self.hasUnpriced = hasUnpriced
    }
}

/// Pure daily-by-model rollup for `count` calendar days ending on `now` (inclusive).
public func dailyUsageByModel(
    _ rows: [DailyUsage],
    prices: PriceTable,
    days count: Int,
    now: Date = Date(),
    calendar: Calendar = .current
) -> DailyModelUsage {
    guard count > 0 else {
        return DailyModelUsage(days: [], totals: [], totalTokens: 0, totalCost: nil, hasUnpriced: false)
    }

    let todayStart = calendar.startOfDay(for: now)
    let dayKeys: [String] = (0..<count).reversed().compactMap { offset in
        calendar.date(byAdding: .day, value: -offset, to: todayStart)
            .map { DayKey.string(for: $0, calendar: calendar) }
    }
    let daySet = Set(dayKeys)

    struct Key: Hashable {
        var provider: ProviderID
        var model: String
    }
    struct Acc {
        var tokens: Int64 = 0
        var cost: Double? = nil
        var hasUnpriced = false

        mutating func add(tokens t: Int64, cost c: Double?) {
            tokens += t
            if let c { cost = (cost ?? 0) + c } else { hasUnpriced = true }
        }
    }

    var perDay: [String: [Key: Acc]] = [:]
    var perModel: [Key: Acc] = [:]
    var totalTokens: Int64 = 0
    var totalCost = 0.0
    var anyPriced = false
    var anyUnpriced = false

    for r in rows where daySet.contains(r.day) && r.tokens.total > 0 {
        let t = r.tokens.total
        let c = prices.cost(r)
        let key = Key(provider: r.provider, model: r.model)
        perDay[r.day, default: [:]][key, default: Acc()].add(tokens: t, cost: c)
        perModel[key, default: Acc()].add(tokens: t, cost: c)
        totalTokens += t
        if let c { totalCost += c; anyPriced = true } else { anyUnpriced = true }
    }

    func byCost(_ a: DailyModelUsage.ModelSlice, _ b: DailyModelUsage.ModelSlice) -> Bool {
        switch (a.cost, b.cost) {
        case let (ac?, bc?) where ac != bc: return ac > bc
        case (_?, nil): return true
        case (nil, _?): return false
        default:
            if a.tokens != b.tokens { return a.tokens > b.tokens }
            if a.provider != b.provider { return a.provider < b.provider }
            return a.model < b.model
        }
    }

    func slices(from map: [Key: Acc]) -> [DailyModelUsage.ModelSlice] {
        map.map { key, acc in
            DailyModelUsage.ModelSlice(
                provider: key.provider, model: key.model,
                tokens: acc.tokens, cost: acc.cost, hasUnpriced: acc.hasUnpriced)
        }.sorted(by: byCost)
    }

    let days = dayKeys.map { day in
        DailyModelUsage.Day(day: day, models: slices(from: perDay[day] ?? [:]))
    }
    let totals = slices(from: perModel)

    return DailyModelUsage(
        days: days,
        totals: totals,
        totalTokens: totalTokens,
        totalCost: anyPriced ? totalCost : nil,
        hasUnpriced: anyUnpriced)
}

public enum Format {
    public static func tokens(_ n: Int64) -> String {
        let d = Double(n)
        switch d {
        case 1e9...: return String(format: "%.1fB", d / 1e9)
        case 1e6...: return String(format: "%.1fM", d / 1e6)
        case 1e3...: return String(format: "%.0fK", d / 1e3)
        default: return "\(n)"
        }
    }

    public static func cost(_ c: Double?) -> String {
        guard let c else { return "—" }
        if c >= 1000 { return String(format: "$%.0f", c) }
        return String(format: "$%.2f", c)
    }

    public static func countdown(to date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let s = Int(date.timeIntervalSince(now))
        if s <= 0 { return "now" }
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(max(m, 1))m"
    }

    /// "2d 9h to spare": a Reserve as time.
    public static func spare(_ seconds: TimeInterval) -> String {
        "\(countdown(to: Date(timeIntervalSinceReferenceDate: seconds), now: Date(timeIntervalSinceReferenceDate: 0))) to spare"
    }

    /// "33% in reserve", or nil when it rounds to nothing.
    public static func reserve(_ percent: Double) -> String? {
        let rounded = Int(percent.rounded())
        return rounded >= 1 ? "\(rounded)% in reserve" : nil
    }
}
