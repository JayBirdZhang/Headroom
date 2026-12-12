import SwiftUI

/// When the tokens were used: weekdays down, hours across.
struct HeatGrid: View {
    struct Cell: Equatable {
        var day: Int
        var hour: Int
    }

    var heat: [[Double]]
    var days: [DashboardData.Day]
    /// The chosen model's colour, or nil for all of them.
    var color: Color?
    @Binding var pointed: Cell?

    @Environment(\.colorScheme) private var scheme

    private static let initials = ["M", "T", "W", "T", "F", "S", "S"]
    private static let gap: CGFloat = 3
    private static let label: CGFloat = 20

    var body: some View {
        let peak = max(heat.joined().max() ?? 0, 1)
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let step = (geo.size.width - Self.label + Self.gap) / 24
                ZStack(alignment: .topLeading) {
                    ForEach(0..<7, id: \.self) { day in
                        Text(Self.initials[day])
                            .fontWeight(pointed?.day == day ? .semibold : .regular)
                            .foregroundStyle(pointed?.day == day ? Surface.primary : Surface.secondary)
                            .fixedSize()
                            .frame(height: step - Self.gap)
                            .offset(y: CGFloat(day) * step)
                        ForEach(0..<24, id: \.self) { hour in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(fill(heat[day][hour], peak: peak))
                                .overlay {
                                    if pointed == Cell(day: day, hour: hour) {
                                        RoundedRectangle(cornerRadius: 4).strokeBorder(Surface.primary, lineWidth: 1.5).padding(-2)
                                    }
                                }
                                .frame(width: step - Self.gap, height: step - Self.gap)
                                .offset(x: Self.label + CGFloat(hour) * step, y: CGFloat(day) * step)
                        }
                    }
                    ForEach([0, 6, 12, 18], id: \.self) { hour in
                        Text(hourLabel(hour)).fixedSize().offset(x: Self.label + CGFloat(hour) * step, y: 7 * step + 2)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(.rect)
                .onContinuousHover { phase in
                    var cell: Cell?
                    if case let .active(point) = phase {
                        let hour = Int(floor((point.x - Self.label) / step)), day = Int(floor(point.y / step))
                        if (0..<24).contains(hour), (0..<7).contains(day) { cell = Cell(day: day, hour: hour) }
                    }
                    if cell != pointed { pointed = cell }
                }
            }
            .aspectRatio(CGSize(width: 24, height: 7.6), contentMode: .fit)
            Text(caption).foregroundStyle(pointed == nil ? Surface.secondary : Surface.primary)
        }
        .font(.system(size: 11))
        .foregroundStyle(Surface.secondary)
        .accessibilityElement()
        .accessibilityLabel("Tokens by weekday and hour")
    }

    /// The whole story of one cell, which the colour alone can't tell.
    private var caption: String {
        guard let pointed else { return "\(scheme == .dark ? "Brighter" : "Darker") means more tokens at that hour" }
        let name = Calendar(identifier: .gregorian).weekdaySymbols[(pointed.day + 1) % 7]
        let when = "\(name)s, \(hourLabel(pointed.hour)) to \(hourLabel(pointed.hour + 1))"
        let value = heat[pointed.day][pointed.hour]
        guard value > 0 else { return "\(when): nothing" }
        let same = days.filter { $0.weekday == pointed.day }
        let active = same.filter { $0.total().hours[pointed.hour] > 0 }.count
        var text = "\(when): \(tokens(value)), on \(active) of \(same.count) \(name)s"
        if color == nil {
            let byModel = same.reduce(into: [ModelFamily: Double]()) { sums, day in
                for (family, activity) in day.models { sums[family, default: 0] += activity.hours[pointed.hour] }
            }
            if let top = byModel.max(by: { $0.value < $1.value }) { text += ", mostly \(top.key.name)" }
        }
        return text
    }

    /// Five steps, on a square root so that one huge hour doesn't wash out the rest.
    private func fill(_ value: Double, peak: Double) -> Color {
        guard value > 0 else { return Surface.unlit }
        let step = min(max((sqrt(value / peak) * 5).rounded(.up), 1), 5)
        // All models together are no model's colour.
        return (color ?? Surface.primary).opacity(color == nil ? 0.1 + step * 0.12 : 0.15 + step * 0.17)
    }
}
