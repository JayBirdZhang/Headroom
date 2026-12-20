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
    /// About how many segments reach the top.
    var segments = 30.0

    @State private var progress = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSnapshot) private var isSnapshot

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
        let shown = isSnapshot || reduceMotion ? 1 : progress
        ChartFrame(count: values.count, peak: peak, measure: measure, labels: labels, name: name, pointed: $pointed, open: open, segments: segments) { size, scale, slot in
            Bars(
                ends: Steps(stacking: values, block: scale.block), rows: scale.rows, progress: shown, width: Self.barWidth(slot: slot),
                colors: ModelFamily.allCases.map(Preferences.shared.palette.color), pointed: pointed, plotSize: size)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: values)
                .animation(.linear(duration: 0.32), value: shown)
        }
        // Not `withAnimation`: that would also animate the window settling into its size.
        .onAppear { progress = 1 }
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

/// The grid, amounts on the right, names below and pointer hit-testing shared by both chart styles.
struct ChartFrame<Plot: View>: View {
    var count: Int
    var peak: Double
    var measure: Measure
    var labels: [Int: String]
    var name: (Int) -> String
    @Binding var pointed: Int?
    var open: ((Int) -> Void)?
    /// Bars sit behind the zero line; lines sit above it so zero stretches keep their colour.
    var baselineAbovePlot = true
    var subject = "model"
    var segments = 30.0
    @ViewBuilder var plot: (_ size: CGSize, _ scale: Scale, _ slot: CGFloat) -> Plot

    /// Room on the right for the amounts, and below for the names.
    private static var side: CGFloat { 44 }
    private static var bottom: CGFloat { 24 }
    /// Room above the top line for half its label.
    private static var top: CGFloat { 7 }

    var body: some View {
        let scale = Scale(peak: peak, segments: segments)
        GeometryReader { geo in
            let size = CGSize(width: max(geo.size.width - Self.side, 0), height: max(geo.size.height - Self.top - Self.bottom, 0))
            let slot = size.width / CGFloat(max(count, 1))
            ZStack(alignment: .topLeading) {
                ForEach(scale.lines, id: \.self) { value in
                    let y = Self.top + size.height * (1 - value / scale.top)
                    Rectangle().fill(Surface.hairline).frame(width: size.width, height: 1).offset(y: y - 0.5)
                    Text(BarChart.axis(value, measure: measure))
                        .fixedSize().frame(height: 14).offset(x: size.width + 10, y: y - 7)
                }
                .transition(.opacity)
                if !baselineAbovePlot {
                    Rectangle().fill(.white.opacity(0.45)).frame(width: size.width, height: 1).offset(y: Self.top + size.height)
                }
                plot(size, scale, slot)
                    .frame(width: size.width, height: size.height)
                    .offset(y: Self.top)
                if baselineAbovePlot {
                    Rectangle().fill(.white.opacity(0.45)).frame(width: size.width, height: 1).offset(y: Self.top + size.height)
                }
                names(slot: slot, width: size.width)
                    .offset(y: Self.top + size.height + 8)
            }
            .contentShape(.rect)
            .onContinuousHover { phase in
                var index: Int?
                if case let .active(point) = phase, point.x >= 0, point.x < size.width, count > 0 {
                    index = min(Int(point.x / slot), count - 1)
                }
                if index != pointed { pointed = index }
            }
            .onTapGesture { if let pointed, pointed >= 0, pointed < count { open?(pointed) } }
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(Surface.secondary)
        .accessibilityElement()
        .accessibilityLabel(measure == .cost ? "Cost by \(subject)" : "Tokens by \(subject)")
        .accessibilityValue("Highest \(measure.text(peak))")
    }

    /// The pointed slot's name takes the place of any that would touch it.
    private func names(slot: CGFloat, width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(labels.inOrder { $0.key < $1.key }, id: \.key) { i, text in
                let isCovered = pointed.map { $0 != i && abs(CGFloat($0 - i)) * slot < 54 || $0 == i } ?? false
                label(text, at: slot * (CGFloat(i) + 0.5), width: width).opacity(isCovered ? 0 : 1)
            }
            if let pointed, pointed >= 0, pointed < count {
                label(name(pointed), at: slot * (CGFloat(pointed) + 0.5), width: width).fontWeight(.semibold).foregroundStyle(Surface.primary)
            }
        }
        .transaction { $0.animation = nil }
    }

    private func label(_ text: String, at x: CGFloat, width: CGFloat) -> some View {
        Text(text).fixedSize().frame(width: 60, height: 14).offset(x: min(max(x, 18), width - 18) - 30)
    }
}

/// Round amounts for the grid: at most four lines above zero, the highest at or above the tallest bar.
struct Scale: Equatable {
    var lines: [Double]
    var top: Double
    /// Segments from zero to the top, the same number between any two lines.
    var rows: Double
    var block: Double { top / rows }

    init(peak: Double, segments: Double = 30) {
        guard peak > 0 else { (lines, top, rows) = ([], 1, segments); return }
        let least = peak / 4, power = pow(10, floor(log10(least)))
        let step = ([1, 1.5, 2, 2.5, 3, 4, 5, 10].first { $0 * power >= least * 0.999_999 } ?? 10) * power
        let count = Int((peak / step * 0.999_999).rounded(.up))
        lines = (1...count).map { Double($0) * step }
        top = Double(count) * step
        rows = Double(count * max(Int((segments / Double(count)).rounded()), 1))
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
    var plotSize: CGSize

    nonisolated var animatableData: AnimatablePair<Steps, AnimatablePair<Double, Double>> {
        get { .init(ends, .init(rows, progress)) }
        set { ends = newValue.first; rows = newValue.second.first; progress = newValue.second.second }
    }

    var body: some View {
        let unlit = Surface.unlit
        VectorDrawing(size: plotSize) { layers in
            let parts = colors.count, bars = ends.values.count / parts
            guard bars > 0, rows > 0 else { return }
            let slot: CGFloat = plotSize.width / CGFloat(bars), step: CGFloat = plotSize.height / CGFloat(rows)
            let tileHeight: CGFloat = step - 1.5
            let totalRows = Int(rows)
            var partPaths = Array(repeating: Path(), count: parts)
            var unlitPath = Path()
            for bar in 0..<bars {
                let base = bar * parts
                // Each bar starts a little after the one before it and climbs at the same speed.
                let wait: Double = 0.6 * Double(bar) / Double(bars)
                let reach = Int(((progress * 1.6 - wait) * rows).rounded())
                let x: CGFloat = slot * (CGFloat(bar) + 0.5) - width / 2
                func addSegments(_ range: Range<Int>, to path: inout Path) {
                    for i in range {
                        let y: CGFloat = plotSize.height - CGFloat(i + 1) * step + 0.75
                        path.addTile(CGRect(x: x, y: y, width: width, height: tileHeight))
                    }
                }
                var from = 0
                for part in 0..<parts {
                    let end = Int(ends.values[base + part].rounded())
                    let to = min(end, reach)
                    if to > from { addSegments(from..<to, to: &partPaths[part]) }
                    from = max(from, to)
                }
                if bar == pointed, from < totalRows { addSegments(from..<totalRows, to: &unlitPath) }
            }
            for part in 0..<parts {
                layers.fill(partPaths[part], with: colors[part])
            }
            layers.fill(unlitPath, with: unlit)
        }
    }
}

extension EnvironmentValues {
    /// Snapshots are drawn once, so nothing may wait for an animation.
    @Entry var isSnapshot = false
}
