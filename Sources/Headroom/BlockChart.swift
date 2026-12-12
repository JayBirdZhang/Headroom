import SwiftUI

/// Bars built from equal blocks, the same unit as the meters in the notch. Blocks switch on from the
/// bottom, in a quick wave from left to right, and switch on or off when the numbers change.
struct BlockChart: View {
    enum Unit { case money, tokens }

    var values: [[ModelFamily: Double]]
    var unit: Unit
    /// Text under some of the bars.
    var labels: [Int: String]
    @Binding var pointed: Int?
    var open: (Int) -> Void

    @State private var progress = 0.0
    @State private var local: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSnapshot) private var isSnapshot

    /// The most blocks a bar can have. The tallest bar always fills the chart.
    private static let most = 30.0
    private static let axis: CGFloat = 22
    /// Room above the tallest bar for its amount.
    private static let top: CGFloat = 20

    var body: some View {
        let totals = values.map { $0.values.reduce(0, +) }
        let peak = totals.max() ?? 0
        let size = Self.blockSize(peak: peak, unit: unit)
        let blocks = max((peak / size).rounded(.up), 8)
        let marked = pointed ?? local
        VStack(spacing: 0) {
            GeometryReader { geo in
                let slot = geo.size.width / CGFloat(max(values.count, 1))
                let inset: CGFloat = unit == .money ? 22 : 38
                let plot = geo.size.height - Self.top
                ZStack(alignment: .topLeading) {
                    if let marked, values.indices.contains(marked) {
                        RoundedRectangle(cornerRadius: 6).fill(Surface.raised)
                            .frame(width: max(slot, 8) + 2, height: geo.size.height)
                            .offset(x: slot * (CGFloat(marked) + 0.5) - (max(slot, 8) + 2) / 2)
                    }
                    ForEach(ModelFamily.allCases) { family in
                        Blocks(levels: BarLevels(values, family: family, block: size), progress: isSnapshot || reduceMotion ? 1 : progress, blocks: blocks)
                            .fill(Preferences.shared.palette.color(family))
                            .frame(height: plot)
                            .offset(y: Self.top)
                            .animation(reduceMotion ? nil : .linear(duration: 0.28), value: values)
                            .animation(.linear(duration: 0.7), value: progress)
                    }
                    if let mark = marked ?? totals.firstIndex(of: peak), totals.indices.contains(mark), totals[mark] > 0 {
                        let height = CGFloat(max((totals[mark] / size).rounded(), 1) / blocks) * plot
                        Text(unit == .money ? money(totals[mark]) : tokens(totals[mark]))
                            .font(.system(size: 11, weight: .medium)).monospacedDigit()
                            .foregroundStyle(marked == nil ? Surface.secondary : Surface.primary)
                            .fixedSize()
                            .position(x: min(max(slot * (CGFloat(mark) + 0.5), inset), geo.size.width - inset), y: max(plot - height, 0) + Self.top - 10)
                            .opacity(isSnapshot || reduceMotion ? 1 : progress)
                            .animation(nil, value: marked)
                            .animation(.linear(duration: 0.2).delay(0.6), value: progress)
                    }
                }
                .contentShape(.rect)
                .onContinuousHover { phase in
                    if case let .active(point) = phase, !values.isEmpty {
                        point2bar(Int(point.x / slot))
                    } else { pointed = nil; local = nil }
                }
                .onTapGesture { if let marked, values.indices.contains(marked) { open(marked) } }
                .overlay(alignment: .bottomLeading) {
                    ForEach(labels.sorted { $0.key < $1.key }, id: \.key) { i, text in
                        Text(text).fixedSize()
                            .position(x: min(max(slot * (CGFloat(i) + 0.5), 16), geo.size.width - 16), y: geo.size.height + Self.axis / 2 + 2)
                    }
                    .allowsHitTesting(false)
                }
            }
            Color.clear.frame(height: Self.axis)
            Text(peak > 0 ? "One block is \(unit == .money ? money(size).replacingOccurrences(of: ".00", with: "") : tokens(size))" : "Nothing here")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        }
        .font(.system(size: 11))
        .foregroundStyle(Surface.secondary)
        // Not `withAnimation`: that would also animate the window settling into its size.
        .onAppear { progress = 1 }
        .accessibilityElement()
        .accessibilityLabel(unit == .money ? "Cost per day by model" : "Tokens per hour by model")
        .accessibilityValue("Highest \(unit == .money ? money(peak) : tokens(peak))")
    }

    private func point2bar(_ i: Int) {
        let i = min(max(i, 0), values.count - 1)
        if pointed != i { pointed = i }
        if local != i { local = i }
    }

    /// A round amount that fits the tallest bar into the blocks there are.
    static func blockSize(peak: Double, unit: Unit) -> Double {
        let least = max(peak / most, unit == .money ? 0.01 : 1)
        let power = pow(10, floor(log10(least)))
        return ([1, 2, 5, 10].first { $0 * power >= least * 0.999_999 } ?? 10) * power
    }
}

/// Where one model's blocks start and end in every bar, as numbers SwiftUI can animate.
struct BarLevels: VectorArithmetic {
    var ends: [Double] = []

    init() {}

    /// Bars round to whole blocks as a whole, so the parts always add up to the bar. A bar that isn't
    /// empty has at least one.
    init(_ values: [[ModelFamily: Double]], family: ModelFamily, block: Double) {
        ends = values.flatMap { bar -> [Double] in
            let total = bar.values.reduce(0, +)
            guard total > 0 else { return [0, 0] }
            let count = max((total / block).rounded(), 1)
            func blocks(upTo limit: Int) -> Double {
                let sum = bar.reduce(0) { $0 + ($1.key.rawValue < limit ? $1.value : 0) }
                return (sum / total * count).rounded()
            }
            return [blocks(upTo: family.rawValue), blocks(upTo: family.rawValue + 1)]
        }
    }

    static let zero = BarLevels()
    var magnitudeSquared: Double { ends.reduce(0) { $0 + $1 * $1 } }
    mutating func scale(by rhs: Double) { for i in ends.indices { ends[i] *= rhs } }
    static func + (a: Self, b: Self) -> Self { combine(a, b, +) }
    static func - (a: Self, b: Self) -> Self { combine(a, b, -) }

    private static func combine(_ a: Self, _ b: Self, _ f: (Double, Double) -> Double) -> Self {
        var result = BarLevels()
        result.ends = (0..<max(a.ends.count, b.ends.count)).map { f($0 < a.ends.count ? a.ends[$0] : 0, $0 < b.ends.count ? b.ends[$0] : 0) }
        return result
    }
}

private struct Blocks: Shape {
    var levels: BarLevels
    /// 0...1 over the whole entrance.
    var progress: Double
    var blocks: Double

    var animatableData: AnimatablePair<BarLevels, AnimatablePair<Double, Double>> {
        get { .init(levels, .init(progress, blocks)) }
        set { levels = newValue.first; progress = newValue.second.first; blocks = newValue.second.second }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let bars = levels.ends.count / 2
        guard bars > 0 else { return path }
        let slot = rect.width / CGFloat(bars), gap: CGFloat = bars > 60 ? 2 : bars > 10 ? 4 : 12
        let step = rect.height / CGFloat(max(blocks, 1))
        for bar in 0..<bars {
            // Each bar starts a little after the one before it and climbs at the same speed.
            let reach = (progress * 1.6 - 0.6 * Double(bar) / Double(bars)) * blocks
            let from = Int(levels.ends[bar * 2].rounded()), to = Int(min(levels.ends[bar * 2 + 1], reach).rounded())
            guard to > from else { continue }
            for block in from..<to {
                path.addRect(CGRect(
                    x: rect.minX + slot * CGFloat(bar) + gap / 2, y: rect.maxY - CGFloat(block + 1) * step + 1.5,
                    width: slot - gap, height: step - 1.5))
            }
        }
        return path
    }
}

extension EnvironmentValues {
    /// Snapshots are drawn once, so nothing may wait for an animation.
    @Entry var isSnapshot = false
}
