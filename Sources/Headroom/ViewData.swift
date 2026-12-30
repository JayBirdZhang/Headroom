import Foundation
import os
import UsageCore

/// One reading of one limit.
struct Limit: Equatable, Identifiable {
    enum Window: String { case fiveHour, week }

    var id: String
    /// How a sentence names it: "Claude", "Claude in Antigravity".
    var name: String
    var window: Window
    /// Truthful short window label shown in the gauge ("5 hours", "Week", "30 days").
    /// Nil falls back to `window`'s default label.
    var label: String?
    /// 0...1, nil while nothing has been read yet.
    var used: Double?
    /// Where an even pace would be by now, 0...1.
    var pace: Double?
    var resetsAt: Date?
    /// Set only when it runs out before it resets.
    var runsOutAt: Date?

    var windowLabel: String { label ?? (window == .week ? "Week" : "5 hours") }
    var isUsedUp: Bool { (used ?? 0) >= 0.995 }
    var needsAttention: Bool { runsOutAt != nil || isUsedUp }
}

/// Why a provider's limits couldn't be read, plus a short technical detail safe to put in a bug report.
/// Never holds tokens, emails, file paths, account IDs or response bodies.
struct ReadingProblem: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Equatable, Sendable {
        case signedOut
        case notInstalled
        case offline
        case rateLimited
        case badFormat
        case apiKeyOnly
        case needsConsent
        case keychainDenied
        case noPlan
        case unavailable
        /// Unavailable, and the provider's status page says why.
        case outage
    }

    var reason: Reason
    /// When `.rateLimited` may be retried, if the provider sent `Retry-After`.
    var retryAt: Date?
    /// Short technical detail safe to publish in a bug report (e.g. "HTTP 503", "missing pools").
    var detail: String?

    init(_ reason: Reason, retryAt: Date? = nil, detail: String? = nil) {
        self.reason = reason
        self.retryAt = retryAt
        self.detail = detail
    }

    private enum CodingKeys: String, CodingKey { case reason, retryAt, detail }

    /// Loads both typed problems and the plain strings earlier versions saved in `limits.json`.
    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let legacy = try? single.decode(String.self) {
            switch legacy {
            case "Sign in": self.init(.signedOut)
            case "Offline": self.init(.offline)
            case "Try later": self.init(.rateLimited)
            default: self.init(.unavailable)
            }
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        self.init(
            Reason(rawValue: raw) ?? .unavailable,
            retryAt: try c.decodeIfPresent(Date.self, forKey: .retryAt),
            detail: try c.decodeIfPresent(String.self, forKey: .detail))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(reason, forKey: .reason)
        try c.encodeIfPresent(retryAt, forKey: .retryAt)
        try c.encodeIfPresent(detail, forKey: .detail)
    }

    /// Short words for the glance when there is no usable reading to show.
    func glanceLabel(now: Date = Date()) -> String {
        switch reason {
        case .signedOut: "Sign in"
        case .notInstalled: "Not installed"
        case .offline: "Offline"
        case .rateLimited:
            if let retryAt, retryAt > now { "Try in \(When.left(until: retryAt, now: now))" } else { "Try later" }
        case .badFormat: "Format changed"
        case .apiKeyOnly: "API key"
        case .needsConsent: "Allow access"
        case .keychainDenied: "Keychain"
        case .noPlan:
            detail == "unlimited" ? "Unlimited" : detail == "period ended" ? "Period ended" : "No plan"
        case .unavailable: "Unavailable"
        case .outage: "Service issue"
        }
    }

    /// Shorter label paired with a stale reading's age ("Offline · 2h ago").
    var staleLabel: String {
        switch reason {
        case .signedOut: "Sign in"
        case .notInstalled: "No CLI"
        case .offline: "Offline"
        case .rateLimited: "Try later"
        case .badFormat: "Changed"
        case .apiKeyOnly: "API key"
        case .needsConsent, .keychainDenied: "Keychain"
        case .noPlan: detail == "unlimited" ? "Unlimited" : "No plan"
        case .unavailable: "Error"
        case .outage: "Service issue"
        }
    }

    /// Plain-language reason and one clear next step, for that provider's row in Settings.
    func settingsDetail(for provider: ProviderID, usesBrowser: Bool = false, hasSignIn: Bool = false, now: Date = Date()) -> String {
        switch reason {
        case .signedOut where hasSignIn:
            if detail == "login expired" { return "Login expired" }
            if let detail, detail.hasPrefix("HTTP ") { return "Login rejected (\(detail))" }
            return "Signed out"
        case .signedOut:
            if provider == .gemini {
                return usesBrowser ? "Signed out. Sign in at gemini.google.com." : "Signed out"
            }
            if provider == .antigravity { return "Signed out" }
            if provider == .codex { return "No login in Codex's auth.json. Run codex to sign in." }
            if provider == .cursor { return "Signed out. Open Grok Build or sign in at cursor.com." }
            if provider == .copilot { return "Signed out. Run copilot login or gh auth login." }
            if provider == .grok { return "Signed out. Run grok login to sign in." }
            if let cli = provider.cliCommand { return "Signed out. Run \(cli) to sign in." }
            return "Signed out"
        case .notInstalled:
            if let cli = provider.cliCommand { return "Not installed. Install \(cli) to see limits." }
            return "Not installed."
        case .offline:
            return "Offline. Check your connection."
        case .rateLimited:
            if let retryAt, retryAt > now {
                return "Rate limited. Try again in \(When.left(until: retryAt, now: now))."
            }
            return "Rate limited. Wait a few minutes, then try again."
        case .badFormat:
            return provider == .antigravity
                ? "Response format changed. Update agy or Headroom."
                : "Response format changed. Check for a Headroom update."
        case .apiKeyOnly:
            return "An API key has no limits to show."
        case .needsConsent:
            return "Login is encrypted. Allow Keychain access to read limits."
        case .keychainDenied:
            return "Allow Keychain access for 'Cursor Safe Storage' and relaunch Headroom."
        case .noPlan:
            switch detail {
            case "no copilot plan": return "This GitHub account has no Copilot plan."
            case "subscription ended": return "This GitHub account's Copilot subscription has ended."
            case "unsupported host": return "Unsupported enterprise host."
            case "team account": return "Grok Build doesn't report usage for team accounts."
            case "no usage limit": return "No usage limit reported for this account."
            case "period ended": return "Usage period has ended."
            case "unlimited": return "Unlimited plan."
            default: return "No usage limit to show."
            }
        case .unavailable:
            if let detail, detail.hasPrefix("HTTP ") {
                return "Service error (\(detail)). Try again later."
            }
            return "Couldn't read limits. Try again later."
        case .outage:
            return "\(provider.displayName) is having problems. Try again later."
        }
    }

    /// Whether Settings should offer a manual Retry button right now.
    func canRetry(now: Date = Date()) -> Bool {
        switch reason {
        case .offline, .unavailable, .outage, .badFormat, .signedOut: true
        case .rateLimited: retryAt.map { $0 <= now } ?? true
        case .notInstalled, .apiKeyOnly, .needsConsent, .keychainDenied: false
        case .noPlan: detail == "period ended"
        }
    }

    /// Safe one-line diagnostic summary for future bug reports.
    var bugReportSummary: String {
        detail.map { "\(reason.rawValue) (\($0))" } ?? reason.rawValue
    }
}

/// One graphic in the glance: the primary limit, or the secondary one while it's pointed at.
struct Gauge: Identifiable, Equatable {
    /// Part of a limit's use, and the model that made it.
    struct Part: Equatable, Codable {
        var family: ModelFamily
        /// 0...1 of what was used, not of the limit.
        var share: Double
    }

    var id: String
    var name: String
    var fiveHour: Limit { get { main[0] } set { main[0] = newValue } }
    var week: Limit { get { main[1] } set { main[1] = newValue } }
    /// The two above. In an array, every view that holds a gauge copies one reference instead of each field of both.
    private var main: [Limit]
    /// Limits that share the app but not the allowance: Claude inside Antigravity.
    var others: [Limit]
    /// Which models used the five hours, as far as this Mac's history knows. Empty when it doesn't.
    var parts: [Part]
    /// The same for the week.
    var weekParts: [Part]
    var problem: ReadingProblem?
    /// When the numbers shown were last read, for saying how old a stale reading is.
    var fetchedAt: Date?
    /// The limits its plan has. Some plans have only one of the two.
    var windows: Set<Limit.Window>
    /// Grouped, every account of its app, this one among them (ADR 0020). Empty otherwise.
    var members: [Gauge] = []
    /// How much more of the week can be used before it resets, 0...1 of the week. Only once it's known what five
    /// hours are worth.
    var usable: Double?

    init(
        id: String, name: String, fiveHour: Limit, week: Limit, others: [Limit] = [], parts: [Part] = [], weekParts: [Part] = [],
        problem: ReadingProblem? = nil, fetchedAt: Date? = nil, windows: Set<Limit.Window> = [.fiveHour, .week]
    ) {
        (self.id, self.name, main, self.others) = (id, name, [fiveHour, week], others)
        (self.parts, self.weekParts, self.problem, self.fetchedAt, self.windows) = (parts, weekParts, problem, fetchedAt, windows)
    }

    var limits: [Limit] {
        var out: [Limit] = []
        if windows.contains(.fiveHour) { out.append(fiveHour) }
        if windows.contains(.week) { out.append(week) }
        return out + others
    }
    var needsSignIn: Bool { problem?.reason == .signedOut }
    /// Settings says more and has the button; being offline or rate limited passes by itself.
    var opensSettings: Bool {
        switch problem?.reason {
        case .signedOut, .notInstalled, .apiKeyOnly, .needsConsent, .keychainDenied, .noPlan, .badFormat, .unavailable, .outage: true
        case .offline, .rateLimited, nil: false
        }
    }
}

/// The glance's one sentence, for a week that's used up or will be too soon. The five hours are always in
/// view and say so themselves.
struct Headline: Equatable {
    var subject = ""
    /// Drawn in the warning colour.
    var warning = ""
    var rest = ""

    var isEmpty: Bool { self == Headline() }

    static func make(_ gauges: [Gauge], now: Date = Date()) -> Headline {
        if gauges.isEmpty { return Headline(rest: "Choose what to show in Settings") }
        // Only each app's own live long limits: Claude inside Antigravity has its place in Antigravity's graphic.
        let weeks = gauges.filter { $0.problem == nil }.flatMap { gauge in
            [
                gauge.windows.contains(.fiveHour) ? gauge.fiveHour : nil,
                gauge.windows.contains(.week) ? gauge.week : nil,
            ].compactMap { $0 }.filter { $0.window == .week }
        }
        func subject(for limit: Limit) -> String {
            let period = limit.windowLabel == "Week" ? "week" : limit.windowLabel.lowercased()
            return "\(limit.name)'s \(period)"
        }
        if let week = weeks.first(where: \.isUsedUp) {
            return Headline(subject: subject(for: week), warning: "is used up" + (week.resetsAt.map { ", back in \(When.left(until: $0, now: now))" } ?? ""))
        }
        // Whatever stops you first.
        if let week = weeks.filter({ ($0.runsOutAt ?? now) > now }).min(by: { $0.runsOutAt! < $1.runsOutAt! }), let out = week.runsOutAt {
            let early = week.resetsAt.map { ", \(When.length($0.timeIntervalSince(out))) early" } ?? ""
            return Headline(subject: subject(for: week), warning: "runs out in \(When.length(out.timeIntervalSince(now)))\(early)")
        }
        return Headline()
    }
}

enum When {
    /// "today", "tomorrow", "Monday", or "on Jan 1" once a week out.
    static func day(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        switch calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day {
        case 0: "today"
        case 1: "tomorrow"
        case let d? where (2...6).contains(d):
            date.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).weekday(.wide))
        default: "on " + monthDay(date, calendar: calendar)
        }
    }

    /// "Mon 1 PM" within a week, or "on Jan 1" further out where a weekday would repeat or look soon.
    static func reset(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day,
           (0...6).contains(days) {
            return hour(date, day: true, calendar: calendar)
        }
        return "on " + monthDay(date, calendar: calendar)
    }

    private static func monthDay(_ date: Date, calendar: Calendar) -> String {
        date.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).month(.abbreviated).day())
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

    /// What's left until a moment that's known exactly: "45 min", "2 hr 10 min", "1 day 4 hr", "5 days".
    static func left(until date: Date, now: Date = Date()) -> String {
        let minutes = max(Int((date.timeIntervalSince(now) / 60).rounded()), 1)
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 1440 { return "\(minutes / 60) hr" + (minutes % 60 > 0 ? " \(minutes % 60) min" : "") }
        let hours = Int((Double(minutes) / 60).rounded())
        if hours < 48 { return "1 day" + (hours > 24 ? " \(hours - 24) hr" : "") }
        return "\(Int((Double(hours) / 24).rounded())) days"
    }

    /// A length that isn't known to the minute, such as a forecast: "3 days", "1 hr", "20 min".
    static func length(_ seconds: TimeInterval) -> String {
        switch seconds {
        case 84600...:
            let days = Int((seconds / 86400).rounded())
            return days == 1 ? "1 day" : "\(days) days"
        case 3300...: return "\(Int((seconds / 3600).rounded())) hr"
        default: return "\(max(Int((seconds / 600).rounded()) * 10, 10)) min"
        }
    }

    /// How old a stale reading is, short enough to sit beside a reason under a gauge: "30m ago", "2h ago", "1d ago".
    static func shortAgo(_ date: Date, now: Date = Date()) -> String {
        let minutes = max(Int((now.timeIntervalSince(date) / 60).rounded()), 1)
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = Int((Double(minutes) / 60).rounded())
        if hours < 24 { return "\(hours)h ago" }
        let days = Int((Double(hours) / 24).rounded())
        return "\(days)d ago"
    }

    /// Truthful short label for any limit window duration: "5 hours", "Week", "30 days", "1 day".
    static func windowLabel(durationSeconds: Int?) -> String {
        guard let s = durationSeconds, s > 0 else { return "Limit" }
        switch s {
        case 5 * 3600: return "5 hours"
        case 7 * 86400: return "Week"
        default:
            if s % 86400 == 0 {
                let d = s / 86400
                return d == 1 ? "1 day" : "\(d) days"
            }
            if s % 3600 == 0 {
                let h = s / 3600
                return h == 1 ? "1 hour" : "\(h) hours"
            }
            if s >= 86400 {
                let d = Int((Double(s) / 86400).rounded())
                return d == 1 ? "1 day" : "\(d) days"
            }
            if s >= 3600 {
                let h = Int((Double(s) / 3600).rounded())
                return h == 1 ? "1 hour" : "\(h) hours"
            }
            return "\(max(s / 60, 1)) min"
        }
    }

    private struct CacheKey: Equatable, Sendable {
        var locale: String
        var hourCycle: Locale.HourCycle
        var calendar: Calendar.Identifier
        var timeZone: String
    }

    private struct FormattedDay: Sendable {
        var wide: String?
        var weekday: String?
        var monthDay: String?
    }

    private struct FormatCache: Sendable {
        var key: CacheKey?
        var hours: [String] = []
        var days: [TimeInterval: FormattedDay] = [:]
    }

    private static let cache = OSAllocatedUnfairLock(initialState: FormatCache())

    private static func currentKey() -> (CacheKey, Calendar) {
        let locale = Locale.current
        let calendar = Calendar.current
        return (CacheKey(locale: locale.identifier, hourCycle: locale.hourCycle, calendar: calendar.identifier, timeZone: calendar.timeZone.identifier), calendar)
    }

    /// Cached clock label for an hour of the day ("12 AM", "6 AM", "00:00", …).
    static func hourLabel(_ hour: Int) -> String {
        let index = ((hour % 24) + 24) % 24
        let (key, calendar) = currentKey()
        return cache.withLock { state in
            if state.key != key {
                state.key = key
                state.hours = []
                state.days.removeAll(keepingCapacity: true)
            }
            if state.hours.isEmpty {
                // Use a fixed non-DST winter date so spring-forward transitions never shift 2 AM to 3 AM.
                let base = DateComponents(year: 2026, month: 1, day: 15, hour: 0, minute: 0, second: 0)
                let anchor = calendar.date(from: base) ?? calendar.startOfDay(for: Date())
                state.hours = (0..<24).map { h in
                    time(calendar.date(bySettingHour: h, minute: 0, second: 0, of: anchor)!, calendar: calendar)
                        .replacingOccurrences(of: ":00 ", with: " ")
                }
            }
            return state.hours[index]
        }
    }

    static func wideDate(_ date: Date) -> String {
        let (key, _) = currentKey()
        let stamp = date.timeIntervalSinceReferenceDate
        return cache.withLock { state in
            if state.key != key {
                state.key = key
                state.hours = []
                state.days.removeAll(keepingCapacity: true)
            }
            if let hit = state.days[stamp]?.wide { return hit }
            if state.days.count >= 128 { state.days.removeAll(keepingCapacity: true) }
            let formatted = date.formatted(.dateTime.weekday(.wide).month(.wide).day())
            state.days[stamp, default: FormattedDay()].wide = formatted
            return formatted
        }
    }

    static func shortWeekday(_ date: Date) -> String {
        let (key, _) = currentKey()
        let stamp = date.timeIntervalSinceReferenceDate
        return cache.withLock { state in
            if state.key != key {
                state.key = key
                state.hours = []
                state.days.removeAll(keepingCapacity: true)
            }
            if let hit = state.days[stamp]?.weekday { return hit }
            if state.days.count >= 128 { state.days.removeAll(keepingCapacity: true) }
            let formatted = date.formatted(.dateTime.weekday(.abbreviated))
            state.days[stamp, default: FormattedDay()].weekday = formatted
            return formatted
        }
    }

    static func shortMonthDay(_ date: Date) -> String {
        let (key, _) = currentKey()
        let stamp = date.timeIntervalSinceReferenceDate
        return cache.withLock { state in
            if state.key != key {
                state.key = key
                state.hours = []
                state.days.removeAll(keepingCapacity: true)
            }
            if let hit = state.days[stamp]?.monthDay { return hit }
            if state.days.count >= 128 { state.days.removeAll(keepingCapacity: true) }
            let formatted = date.formatted(.dateTime.month(.abbreviated).day())
            state.days[stamp, default: FormattedDay()].monthDay = formatted
            return formatted
        }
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
            if let only { return models[only] ?? Activity() }
            var sum = Activity()
            for activity in models.values { sum += activity }
            return sum
        }

        func totalCost(_ only: ModelFamily? = nil) -> Double {
            if let only { return models[only]?.cost ?? 0 }
            var sum = 0.0
            for activity in models.values { sum += activity.cost }
            return sum
        }

        func totalTokens(_ only: ModelFamily? = nil) -> Double {
            if let only { return models[only]?.tokens ?? 0 }
            var sum = 0.0
            for activity in models.values { sum += activity.tokens }
            return sum
        }

        func value(for measure: Measure, only: ModelFamily? = nil) -> Double {
            measure == .cost ? totalCost(only) : totalTokens(only)
        }
    }

    var range: DashboardRange
    var days: [Day]
    var hasUnpriced = false

    func total(_ only: ModelFamily? = nil) -> Activity {
        var sum = Activity()
        for day in days {
            if let only {
                if let activity = day.models[only] { sum += activity }
            } else {
                for activity in day.models.values { sum += activity }
            }
        }
        return sum
    }

    func totalCost(_ only: ModelFamily? = nil) -> Double {
        var sum = 0.0
        for day in days { sum += day.totalCost(only) }
        return sum
    }

    func totalTokens(_ only: ModelFamily? = nil) -> Double {
        var sum = 0.0
        for day in days { sum += day.totalTokens(only) }
        return sum
    }

    func value(for measure: Measure, only: ModelFamily? = nil) -> Double {
        measure == .cost ? totalCost(only) : totalTokens(only)
    }

    /// Active families in display order, with each family's range cost and tokens computed in one pass.
    func familyTotals() -> [(family: ModelFamily, cost: Double, tokens: Double)] {
        let all = ModelFamily.allCases
        var costs = [Double](repeating: 0, count: all.count)
        var tokens = [Double](repeating: 0, count: all.count)
        var totalCost = 0.0
        for day in days {
            for (family, activity) in day.models {
                let i = family.rawValue
                costs[i] += activity.cost
                tokens[i] += activity.tokens
                totalCost += activity.cost
            }
        }
        let threshold = totalCost / 1000
        var result: [(family: ModelFamily, cost: Double, tokens: Double)] = []
        result.reserveCapacity(all.count)
        // A model with a few cents in hundreds of dollars isn't worth a row. One without a price is.
        for family in all {
            let i = family.rawValue
            if costs[i] > threshold || (costs[i] == 0 && tokens[i] > 0) {
                result.append((family, costs[i], tokens[i]))
            }
        }
        return result
    }

    var families: [ModelFamily] { familyTotals().map(\.family) }

    /// The same models, most used first by this measure. Models without a price go last when ranking by cost.
    func ranked(by measure: Measure) -> [(family: ModelFamily, cost: Double, tokens: Double)] {
        familyTotals().inOrder { a, b in
            if measure == .cost, a.cost != b.cost { return a.cost > b.cost }
            if a.tokens != b.tokens { return a.tokens > b.tokens }
            return a.family.rawValue < b.family.rawValue
        }
    }

    /// Whether there is no usage recorded anywhere in this range.
    var isEmpty: Bool {
        for day in days {
            for activity in day.models.values where activity.tokens > 0 || activity.cost > 0 { return false }
        }
        return true
    }

    /// Whether every model with usage in this range belongs to the same maker.
    /// Decided from the whole range so the line chart never flips while pointing at or opening a day.
    var isSingleMaker: Bool {
        var found: Maker?
        for day in days {
            for (family, activity) in day.models where activity.tokens > 0 || activity.cost > 0 {
                let maker = Maker(family)
                // An unknown model is one more line, not a second supplier.
                if maker == .other { continue }
                if let found, found != maker { return false }
                found = maker
            }
        }
        return found != nil
    }

    /// Tokens by weekday and hour.
    func heat(_ only: ModelFamily? = nil) -> [[Double]] {
        var grid = Array(repeating: Array(repeating: 0.0, count: 24), count: 7)
        for day in days {
            if let only {
                if let activity = day.models[only] {
                    for h in 0..<24 { grid[day.weekday][h] += activity.hours[h] }
                }
            } else {
                for activity in day.models.values {
                    for h in 0..<24 { grid[day.weekday][h] += activity.hours[h] }
                }
            }
        }
        return grid
    }
}

enum DashboardRange: Int, CaseIterable, Identifiable {
    case week = 7, month = 30, quarter = 90
    var id: Int { rawValue }
    var label: String { "\(rawValue) days" }
}
