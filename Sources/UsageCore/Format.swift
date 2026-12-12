import Foundation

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
