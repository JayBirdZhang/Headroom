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

    /// What one square holds, worked out only once it's clicked.
    struct Detail: Equatable {
        struct Part: Equatable {
            var family: ModelFamily
            var tokens: Double
        }

        var tokens = 0.0
        /// At API prices, split across the day's hours by tokens.
        var cost = 0.0
        /// Most used first.
        var parts: [Part] = []
        /// Days this hour had any use, out of how many of that weekday are in the range.
        var activeDays = 0
        var sameDays = 0
        var busiest: Date?

        init(days: [DashboardData.Day], cell: Cell, only: ModelFamily?) {
            var byFamily: [ModelFamily: Double] = [:]
            var most = 0.0
            for day in days where day.weekday == cell.day {
                sameDays += 1
                var dayTokens = 0.0
                for (family, activity) in day.models where only == nil || only == family {
                    let value = activity.hours[cell.hour]
                    guard value > 0 else { continue }
                    byFamily[family, default: 0] += value
                    cost += activity.cost(atHour: cell.hour)
                    dayTokens += value
                }
                guard dayTokens > 0 else { continue }
                activeDays += 1
                tokens += dayTokens
                if dayTokens > most { most = dayTokens; busiest = day.date }
            }
            parts = byFamily.map { Part(family: $0, tokens: $1) }
                .sorted { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.family.rawValue < $1.family.rawValue }
        }
    }

    var days: [DashboardData.Day]
    /// The chosen model, or nil for all of them.
    var only: ModelFamily?
    /// Optional external hover binding (used by benchmarks); nil isolates hover state inside `HeatGrid`.
    var pointed: Binding<Cell?>? = nil
    /// Optional starting hover cell for tests or snapshots.
    var initialPointed: Cell? = nil
    /// Optional starting clicked cell for snapshots.
    var initialOpen: Cell? = nil

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.only == rhs.only && lhs.initialPointed == rhs.initialPointed && lhs.initialOpen == rhs.initialOpen && lhs.pointed?.wrappedValue == rhs.pointed?.wrappedValue && lhs.days == rhs.days
    }

    var body: some View {
        HeatGridContent(
            matrix: Matrix(days: days, only: only), days: days, only: only, externalPointed: pointed,
            initialPointed: initialPointed, initialOpen: initialOpen)
    }
}

private struct HeatGridContent: View {
    var matrix: HeatGrid.Matrix
    var days: [DashboardData.Day]
    var only: ModelFamily?
    var externalPointed: Binding<HeatGrid.Cell?>?
    @State private var localPointed: HeatGrid.Cell?
    /// The square that was clicked, whose details show above it until the pointer leaves the grid.
    @State private var open: HeatGrid.Cell?
    @Environment(\.displayScale) private var displayScale

    init(
        matrix: HeatGrid.Matrix, days: [DashboardData.Day], only: ModelFamily?, externalPointed: Binding<HeatGrid.Cell?>? = nil,
        initialPointed: HeatGrid.Cell? = nil, initialOpen: HeatGrid.Cell? = nil
    ) {
        self.matrix = matrix
        self.days = days
        self.only = only
        self.externalPointed = externalPointed
        _localPointed = State(initialValue: initialPointed)
        _open = State(initialValue: initialOpen)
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
    /// Padding around the ring overlay so the -2.5pt selection border on row 0 or column 23 is never clipped.
    private static let canvasPad: CGFloat = 3
    /// How strong each step of the colour is. Four and an empty one, like GitHub.
    private static let steps = [0.38, 0.56, 0.78, 1]

    private static func snappedRect(x: CGFloat, y: CGFloat, size: CGFloat, scale: CGFloat) -> CGRect {
        let minX = (x * scale).rounded() / scale
        let maxX = ((x + size) * scale).rounded() / scale
        let minY = (y * scale).rounded() / scale
        let maxY = ((y + size) * scale).rounded() / scale
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private struct Cells: View, Equatable {
        var matrix: HeatGrid.Matrix
        var palette: Palette
        var step: CGFloat
        var tileSize: CGFloat
        var scale: CGFloat
        var size: CGSize

        var body: some View {
            let unlit = Surface.unlit
            let familyHexes = ModelFamily.allCases.map(palette.hex)
            VectorDrawing(size: size) { layers in
                var unlitPath = Path()
                var buckets = Array(repeating: Path(), count: familyHexes.count * 4)
                for day in 0..<7 {
                    let y = CGFloat(day) * step
                    for hour in 0..<24 {
                        let rect = HeatGridContent.snappedRect(
                            x: HeatGridContent.label + CGFloat(hour) * step, y: y, size: tileSize, scale: scale)
                        let entry = matrix[day, hour]
                        if entry.total > 0, let leader = entry.leader {
                            // On a square root, so that one huge hour doesn't wash out the rest.
                            let level = min(max(Int((sqrt(entry.total / matrix.peak) * 4).rounded(.up)), 1), 4)
                            buckets[leader.rawValue * 4 + (level - 1)].addTile(rect)
                        } else {
                            unlitPath.addTile(rect)
                        }
                    }
                }
                layers.fill(unlitPath, with: unlit)
                for family in 0..<familyHexes.count {
                    let hex = familyHexes[family]
                    let r = Double(hex >> 16 & 0xFF) / 255
                    let g = Double(hex >> 8 & 0xFF) / 255
                    let b = Double(hex & 0xFF) / 255
                    for level in 0..<4 {
                        let path = buckets[family * 4 + level]
                        if !path.isEmpty {
                            // Pre-composited over Surface.page (black) so each cell needs one fill instead of two.
                            let a = HeatGridContent.steps[level]
                            layers.fill(path, with: Color(.sRGB, red: r * a, green: g * a, blue: b * a))
                        }
                    }
                }
            }
        }
    }

    var body: some View {
        let palette = Preferences.shared.palette
        let page = Surface.page
        let unlit = Surface.unlit
        let primary = Surface.primary
        let secondary = Surface.secondary
        let keyColor = (only ?? matrix.singleFamily).map(palette.color) ?? .white.opacity(0.85)
        let scale = max(displayScale, 1)

        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let step = (geo.size.width - Self.label + Self.gap) / 24
                let tileSize = step - Self.gap
                let pad = Self.canvasPad
                ZStack(alignment: .topLeading) {
                    Cells(matrix: matrix, palette: palette, step: step, tileSize: tileSize, scale: scale, size: geo.size)
                        .equatable()

                    if open != nil || pointed != nil {
                        VectorDrawing(size: CGSize(width: geo.size.width + 2 * pad, height: geo.size.height + 2 * pad)) { layers in
                            // The open square keeps its ring while pointing at others.
                            for (cell, strength) in [(open, 1.0), (pointed == open ? nil : pointed, open == nil ? 1 : 0.5)] {
                                guard let cell else { continue }
                                let rect = Self.snappedRect(
                                    x: Self.label + CGFloat(cell.hour) * step,
                                    y: CGFloat(cell.day) * step,
                                    size: tileSize,
                                    scale: scale)
                                    .offsetBy(dx: pad, dy: pad)
                                let ring = RoundedRectangle(cornerRadius: Tile.most + 2)
                                    .inset(by: 0.75)
                                    .path(in: rect.insetBy(dx: -2.5, dy: -2.5))
                                layers.stroke(ring, with: primary.opacity(strength), lineWidth: 1.5)
                            }
                        }
                        .offset(x: -pad, y: -pad)
                    }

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
                        cell = self.cell(at: point, step: step)
                    } else if open != nil {
                        open = nil
                    }
                    if cell != pointed { pointed = cell }
                }
                .onTapGesture { point in
                    // A second click, or one on an empty square, closes it.
                    let cell = cell(at: point, step: step)
                    let isEmpty = cell.map { matrix[$0.day, $0.hour].total == 0 } ?? true
                    open = cell == open || isEmpty ? nil : cell
                }
                .overlay(alignment: .topLeading) {
                    if let open {
                        // Above the square, kept inside the grid's width.
                        let mid = Self.label + (CGFloat(open.hour) + 0.5) * step - Self.gap / 2
                        let x = min(max(mid - Self.card / 2, 0), geo.size.width - Self.card)
                        Color.clear
                            .frame(width: Self.card, height: 0)
                            .overlay(alignment: .bottom) {
                                details(HeatGrid.Detail(days: days, cell: open, only: only), cell: open)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.bottom, 8)
                            }
                            .offset(x: x, y: CGFloat(open.day) * step)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
            }
            .aspectRatio(CGSize(width: 24, height: 7.6), contentMode: .fit)
            .zIndex(1)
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
        .onChange(of: matrix) { open = nil }
        .accessibilityElement()
        .accessibilityLabel("Tokens by weekday and hour")
    }

    private static let card: CGFloat = 220

    private func cell(at point: CGPoint, step: CGFloat) -> HeatGrid.Cell? {
        let hour = Int(floor((point.x - Self.label) / step)), day = Int(floor(point.y / step))
        return (0..<24).contains(hour) && (0..<7).contains(day) ? HeatGrid.Cell(day: day, hour: hour) : nil
    }

    /// Everything about one square: how much, at what price, how often, and which models.
    private func details(_ detail: HeatGrid.Detail, cell: HeatGrid.Cell) -> some View {
        let name = Self.weekdayNames[(cell.day + 1) % 7]
        let palette = Preferences.shared.palette
        var often = "On \(detail.activeDays) of \(detail.sameDays) \(name)s"
        if detail.activeDays > 1, let busiest = detail.busiest { often += ", most on \(When.shortMonthDay(busiest))" }
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(name)s, \(hourLabel(cell.hour)) to \(hourLabel(cell.hour + 1))").fontWeight(.semibold)
                Text(tokens(detail.tokens) + (detail.cost > 0 ? ", about \(money(detail.cost))" : ""))
                Text(often).foregroundStyle(Surface.secondary)
            }
            if detail.parts.count > 1 {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(detail.parts, id: \.family) { part in
                        HStack(spacing: 8) {
                            Tile().fill(palette.color(part.family)).frame(width: 9, height: 9)
                            Text(part.family.name)
                            Spacer(minLength: 8)
                            Text(count(part.tokens)).monospacedDigit().foregroundStyle(Surface.secondary)
                        }
                    }
                }
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(Surface.primary)
        .lineLimit(1)
        .padding(12)
        .frame(width: Self.card, alignment: .leading)
        .background(Surface.raised, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Surface.hairline))
        .shadow(color: .black.opacity(0.5), radius: 12, y: 4)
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
