import CoreGraphics
import UsageCore

/// Accounts in the glance (ADR 0020): which dials show, grouped or not, and where they stand.
extension Gauge {
    /// How near a limit it is: the most used of its limits. One that couldn't be read comes last.
    var closeness: Double {
        guard problem == nil else { return -1 }
        return [Limit.Window.fiveHour, .week].filter(windows.contains).map { ($0 == .week ? week : fiveHour).used ?? 0 }.max() ?? 0
    }

    /// The other accounts in its group, for "+1".
    var more: Int { max(members.count - 1, 0) }

    /// Every account it stands for: its group, or itself.
    var accounts: [Gauge] { members.isEmpty ? [self] : members }
}

extension LimitCache {
    /// The most dials the glance holds, smaller from the fourth on.
    static let maxDials = 8

    /// What the glance shows, from every enabled gauge in order: the first 3 apps, each account its own
    /// dial or grouped into one per app, at most `maxDials`.
    static func fitting(_ gauges: [Gauge], grouped: Bool) -> [Gauge] {
        var apps: [String] = []
        let kept = gauges.filter { gauge in
            let app = Account.app(of: gauge.id)
            if apps.contains(app) { return true }
            guard apps.count < maxVisibleGauges else { return false }
            apps.append(app)
            return true
        }
        return Array((grouped ? group(kept) : kept).prefix(maxDials))
    }

    /// One gauge per app. With more than one account, it's the one nearest a limit, under the app's id,
    /// holding them all. The first wins a tie.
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
            var nearest = all.dropFirst().reduce(all[0]) { $1.closeness > $0.closeness ? $1 : $0 }
            nearest.id = app
            nearest.members = all
            return nearest
        }
    }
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
