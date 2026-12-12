import SwiftUI

/// Stacked bars on a quiet grid, with a firm line at zero.
///
/// The proportions follow Apple's Health and Screen Time charts: solid bars about two thirds of their
/// slot, rounded only at the top, amounts on the right. Nothing is written over the bars: pointing at
/// one puts its amount in the header and its name below it.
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

    var body: some View {
        let peak = values.map { $0.values.reduce(0, +) }.max() ?? 0
        let scale = Scale(peak: peak)
        GeometryReader { geo in
            let plot = CGSize(width: geo.size.width - Self.side, height: geo.size.height - Self.top - Self.bottom)
            let slot = plot.width / CGFloat(max(values.count, 1)), bar = Self.barWidth(slot: slot)
            ZStack(alignment: .topLeading) {
                ForEach(scale.lines, id: \.self) { value in
                    let y = Self.top + plot.height * (1 - value / scale.top)
                    Rectangle().fill(Surface.hairline).frame(width: plot.width, height: 1).offset(y: y - 0.5)
                    Text(Self.axis(value, measure: measure))
                        .fixedSize().frame(height: 14).offset(x: plot.width + 10, y: y - 7)
                }
                .transition(.opacity)
                if let pointed, values.indices.contains(pointed) {
                    UnevenRoundedRectangle(topLeadingRadius: Bars.radius(bar), topTrailingRadius: Bars.radius(bar))
                        .fill(Surface.raised)
                        .frame(width: bar, height: plot.height)
                        .offset(x: slot * (CGFloat(pointed) + 0.5) - bar / 2, y: Self.top)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: pointed)
                        .transition(.identity)
                }
                Bars(
                    levels: Steps(stacking: values), top: scale.top, progress: isSnapshot || reduceMotion ? 1 : progress, width: bar,
                    colors: ModelFamily.allCases.map(Preferences.shared.palette.color))
                    .frame(width: plot.width, height: plot.height)
                    .offset(y: Self.top)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: values)
                    .animation(.linear(duration: 0.32), value: progress)
                Rectangle().fill(Surface.secondary.opacity(0.6)).frame(width: plot.width, height: 1).offset(y: Self.top + plot.height)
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

    init(peak: Double) {
        guard peak > 0 else { (lines, top) = ([], 1); return }
        let least = peak / 4, power = pow(10, floor(log10(least)))
        let step = ([1, 1.5, 2, 2.5, 3, 4, 5, 10].first { $0 * power >= least * 0.999_999 } ?? 10) * power
        let count = Int((peak / step * 0.999_999).rounded(.up))
        lines = (1...count).map { Double($0) * step }
        top = Double(count) * step
    }
}

extension Steps {
    /// Where each model ends in each bar, counted from zero: six running totals per bar.
    init(stacking bars: [[ModelFamily: Double]]) {
        self.init(bars.flatMap { bar in
            var sum = 0.0
            return ModelFamily.allCases.map { family -> Double in
                sum += bar[family] ?? 0
                return sum
            }
        })
    }
}

private struct Bars: View, Animatable {
    var levels: Steps
    var top: Double
    /// 0...1 over the whole entrance.
    var progress: Double
    var width: CGFloat
    var colors: [Color]

    nonisolated var animatableData: AnimatablePair<Steps, AnimatablePair<Double, Double>> {
        get { .init(levels, .init(top, progress)) }
        set { levels = newValue.first; top = newValue.second.first; progress = newValue.second.second }
    }

    static func radius(_ width: CGFloat) -> CGFloat { min(4, width / 3) }

    var body: some View {
        Canvas { context, size in
            let parts = colors.count, bars = levels.values.count / parts
            guard bars > 0, top > 0 else { return }
            let slot = size.width / CGFloat(bars)
            for bar in 0..<bars {
                let ends = levels.values[bar * parts..<(bar + 1) * parts]
                guard let total = ends.last, total > 0 else { continue }
                // Each bar starts a little after the one before it.
                let turn = min(max(progress * 1.5 - 0.5 * Double(bar) / Double(bars), 0), 1)
                let scale = size.height / top * (1 - pow(1 - turn, 3))
                let x = slot * (CGFloat(bar) + 0.5) - width / 2
                let height = max(total * scale, 1)
                let radius = min(Self.radius(width), height / 2)
                var inside = context
                inside.clip(to: UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius)
                    .path(in: CGRect(x: x, y: size.height - height, width: width, height: height)))
                var from = 0.0
                for (color, end) in zip(colors, ends) where end > from {
                    let low = from * scale, high = max(end * scale, low)
                    // A sliver of background keeps neighbours apart, unless a part is too thin to spare it.
                    let gap = low > 0 && high - low > 4 ? 1.5 : 0
                    inside.fill(Path(CGRect(x: x, y: size.height - high, width: width, height: max(high - low - gap, 0.5))), with: .color(color))
                    from = end
                }
            }
        }
    }
}

extension EnvironmentValues {
    /// Snapshots are drawn once, so nothing may wait for an animation.
    @Entry var isSnapshot = false
}
