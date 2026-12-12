import SwiftUI

/// When the tokens were used: weekdays down, hours across. Modelled on GitHub's contribution graph:
/// the same gaps, corners and number of steps, every other day named, and a key from less to more.
struct HeatGrid: View {
    struct Cell: Equatable {
        var day: Int
        var hour: Int
    }

    var days: [DashboardData.Day]
    /// The chosen model, or nil for all of them.
    var only: ModelFamily?
    @Binding var pointed: Cell?

    private static let names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    private static let gap: CGFloat = 4
    private static let label: CGFloat = 32
    /// How strong each step of the colour is. Four and an empty one, like GitHub.
    private static let steps = [0.38, 0.56, 0.78, 1]

    var body: some View {
        let heat = heat
        let peak = max(heat.joined().map(Self.sum).max() ?? 0, 1)
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let step = (geo.size.width - Self.label + Self.gap) / 24
                ZStack(alignment: .topLeading) {
                    ForEach(0..<7, id: \.self) { day in
                        Text(Self.names[day])
                            .fontWeight(pointed?.day == day ? .semibold : .regular)
                            .foregroundStyle(pointed?.day == day ? Surface.primary : Surface.secondary)
                            .opacity(pointed.map { $0.day == day } ?? false || day % 2 == 0 && day < 5 && pointed.map { abs($0.day - day) > 1 } ?? true ? 1 : 0)
                            .fixedSize()
                            .frame(height: step - Self.gap)
                            .offset(y: CGFloat(day) * step)
                        ForEach(0..<24, id: \.self) { hour in
                            Tile()
                                .fill(fill(heat[day][hour], peak: peak))
                                .background(Surface.page, in: Tile())
                                .overlay {
                                    if pointed == Cell(day: day, hour: hour) {
                                        RoundedRectangle(cornerRadius: Tile.most + 2).strokeBorder(Surface.primary, lineWidth: 1.5).padding(-2.5)
                                    }
                                }
                                .frame(width: step - Self.gap, height: step - Self.gap)
                                .offset(x: Self.label + CGFloat(hour) * step, y: CGFloat(day) * step)
                        }
                    }
                    ForEach([0, 6, 12, 18], id: \.self) { hour in
                        Text(hourLabel(hour)).fixedSize().offset(x: Self.label + CGFloat(hour) * step, y: 7 * step + 1)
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
            HStack(spacing: 4) {
                Text(caption).foregroundStyle(pointed == nil ? Surface.secondary : Surface.primary).switchesAtOnce()
                Spacer()
                Text("Less").padding(.trailing, 2)
                ForEach(0..<5) { i in
                    Tile().fill(i == 0 ? Surface.unlit : key.opacity(Self.steps[i - 1])).background(Surface.page, in: Tile()).frame(width: 11, height: 11)
                }
                Text("More").padding(.leading, 2)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Surface.secondary)
        .accessibilityElement()
        .accessibilityLabel("Tokens by weekday and hour")
    }

    /// The whole story of one cell, which the colour alone can't tell.
    private var caption: String {
        guard let pointed else { return only == nil ? "Tokens by hour, in the color of the model used most" : "Tokens by hour" }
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

    private var key: Color { only.map(Preferences.shared.palette.color) ?? .white.opacity(0.85) }

    /// On a square root, so that one huge hour doesn't wash out the rest.
    private func fill(_ cell: [ModelFamily: Double], peak: Double) -> Color {
        let value = Self.sum(cell)
        guard value > 0, let leader = Self.leader(cell) else { return Surface.unlit }
        let step = min(max(Int((sqrt(value / peak) * 4).rounded(.up)), 1), 4)
        return Preferences.shared.palette.color(leader).opacity(Self.steps[step - 1])
    }
}
