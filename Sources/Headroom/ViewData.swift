import Foundation

/// One meter in the glance.
struct Gauge: Identifiable, Equatable {
    /// Part of the use, and the model that made it.
    struct Part: Equatable, Codable {
        var family: ModelFamily
        /// 0...1 of what was used, not of the limit.
        var share: Double
    }

    var id: String
    var name: String
    /// Where the limit lives when it isn't the model maker's own app.
    var place: String?
    /// 0...1, nil while nothing has been read yet.
    var used: Double?
    /// Where an even pace would be by now, 0...1.
    var pace: Double?
    var resetsAt: Date?
    /// Set only when the limit runs out before it resets.
    var runsOutAt: Date?
    /// Set while a shorter limit has run out, whatever the week looks like.
    var blockedUntil: Date?
    /// Which models used it, as far as this Mac's history knows. Empty when it doesn't.
    var parts: [Part] = []
    var problem: String?

    var fullName: String { place.map { "\(name) in \($0)" } ?? name }
    var isUsedUp: Bool { (used ?? 0) >= 0.995 }
    var needsAttention: Bool { runsOutAt != nil || blockedUntil != nil || isUsedUp }
}

/// The glance's one sentence, so the meters never have to be decoded.
struct Headline: Equatable {
    var subject = ""
    /// Drawn in the warning colour.
    var warning = ""
    var rest = ""

    static func make(_ gauges: [Gauge], now: Date = Date(), calendar: Calendar = .current) -> Headline {
        if let g = gauges.first(where: { $0.blockedUntil != nil }), let back = g.blockedUntil {
            return Headline(subject: g.fullName, warning: "is paused until \(When.time(back))")
        }
        if let g = gauges.first(where: \.isUsedUp) {
            return Headline(subject: g.fullName, warning: "is used up" + (g.resetsAt.map { " until \(When.day($0, now: now, calendar: calendar))" } ?? ""))
        }
        let early = gauges.filter { $0.runsOutAt != nil }.sorted { $0.runsOutAt! < $1.runsOutAt! }
        if early.count == 1, let g = early.first, let out = g.runsOutAt {
            let gap = g.resetsAt.map { $0.timeIntervalSince(out) } ?? 0
            let days = Int((gap / 86400).rounded()), hours = max(Int((gap / 3600).rounded()), 1)
            let ahead = gap >= 86400 ? "\(days) day\(days == 1 ? "" : "s")" : "\(hours) hour\(hours == 1 ? "" : "s")"
            return Headline(subject: g.fullName, warning: "runs out \(When.day(out, now: now, calendar: calendar)), \(ahead) early")
        }
        if early.count > 1 {
            return Headline(subject: early.count == 2 ? "\(early[0].fullName) and \(early[1].fullName)" : "\(early.count) limits", warning: "run out early")
        }
        if gauges.contains(where: { $0.used != nil }) { return Headline(rest: "Everything lasts until it resets") }
        if gauges.isEmpty { return Headline(rest: "No limits chosen in Settings") }
        return Headline(rest: gauges.allSatisfy { $0.problem != nil } ? "Couldn't read your limits" : "Reading your limits")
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

    static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    /// "Mon 1 AM" or "Mon 01:00". A forecast isn't good to the minute, so it's rounded to the hour.
    static func hour(_ date: Date) -> String {
        let rounded = Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 3600).rounded() * 3600)
        return rounded.formatted(.dateTime.weekday(.abbreviated)) + " " + time(rounded).replacingOccurrences(of: ":00 ", with: " ")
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
