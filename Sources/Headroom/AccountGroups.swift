import CoreGraphics
import Foundation
import UsageCore

/// Accounts in the glance (ADR 0020): which dials show, grouped or not, and where they stand.
extension Gauge {
    /// How many logins it stands for, when that's more than one. Zero otherwise.
    var count: Int { members.count > 1 ? members.count : 0 }

    /// Every account it stands for: its group, or itself.
    var accounts: [Gauge] { members.isEmpty ? [self] : members }

    /// The name to say: "Claude, 2 logins" for a group.
    var spokenName: String { count > 0 ? "\(name), \(count) logins" : name }
}

extension LimitCache {
    /// The most dials the glance holds, smaller from the fourth on.
    static let maxDials = 8

    /// What the glance shows, from every enabled gauge in order: each account its own dial or grouped
    /// into one per app, at most `maxDials`.
    static func fitting(_ gauges: [Gauge], grouped: Bool) -> [Gauge] {
        Array((grouped ? group(gauges) : gauges).prefix(maxDials))
    }

    /// One gauge per app, under the app's id and name, holding all its accounts. With more than one, each
    /// limit is their total: the average of what each has used, as every login's limit counts the same.
    static func group(_ gauges: [Gauge]) -> [Gauge] {
        var apps: [String] = []
        var members: [String: [Gauge]] = [:]
        for gauge in gauges {
            let app = Account.app(of: gauge.id)
            if members[app] == nil { apps.append(app) }
            members[app, default: []].append(gauge)
        }
        return apps.map { app in
            let all = members[app]!
            guard all.count > 1 else { return all[0] }
            let read = all.filter { $0.problem == nil }
            var total = read.first ?? all[0]
            total.id = app
            total.name = ProviderID(rawValue: app)?.displayName ?? total.name
            total.members = all
            guard !read.isEmpty else { return total }
            total.windows = read.reduce(into: []) { $0.formUnion($1.windows) }
            total.fiveHour = Self.total(read, .fiveHour, name: total.name)
            total.week = Self.total(read, .week, name: total.name)
            total.parts = []
            total.weekParts = []
            total.fetchedAt = read.compactMap(\.fetchedAt).min()
            return total
        }
    }

    /// Several logins' limit as one. It resets when the first of them does, as some of it comes back then,
    /// and runs out early only when every one of them does.
    private static func total(_ gauges: [Gauge], _ window: Limit.Window, name: String) -> Limit {
        let limits = gauges.filter { $0.windows.contains(window) }.map { window == .week ? $0.week : $0.fiveHour }
        var total = limits.first ?? gauges[0][window]
        total.name = name
        guard !limits.isEmpty else { return total }
        let labels = Set(limits.map(\.windowLabel))
        if labels.count > 1 {
            let monthly: Set<String> = ["Month", "Chat", "Completions"]
            total.label = labels.isSubset(of: monthly) ? "Month" : "Limit"
        }
        func average(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.reduce(0, +) / Double(values.count) }
        total.used = average(limits.compactMap(\.used))
        total.pace = average(limits.compactMap(\.pace))
        total.resetsAt = limits.compactMap(\.resetsAt).min()
        let outs = limits.map { $0.isUsedUp ? Date.distantPast : $0.runsOutAt }
        total.runsOutAt = outs.contains(nil) || total.isUsedUp ? nil : outs.compactMap { $0 }.max()
        return total
    }
}

private extension Gauge {
    subscript(window: Limit.Window) -> Limit { window == .week ? week : fiveHour }
}

/// Where the dials stand. Up to three keep their size in one row. More get smaller, four to a row,
/// in rows as even as they can be, inside the same width.
struct DialGrid: Equatable {
    /// How many dials in each row, top first.
    var rows: [Int]

    var count: Int { rows.reduce(0, +) }
    var isCompact: Bool { count > 3 }

    static let perRow = 4
    /// A small dial's column, and its row.
    static let pitch: CGFloat = 93, rowHeight: CGFloat = 112, rowGap: CGFloat = 10
    /// Below the last row, as with the large dials.
    static let bottom: CGFloat = 14

    init(count: Int) {
        guard count > 3 else { rows = count > 0 ? [count] : []; return }
        let rowCount = (count + Self.perRow - 1) / Self.perRow
        let small = count / rowCount, extra = count % rowCount
        rows = (0..<rowCount).map { $0 < extra ? small + 1 : small }
    }

    /// The small dials' rows, gaps included.
    var height: CGFloat { CGFloat(rows.count) * Self.rowHeight + CGFloat(max(rows.count - 1, 0)) * Self.rowGap }

    /// The dials of each row, as ranges of their order.
    var ranges: [Range<Int>] {
        var start = 0
        return rows.map { n in defer { start += n }; return start..<start + n }
    }

    /// Which small dial is at a point measured from the bottom left of the panel.
    func index(at point: CGPoint, width: CGFloat) -> Int? {
        guard isCompact else { return nil }
        let fromBottom = point.y - Self.bottom + Self.rowGap / 2
        guard fromBottom >= 0 else { return nil }
        let up = Int(fromBottom / (Self.rowHeight + Self.rowGap))
        guard up < rows.count else { return nil }
        let row = rows.count - 1 - up
        let span = CGFloat(rows[row]) * Self.pitch, left = (width - span) / 2
        guard point.x >= left, point.x < left + span else { return nil }
        return ranges[row].lowerBound + Int((point.x - left) / Self.pitch)
    }
}
