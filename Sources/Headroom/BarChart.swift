import SwiftUI

/// Stacked bars of lit segments on a quiet grid, with a firm line at zero.
///
/// The frame follows Apple's Health and Screen Time charts: bars about two thirds of their slot, a few
/// round amounts on the right. Nothing is written over the bars: pointing at one shows its unlit
/// segments, puts its amount in the header and its name below it.
struct BarChart: View {
    var values: [[ModelFamily: Double]]
    var measure: Measure
    /// Text under some of the bars.
    var labels: [Int: String]
    /// What a bar is called while it's pointed at.
    var name: (Int) -> String
    @Binding var pointed: Int?
    var open: ((Int) -> Void)?

    @State private var progress = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSnapshot) private var isSnapshot

    /// Room on the right for the amounts, and below for the names.
    private static let side: CGFloat = 44
    private static let bottom: CGFloat = 24
    /// Room above the top line for half its label.
    private static let top: CGFloat = 7

    private static func peakValue(in values: [[ModelFamily: Double]]) -> Double {
        var peak = 0.0
        for bar in values {
            var sum = 0.0
            for v in bar.values { sum += v }
            if sum > peak { peak = sum }
        }
        return peak
    }

    var body: some View {
        let peak = Self.peakValue(in: values)
        let scale = Scale(peak: peak)
        GeometryReader { geo in
            let plot = CGSize(width: geo.size.width - Self.side, height: geo.size.height - Self.top - Self.bottom)
            let slot = plot.width / CGFloat(max(values.count, 1)), bar = Self.barWidth(slot: slot)
            let progress = isSnapshot || reduceMotion ? 1 : progress
            ZStack(alignment: .topLeading) {
                ForEach(scale.lines, id: \.self) { value in
                    let y = Self.top + plot.height * (1 - value / scale.top)
                    Rectangle().fill(Surface.hairline).frame(width: plot.width, height: 1).offset(y: y - 0.5)
                    Text(Self.axis(value, measure: measure))
                        .fixedSize().frame(height: 14).offset(x: plot.width + 10, y: y - 7)
                }
                .transition(.opacity)
                Bars(
                    ends: Steps(stacking: values, block: scale.block), rows: scale.rows, progress: progress, width: bar,
                    colors: ModelFamily.allCases.map(Preferences.shared.palette.color), pointed: pointed)
                    .frame(width: plot.width, height: plot.height)
                    .offset(y: Self.top)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: values)
                    .animation(.linear(duration: 0.32), value: progress)
                Rectangle().fill(.white.opacity(0.45)).frame(width: plot.width, height: 1).offset(y: Self.top + plot.height)
                names(slot: slot, width: plot.width)
                    .offset(y: Self.top + plot.height + 8)
            }
            .contentShape(.rect)
            .onContinuousHover { phase in
                var bar: Int?
                if case let .active(point) = phase, point.x >= 0, point.x < plot.width, !values.isEmpty { bar = min(Int(point.x / slot), values.count - 1) }
                if bar != pointed { pointed = bar }
            }
            .onTapGesture { if let pointed, values.indices.contains(pointed) { open?(pointed) } }
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(Surface.secondary)
        // Not `withAnimation`: that would also animate the window settling into its size.
        .onAppear { progress = 1 }
        .accessibilityElement()
        .accessibilityLabel(measure == .cost ? "Cost by model" : "Tokens by model")
        .accessibilityValue("Highest \(measure.text(peak))")
    }

    /// The pointed bar's name takes the place of any that would touch it.
    private func names(slot: CGFloat, width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(labels.sorted { $0.key < $1.key }, id: \.key) { i, text in
                let isCovered = pointed.map { $0 != i && abs(CGFloat($0 - i)) * slot < 54 || $0 == i } ?? false
                label(text, at: slot * (CGFloat(i) + 0.5), width: width).opacity(isCovered ? 0 : 1)
            }
            if let pointed, values.indices.contains(pointed) {
                label(name(pointed), at: slot * (CGFloat(pointed) + 0.5), width: width).fontWeight(.semibold).foregroundStyle(Surface.primary)
            }
        }
        .transaction { $0.animation = nil }
    }

    private func label(_ text: String, at x: CGFloat, width: CGFloat) -> some View {
        Text(text).fixedSize().frame(width: 60, height: 14).offset(x: min(max(x, 18), width - 18) - 30)
    }

    /// "$50", "$0.40", "2.5M".
    static func axis(_ value: Double, measure: Measure) -> String {
        if measure == .cost { return "$" + value.formatted(.number.precision(.fractionLength(value == value.rounded() ? 0 : 2))) }
        let (unit, sign) = switch value {
        case 1e9...: (1e9, "B")
        case 1e6...: (1e6, "M")
        case 1e3...: (1e3, "K")
        default: (1.0, "")
        }
        return (value / unit).formatted(.number.precision(.fractionLength(0...2))) + sign
    }

    static func barWidth(slot: CGFloat) -> CGFloat { min(max((slot * 0.66).rounded(), 2), 40) }
}

/// Round amounts for the grid: at most four lines above zero, the highest at or above the tallest bar.
struct Scale: Equatable {
    var lines: [Double]
    var top: Double
    /// Segments from zero to the top, the same number between any two lines.
    var rows: Double
    var block: Double { top / rows }

    init(peak: Double) {
        guard peak > 0 else { (lines, top, rows) = ([], 1, 30); return }
        let least = peak / 4, power = pow(10, floor(log10(least)))
        let step = ([1, 1.5, 2, 2.5, 3, 4, 5, 10].first { $0 * power >= least * 0.999_999 } ?? 10) * power
        let count = Int((peak / step * 0.999_999).rounded(.up))
        lines = (1...count).map { Double($0) * step }
        top = Double(count) * step
        rows = Double(count * max(Int((30 / Double(count)).rounded()), 1))
    }
}

extension Steps {
    /// The segment where each model ends in each bar: six running totals per bar. Bars round to whole
    /// segments as a whole, so the parts always add up. A bar that isn't empty has at least one.
    init(stacking bars: [[ModelFamily: Double]], block: Double) {
        let families = ModelFamily.allCases
        let parts = families.count
        var result = [Double]()
        result.reserveCapacity(bars.count * parts)

        withUnsafeTemporaryAllocation(of: Double.self, capacity: parts) { remainders in
            withUnsafeTemporaryAllocation(of: Double.self, capacity: parts) { segments in
                withUnsafeTemporaryAllocation(of: Int.self, capacity: parts) { order in
                    for bar in bars {
                        var total = 0.0
                        for value in bar.values { total += value }
                        guard total > 0 else {
                            for _ in 0..<parts { result.append(0) }
                            continue
                        }
                        let count = max((total / block).rounded(), 1)
                        var floorSum = 0.0
                        for i in 0..<parts {
                            let exact = (bar[families[i]] ?? 0) / total * count
                            let whole = exact.rounded(.down)
                            segments[i] = whole
                            remainders[i] = exact - whole
                            order[i] = i
                            floorSum += whole
                        }
                        let spare = Int((count - floorSum).rounded())
                        if spare > 0 {
                            // Whole segments first, then the rest to whoever is closest to another one.
                            for i in 1..<parts {
                                let key = order[i]
                                let keyRemainder = remainders[key]
                                var j = i - 1
                                while j >= 0 && remainders[order[j]] < keyRemainder {
                                    order[j + 1] = order[j]
                                    j -= 1
                                }
                                order[j + 1] = key
                            }
                            for k in 0..<min(spare, parts) {
                                segments[order[k]] += 1
                            }
                        }
                        var sum = 0.0
                        for i in 0..<parts {
                            sum += segments[i]
                            result.append(sum)
                        }
                    }
                }
            }
        }
        self.init(result)
    }
}

private struct Bars: View, Animatable {
    var ends: Steps
    var rows: Double
    /// 0...1 over the whole entrance.
    var progress: Double
    var width: CGFloat
    var colors: [Color]
    var pointed: Int?

    nonisolated var animatableData: AnimatablePair<Steps, AnimatablePair<Double, Double>> {
        get { .init(ends, .init(rows, progress)) }
        set { ends = newValue.first; rows = newValue.second.first; progress = newValue.second.second }
    }

    var body: some View {
        let unlit = Surface.unlit
        Canvas { context, size in
            let parts = colors.count, bars = ends.values.count / parts
            guard bars > 0, rows > 0 else { return }
            let slot = size.width / CGFloat(bars), step = size.height / rows
            let tileHeight = step - 1.5
            let totalRows = Int(rows)
            for bar in 0..<bars {
                let base = bar * parts
                // Each bar starts a little after the one before it and climbs at the same speed.
                let reach = Int(((progress * 1.6 - 0.6 * Double(bar) / Double(bars)) * rows).rounded())
                let x = slot * (CGFloat(bar) + 0.5) - width / 2
                func segments(_ range: Range<Int>) -> Path {
                    Path { path in
                        for i in range { path.addTile(CGRect(x: x, y: size.height - CGFloat(i + 1) * step + 0.75, width: width, height: tileHeight)) }
                    }
                }
                var from = 0
                for part in 0..<parts {
                    let end = Int(ends.values[base + part].rounded())
                    let to = min(end, reach)
                    if to > from { context.fill(segments(from..<to), with: .color(colors[part])) }
                    from = max(from, to)
                }
                if bar == pointed, from < totalRows { context.fill(segments(from..<totalRows), with: .color(unlit)) }
            }
        }
    }
}

extension EnvironmentValues {
    /// Snapshots are drawn once, so nothing may wait for an animation.
    @Entry var isSnapshot = false
}
