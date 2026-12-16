import SwiftUI

/// When the tokens were used: weekdays down, hours across. Modelled on GitHub's contribution graph:
/// the same gaps, corners and number of steps, every other day named, and a key from less to more.
struct HeatGrid: View, Equatable {
    struct Cell: Equatable {
        var day: Int
        var hour: Int
    }

    /// Precomputed 7×24 grid of totals, leading model, and active-day counts so hovering does O(1) lookups.
    struct Matrix: Equatable {
        struct Entry: Equatable {
            var total = 0.0
            var leader: ModelFamily?
            var activeDays = 0
        }

        var cells: [Entry]
        var weekdayCounts: [Int]
        var peak: Double
        /// Set when every non-zero cell in the grid comes from one model.
        var singleFamily: ModelFamily?

        init(days: [DashboardData.Day], only: ModelFamily?) {
            let families = ModelFamily.allCases
            let familyCount = families.count
            var byFamily = [Double](repeating: 0, count: 7 * 24 * familyCount)
            var active = [Int](repeating: 0, count: 7 * 24)
            var counts = [Int](repeating: 0, count: 7)

            for day in days {
                let weekday = day.weekday
                guard (0..<7).contains(weekday) else { continue }
                counts[weekday] += 1
                let rowBase = weekday * 24
                if let only {
                    guard let activity = day.models[only] else { continue }
                    let familyIndex = only.rawValue
                    for hour in 0..<24 {
                        let value = activity.hours[hour]
                        if value > 0 {
                            byFamily[(rowBase + hour) * familyCount + familyIndex] += value
                            active[rowBase + hour] += 1
                        }
                    }
                } else {
                    var seenHours: UInt32 = 0
                    for (family, activity) in day.models {
                        let familyIndex = family.rawValue
                        for hour in 0..<24 {
                            let value = activity.hours[hour]
                            if value > 0 {
                                byFamily[(rowBase + hour) * familyCount + familyIndex] += value
                                seenHours |= 1 << hour
                            }
                        }
                    }
                    if seenHours != 0 {
                        for hour in 0..<24 where (seenHours & (1 << hour)) != 0 {
                            active[rowBase + hour] += 1
                        }
                    }
                }
            }

            var cells = [Entry]()
            cells.reserveCapacity(7 * 24)
            var peak = 1.0
            var familyMask: UInt16 = 0
            for index in 0..<(7 * 24) {
                let base = index * familyCount
                var sum = 0.0
                var bestValue = 0.0
                var bestFamily: ModelFamily?
                for f in 0..<familyCount {
                    let value = byFamily[base + f]
                    if value > 0 {
                        familyMask |= 1 << f
                        sum += value
                        if value > bestValue {
                            bestValue = value
                            bestFamily = families[f]
                        }
                    }
                }
                if sum > peak { peak = sum }
                cells.append(Entry(total: sum, leader: bestFamily, activeDays: active[index]))
            }

            self.cells = cells
            self.weekdayCounts = counts
            self.peak = peak
            self.singleFamily = familyMask.nonzeroBitCount == 1 ? ModelFamily(rawValue: familyMask.trailingZeroBitCount) : nil
        }

        subscript(day: Int, hour: Int) -> Entry { cells[day * 24 + hour] }
    }

    var days: [DashboardData.Day]
    /// The chosen model, or nil for all of them.
    var only: ModelFamily?
    /// Optional external hover binding (used by benchmarks); nil isolates hover state inside `HeatGrid`.
    var pointed: Binding<Cell?>? = nil
    /// Optional starting hover cell for tests or snapshots.
    var initialPointed: Cell? = nil

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.only == rhs.only && lhs.initialPointed == rhs.initialPointed && lhs.pointed?.wrappedValue == rhs.pointed?.wrappedValue && lhs.days == rhs.days
    }

    var body: some View {
        HeatGridContent(matrix: Matrix(days: days, only: only), only: only, externalPointed: pointed, initialPointed: initialPointed)
    }
}

private struct HeatGridContent: View {
    var matrix: HeatGrid.Matrix
    var only: ModelFamily?
    var externalPointed: Binding<HeatGrid.Cell?>?
    @State private var localPointed: HeatGrid.Cell?
    @Environment(\.displayScale) private var displayScale

    init(matrix: HeatGrid.Matrix, only: ModelFamily?, externalPointed: Binding<HeatGrid.Cell?>? = nil, initialPointed: HeatGrid.Cell? = nil) {
        self.matrix = matrix
        self.only = only
        self.externalPointed = externalPointed
        _localPointed = State(initialValue: initialPointed)
    }

    private var pointed: HeatGrid.Cell? {
        get { externalPointed?.wrappedValue ?? localPointed }
        nonmutating set {
            if let externalPointed { externalPointed.wrappedValue = newValue } else { localPointed = newValue }
        }
    }

    private static let names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    private static let weekdayNames = Calendar(identifier: .gregorian).weekdaySymbols
    private static let gap: CGFloat = 4
    private static let label: CGFloat = 32
    /// Padding around the Canvas so the -2.5pt selection border on row 0 or column 23 is never clipped.
    private static let canvasPad: CGFloat = 3
    /// How strong each step of the colour is. Four and an empty one, like GitHub.
    private static let steps = [0.38, 0.56, 0.78, 1]

    private func snappedRect(x: CGFloat, y: CGFloat, size: CGFloat, scale: CGFloat) -> CGRect {
        let minX = (x * scale).rounded() / scale
        let maxX = ((x + size) * scale).rounded() / scale
        let minY = (y * scale).rounded() / scale
        let maxY = ((y + size) * scale).rounded() / scale
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    var body: some View {
        let palette = Preferences.shared.palette
        let page = Surface.page
        let unlit = Surface.unlit
        let primary = Surface.primary
        let secondary = Surface.secondary
        let familyColors = ModelFamily.allCases.map(palette.color)
        let keyColor = (only ?? matrix.singleFamily).map(palette.color) ?? .white.opacity(0.85)
        let scale = max(displayScale, 1)

        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let step = (geo.size.width - Self.label + Self.gap) / 24
                let tileSize = step - Self.gap
                let pad = Self.canvasPad
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        context.translateBy(x: pad, y: pad)
                        for day in 0..<7 {
                            let y = CGFloat(day) * step
                            for hour in 0..<24 {
                                let rect = snappedRect(x: Self.label + CGFloat(hour) * step, y: y, size: tileSize, scale: scale)
                                let tile = Path(tile: rect)
                                context.fill(tile, with: .color(page))
                                let entry = matrix[day, hour]
                                if entry.total > 0, let leader = entry.leader {
                                    // On a square root, so that one huge hour doesn't wash out the rest.
                                    let level = min(max(Int((sqrt(entry.total / matrix.peak) * 4).rounded(.up)), 1), 4)
                                    context.fill(tile, with: .color(familyColors[leader.rawValue].opacity(Self.steps[level - 1])))
                                } else {
                                    context.fill(tile, with: .color(unlit))
                                }
                            }
                        }

                        if let pointed {
                            let rect = snappedRect(
                                x: Self.label + CGFloat(pointed.hour) * step,
                                y: CGFloat(pointed.day) * step,
                                size: tileSize,
                                scale: scale)
                            let ring = RoundedRectangle(cornerRadius: Tile.most + 2)
                                .inset(by: 0.75)
                                .path(in: rect.insetBy(dx: -2.5, dy: -2.5))
                            context.stroke(ring, with: .color(primary), lineWidth: 1.5)
                        }
                    }
                    .frame(width: geo.size.width + 2 * pad, height: geo.size.height + 2 * pad)
                    .offset(x: -pad, y: -pad)

                    ForEach(0..<7, id: \.self) { day in
                        Text(Self.names[day])
                            .fontWeight(pointed?.day == day ? .semibold : .regular)
                            .foregroundStyle(pointed?.day == day ? primary : secondary)
                            .opacity(pointed.map { $0.day == day } ?? false || day % 2 == 0 && day < 5 && pointed.map { abs($0.day - day) > 1 } ?? true ? 1 : 0)
                            .fixedSize()
                            .frame(height: tileSize)
                            .offset(y: CGFloat(day) * step)
                    }
                    ForEach([0, 6, 12, 18], id: \.self) { hour in
                        Text(hourLabel(hour)).fixedSize().offset(x: Self.label + CGFloat(hour) * step, y: 7 * step + 1)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(.rect)
                .onContinuousHover { phase in
                    var cell: HeatGrid.Cell?
                    if case let .active(point) = phase {
                        let hour = Int(floor((point.x - Self.label) / step)), day = Int(floor(point.y / step))
                        if (0..<24).contains(hour), (0..<7).contains(day) { cell = HeatGrid.Cell(day: day, hour: hour) }
                    }
                    if cell != pointed { pointed = cell }
                }
            }
            .aspectRatio(CGSize(width: 24, height: 7.6), contentMode: .fit)
            HStack(spacing: 4) {
                Text(caption).foregroundStyle(pointed == nil ? secondary : primary).switchesAtOnce()
                Spacer()
                Text("Less").padding(.trailing, 2)
                ForEach(0..<5) { i in
                    Tile().fill(i == 0 ? unlit : keyColor.opacity(Self.steps[i - 1])).background(page, in: Tile()).frame(width: 11, height: 11)
                }
                Text("More").padding(.leading, 2)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(secondary)
        .accessibilityElement()
        .accessibilityLabel("Tokens by weekday and hour")
    }

    /// The whole story of one cell, which the colour alone can't tell.
    private var caption: String {
        let single = only ?? matrix.singleFamily
        guard let pointed else { return single == nil ? "Tokens by hour, in the color of the model used most" : "Tokens by hour" }
        let name = Self.weekdayNames[(pointed.day + 1) % 7]
        let when = "\(name)s, \(hourLabel(pointed.hour)) to \(hourLabel(pointed.hour + 1))"
        let entry = matrix[pointed.day, pointed.hour]
        guard entry.total > 0 else { return "\(when): nothing" }
        let sameCount = matrix.weekdayCounts[pointed.day]
        var text = "\(when): \(tokens(entry.total)), on \(entry.activeDays) of \(sameCount) \(name)s"
        if single == nil, let top = entry.leader { text += ", mostly \(top.name)" }
        return text
    }
}
