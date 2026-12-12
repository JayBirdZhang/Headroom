import Foundation

/// One circle in the glance.
struct Gauge: Identifiable, Equatable {
    enum Hue { case claude, gemini }

    var id: String
    var name: String
    /// Gauges with the same group are drawn together over its name.
    var group: String?
    var hue: Hue
    /// 0...1, nil while nothing has been read yet.
    var used: Double?
    /// Where an even pace would be by now, 0...1.
    var pace: Double?
    var resetsAt: Date?
    /// Set only when the limit runs out before it resets.
    var runsOutAt: Date?
    /// Set while a shorter limit has run out, whatever the week looks like.
    var blockedUntil: Date?
    var problem: String?

    var isOverPace: Bool { runsOutAt != nil || blockedUntil != nil || (used ?? 0) >= 0.995 }
}

/// Everything the dashboard shows for one range.
struct DashboardData: Equatable {
    struct Day: Equatable, Identifiable {
        var id: Date { date }
        var date: Date
        var cost: [ModelFamily: Double]
        var total: Double { cost.values.reduce(0, +) }
    }

    struct Share: Equatable, Identifiable {
        var id: ModelFamily { family }
        var family: ModelFamily
        var cost: Double
    }

    var totalCost: Double
    var days: [Day]
    var shares: [Share]
    /// Tokens by weekday (Monday first) and hour.
    var heat: [[Double]]
    var agentSeconds: Double
    var toolCalls: Int
    var linesAdded: Int
    var hasUnpriced = false
}

enum DashboardRange: Int, CaseIterable, Identifiable {
    case week = 7, month = 30, quarter = 90
    var id: Int { rawValue }
    var label: String { "\(rawValue) days" }
}
