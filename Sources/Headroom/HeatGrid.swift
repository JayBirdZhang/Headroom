import SwiftUI

/// When the tokens were used: weekdays down, hours across.
struct HeatGrid: View {
    struct Cell: Equatable {
        var day: Int
        var hour: Int
    }

    var days: [DashboardData.Day]
    /// The chosen model, or nil for all of them.
    var only: ModelFamily?
    @Binding var pointed: Cell?

    private static let initials = ["M", "T", "W", "T", "F", "S", "S"]
    private static let gap: CGFloat = 3
    private static let label: CGFloat = 20
    private static let radius: CGFloat = 4

    var body: some View {
        let heat = heat
        let peak = max(heat.joined().map(Self.sum).max() ?? 0, 1)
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
                            RoundedRectangle(cornerRadius: Self.radius)
                                .fill(fill(heat[day][hour], peak: peak))
                                .background(.black, in: .rect(cornerRadius: Self.radius))
                                .overlay {
                                    if pointed == Cell(day: day, hour: hour) {
                                        RoundedRectangle(cornerRadius: Self.radius + 2.5).strokeBorder(Surface.primary, lineWidth: 1.5).padding(-2.5)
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
            Text(caption).foregroundStyle(pointed == nil ? Surface.secondary : Surface.primary).switchesAtOnce()
        }
        .font(.system(size: 11))
        .foregroundStyle(Surface.secondary)
        .accessibilityElement()
        .accessibilityLabel("Tokens by weekday and hour")
    }

    /// The whole story of one cell, which the colour alone can't tell.
    private var caption: String {
        guard let pointed else { return "Brighter means more tokens" + (only == nil ? ", in the color of the model used most" : "") }
        let name = Calendar(identifier: .gregorian).weekdaySymbols[(pointed.day + 1) % 7]
        let when = "\(name)s, \(hourLabel(pointed.hour)) to \(hourLabel(pointed.hour + 1))"
        let cell = heat[pointed.day][pointed.hour], value = Self.sum(cell)
        guard value > 0 else { return "\(when): nothing" }
        let same = days.filter { $0.weekday == pointed.day }
        let active = same.filter { $0.total(only).hours[pointed.hour] > 0 }.count
        var text = "\(when): \(tokens(value)), on \(active) of \(same.count) \(name)s"
        if only == nil, let top = Self.leader(cell) { text += ", mostly \(top.name)" }
        return text
    }

    /// Tokens by weekday, hour and model.
    private var heat: [[[ModelFamily: Double]]] {
        days.reduce(into: Array(repeating: Array(repeating: [:], count: 24), count: 7)) { heat, day in
            for (family, activity) in day.models where only == nil || only == family {
                for h in 0..<24 where activity.hours[h] > 0 { heat[day.weekday][h][family, default: 0] += activity.hours[h] }
            }
        }
    }

    private static func sum(_ cell: [ModelFamily: Double]) -> Double { cell.values.reduce(0, +) }
    private static func leader(_ cell: [ModelFamily: Double]) -> ModelFamily? { cell.max { $0.value < $1.value }?.key }

    /// Five steps, on a square root so that one huge hour doesn't wash out the rest.
    private func fill(_ cell: [ModelFamily: Double], peak: Double) -> Color {
        let value = Self.sum(cell)
        guard value > 0, let leader = Self.leader(cell) else { return Surface.unlit }
        let step = min(max((sqrt(value / peak) * 5).rounded(.up), 1), 5)
        return Preferences.shared.palette.color(leader).opacity(0.15 + step * 0.17)
    }
}
