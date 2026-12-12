import Foundation

/// One reading of one limit.
struct Limit: Equatable, Identifiable {
    enum Window: String { case fiveHour, week }

    var id: String
    /// How a sentence names it: "Claude", "Claude in Antigravity".
    var name: String
    var window: Window
    /// 0...1, nil while nothing has been read yet.
    var used: Double?
    /// Where an even pace would be by now, 0...1.
    var pace: Double?
    var resetsAt: Date?
    /// Set only when it runs out before it resets.
    var runsOutAt: Date?

    var isUsedUp: Bool { (used ?? 0) >= 0.995 }
    var needsAttention: Bool { runsOutAt != nil || isUsedUp }
}

/// One graphic in the glance: the five-hour limit, or the weekly one while it's pointed at.
struct Gauge: Identifiable, Equatable {
    /// Part of the use, and the model that made it.
    struct Part: Equatable, Codable {
        var family: ModelFamily
        /// 0...1 of what was used, not of the limit.
        var share: Double
    }

    var id: String
    var name: String
    var fiveHour: Limit
    var week: Limit
    /// Limits that share the app but not the allowance: Claude inside Antigravity.
    var others: [Limit] = []
    /// Which models used the five hours, as far as this Mac's history knows. Empty when it doesn't.
    var parts: [Part] = []
    /// The same for the week.
    var weekParts: [Part] = []
    var problem: String?

    var limits: [Limit] { [fiveHour, week] + others }
}

/// The glance's one sentence, so the meters never have to be decoded.
struct Headline: Equatable {
    var subject = ""
    /// Drawn in the warning colour.
    var warning = ""
    var rest = ""

    static func make(_ gauges: [Gauge], now: Date = Date(), calendar: Calendar = .current) -> Headline {
        if gauges.isEmpty { return Headline(rest: "No limits chosen in Settings") }
        // A reading that can't be renewed still holds until its reset, so it can warn. It just can't promise.
        let limits = gauges.flatMap(\.limits), active = gauges.filter { $0.problem == nil }
        if let limit = limits.first(where: { $0.isUsedUp && $0.window == .fiveHour }) {
            return Headline(subject: limit.name, warning: "is paused" + (limit.resetsAt.map { " until \(When.time($0, calendar: calendar))" } ?? ""))
        }
        if let limit = limits.first(where: \.isUsedUp) {
            return Headline(subject: limit.name, warning: "is used up" + (limit.resetsAt.map { " until \(When.day($0, now: now, calendar: calendar))" } ?? ""))
        }
        // Whatever stops you first.
        if let limit = limits.filter({ $0.runsOutAt != nil }).min(by: { $0.runsOutAt! < $1.runsOutAt! }), let out = limit.runsOutAt {
            let when = limit.window == .fiveHour
                ? "around \(When.hour(out, day: false, calendar: calendar))"
                : When.day(out, now: now, calendar: calendar)
            let early = limit.resetsAt.map { ", \(When.length($0.timeIntervalSince(out))) early" } ?? ""
            return Headline(subject: limit.name, warning: "runs out \(when)\(early)")
        }
        let read = active.filter { $0.limits.contains { $0.used != nil } }
        if !read.isEmpty {
            guard active.count == gauges.count else {
                let rest = switch read.count {
                case 1: "\(read[0].name) lasts until it resets"
                case 2: "\(read[0].name) and \(read[1].name) last until they reset"
                default: "Everything read lasts until it resets"
                }
                return Headline(rest: rest)
            }
            return Headline(rest: "Everything lasts until it resets")
        }
        return Headline(rest: active.isEmpty ? "Couldn't read your limits" : "Reading your limits")
    }
}

enum When {
    /// "today", "tomorrow", "Monday".
    static func day(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        switch calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day {
        case 0: "today"
        case 1: "tomorrow"
        default: date.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).weekday(.wide))
        }
    }

    static func time(_ date: Date, calendar: Calendar = .current) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, calendar: calendar, timeZone: calendar.timeZone))
    }

    /// "Mon 1 AM" or "Mon 01:00". A forecast isn't good to the minute, so it's rounded to the hour.
    static func hour(_ date: Date, day: Bool = true, calendar: Calendar = .current) -> String {
        let offset = TimeInterval(calendar.timeZone.secondsFromGMT(for: date))
        let rounded = Date(timeIntervalSinceReferenceDate: ((date.timeIntervalSinceReferenceDate + offset) / 3600).rounded() * 3600 - offset)
        let prefix = day ? rounded.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).weekday(.abbreviated)) + " " : ""
        let clock = time(rounded, calendar: calendar)
            .replacingOccurrences(of: ":00 ", with: " ")
            .replacingOccurrences(of: ":00\u{202F}", with: " ")
            .replacingOccurrences(of: ":00\u{00A0}", with: " ")
        return prefix + clock
    }

    /// "3 days", "1 hour", "20 minutes".
    static func length(_ seconds: TimeInterval) -> String {
        let (count, unit) = switch seconds {
        case 84600...: (Int((seconds / 86400).rounded()), "day")
        case 3300...: (Int((seconds / 3600).rounded()), "hour")
        default: (max(Int((seconds / 600).rounded()) * 10, 10), "minute")
        }
        return "\(count) \(unit)\(count == 1 ? "" : "s")"
    }
}

/// What one model did in a stretch of time.
struct Activity: Equatable {
    var cost = 0.0
    var tokens = 0.0
    var agentSeconds = 0.0
    var toolCalls = 0
    var linesAdded = 0
    var linesRemoved = 0
    /// Tokens by hour of the day.
    var hours = Array(repeating: 0.0, count: 24)

    /// Estimated cost for one hour, splitting `cost` in proportion to that hour's tokens.
    func cost(atHour hour: Int) -> Double {
        guard hours.indices.contains(hour) else { return 0 }
        let total = hours.reduce(0, +)
        guard total > 0 else { return 0 }
        return cost * hours[hour] / total
    }

    static func += (a: inout Activity, b: Activity) {
        a.cost += b.cost
        a.tokens += b.tokens
        a.agentSeconds += b.agentSeconds
        a.toolCalls += b.toolCalls
        a.linesAdded += b.linesAdded
        a.linesRemoved += b.linesRemoved
        for h in 0..<24 { a.hours[h] += b.hours[h] }
    }
}

/// Everything the dashboard shows for one range. The views add up the days themselves, so picking a
/// model or a day needs no new query and the parts always match the total.
struct DashboardData: Equatable {
    struct Day: Equatable, Identifiable {
        var id: Date { date }
        var date: Date
        /// Monday is 0.
        var weekday: Int
        var models: [ModelFamily: Activity] = [:]

        func total(_ only: ModelFamily? = nil) -> Activity {
            models.reduce(into: Activity()) { if only == nil || only == $1.key { $0 += $1.value } }
        }
    }

    var range: DashboardRange
    var days: [Day]
    var hasUnpriced = false

    func total(_ only: ModelFamily? = nil) -> Activity { days.reduce(into: Activity()) { $0 += $1.total(only) } }

    var families: [ModelFamily] {
        let total = total().cost
        // A model with a few cents in hundreds of dollars isn't worth a row. One without a price is.
        return ModelFamily.allCases.filter { family in
            let sum = self.total(family)
            return sum.cost > total / 1000 || (sum.cost == 0 && sum.tokens > 0)
        }
    }

    /// Tokens by weekday and hour.
    func heat(_ only: ModelFamily? = nil) -> [[Double]] {
        days.reduce(into: Array(repeating: Array(repeating: 0.0, count: 24), count: 7)) { heat, day in
            let hours = day.total(only).hours
            for h in 0..<24 { heat[day.weekday][h] += hours[h] }
        }
    }
}

enum DashboardRange: Int, CaseIterable, Identifiable {
    case week = 7, month = 30, quarter = 90
    var id: Int { rawValue }
    var label: String { "\(rawValue) days" }
}
