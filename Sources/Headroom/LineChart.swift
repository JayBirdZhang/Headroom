import SwiftUI

/// Who makes each model family, for grouping the line chart's curves.
enum Maker: Int, CaseIterable, Identifiable, Hashable {
    case claude, google, openai, xai, other

    var id: Int { rawValue }

    var name: String {
        switch self {
        case .claude: "Claude"
        case .google: "Google"
        case .openai: "OpenAI"
        case .xai: "xAI"
        case .other: "Other"
        }
    }

    init(_ family: ModelFamily) {
        switch family {
        case .opus, .sonnet, .fable: self = .claude
        case .neon, .carbon: self = .google
        case .gpt: self = .openai
        case .grok: self = .xai
        case .other: self = .other
        }
    }

    var fallbackFamily: ModelFamily {
        switch self {
        case .claude: .opus
        case .google: .neon
        case .openai: .gpt
        case .xai: .grok
        case .other: .other
        }
    }
}

/// One curve's values over a chart's slots, paired with the model family that colours it.
struct LineSeries: Equatable {
    var maker: Maker
    var family: ModelFamily
    var name: String
    var values: [Double]
    var peak: Double
    var total: Double
}

/// Smooth overlapping curves by maker (or by model when all usage comes from one maker) on the same frame as `BarChart`.
struct LineChart: View {
    var values: [[ModelFamily: Double]]
    var measure: Measure
    var labels: [Int: String]
    var name: (Int) -> String
    @Binding var pointed: Int?
    var open: ((Int) -> Void)?
    var byModel = false

    @State private var progress = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.accessibilityDifferentiateWithoutColor) private var withoutColor

    static func series(from values: [[ModelFamily: Double]], byModel: Bool = false) -> [LineSeries] {
        let count = values.count
        guard count > 0 else { return [] }
        let families = ModelFamily.allCases
        if byModel {
            var familyValues = Array(repeating: [Double](repeating: 0, count: count), count: families.count)
            var familyPeaks = [Double](repeating: 0, count: families.count)
            var familyTotals = [Double](repeating: 0, count: families.count)

            for (i, slot) in values.enumerated() {
                for (family, raw) in slot {
                    let v = max(raw, 0)
                    guard v > 0 else { continue }
                    let f = family.rawValue
                    familyValues[f][i] += v
                    if familyValues[f][i] > familyPeaks[f] { familyPeaks[f] = familyValues[f][i] }
                    familyTotals[f] += v
                }
            }

            var result: [LineSeries] = []
            result.reserveCapacity(families.count)
            for family in families {
                let f = family.rawValue
                guard familyPeaks[f] > 0 else { continue }
                result.append(LineSeries(
                    maker: Maker(family), family: family, name: family.name,
                    values: familyValues[f], peak: familyPeaks[f], total: familyTotals[f]))
            }
            return result
        }

        var familyTotals = [Double](repeating: 0, count: families.count)
        var makerValues = Array(repeating: [Double](repeating: 0, count: count), count: Maker.allCases.count)
        var makerPeaks = [Double](repeating: 0, count: Maker.allCases.count)
        var makerTotals = [Double](repeating: 0, count: Maker.allCases.count)

        for (i, slot) in values.enumerated() {
            for (family, raw) in slot {
                let v = max(raw, 0)
                guard v > 0 else { continue }
                let m = Maker(family).rawValue
                familyTotals[family.rawValue] += v
                makerValues[m][i] += v
            }
            for m in 0..<Maker.allCases.count {
                let v = makerValues[m][i]
                if v > makerPeaks[m] { makerPeaks[m] = v }
                makerTotals[m] += v
            }
        }

        var result: [LineSeries] = []
        result.reserveCapacity(Maker.allCases.count)
        for maker in Maker.allCases {
            let m = maker.rawValue
            guard makerPeaks[m] > 0 else { continue }
            var bestFamily = maker.fallbackFamily
            var bestTotal = -1.0
            for family in families where Maker(family) == maker {
                let total = familyTotals[family.rawValue]
                if total > bestTotal {
                    bestTotal = total
                    bestFamily = family
                }
            }
            result.append(LineSeries(
                maker: maker, family: bestFamily, name: maker.name,
                values: makerValues[m], peak: makerPeaks[m], total: makerTotals[m]))
        }
        return result
    }

    static func peakValue(in series: [LineSeries]) -> Double {
        series.reduce(0) { max($0, $1.peak) }
    }

    var body: some View {
        let series = Self.series(from: values, byModel: byModel)
        let peak = Self.peakValue(in: series)
        let shown = isSnapshot || reduceMotion ? 1 : progress
        let palette = Preferences.shared.palette
        let bySlot = Self.slots(from: series, byModel: byModel)
        let colors: [Color] = byModel
            ? ModelFamily.allCases.map(palette.color)
            : Maker.allCases.map { palette.color(bySlot[$0.rawValue]?.family ?? $0.fallbackFamily) }
        // Draw the larger series first so smaller curves stay readable on top.
        let order = (0..<bySlot.count).inOrder { lhs, rhs in
            let lt = bySlot[lhs]?.total ?? 0
            let rt = bySlot[rhs]?.total ?? 0
            return lt != rt ? lt > rt : lhs < rhs
        }

        ChartFrame(
            count: values.count, peak: peak, measure: measure, labels: labels, name: name,
            pointed: $pointed, open: open, baselineAbovePlot: false, subject: byModel ? "model" : "maker"
        ) { size, scale, _ in
            let heights = Self.normalizedHeights(count: values.count, bySlot: bySlot, top: scale.top)
            let visibility = Steps(bySlot.map { $0 != nil ? 1.0 : 0.0 })
            let dashes = Self.dashes(for: bySlot, byModel: byModel && withoutColor)
            LinePlot(
                count: values.count, heights: heights, visibility: visibility, progress: shown,
                colors: colors, dashes: dashes, order: order, plotSize: size)
                .overlay(alignment: .topLeading) {
                    if let pointed, pointed >= 0, pointed < values.count {
                        PointedSlot(slot: pointed, count: values.count, heights: heights, visibility: visibility, colors: colors, order: order, plotSize: size)
                            .transition(.identity)
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: values)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: shown)
                .overlay(alignment: .topTrailing) {
                    if series.count >= 2 {
                        // A quiet key above the top grid line stays clear of nested peaks and dense 90-day spikes.
                        Key(items: series.map { .init(name: $0.name, color: palette.color($0.family), dash: dashes[byModel ? $0.family.rawValue : $0.maker.rawValue]) })
                            .equatable()
                            .offset(y: -22)
                            .allowsHitTesting(false)
                    }
                }
        }
        // Not `withAnimation`: that would also animate the window settling into its size.
        .onAppear { progress = 1 }
    }

    /// Distinct stroke patterns when drawing multiple models, ordered by `ModelFamily` so a model keeps
    /// the same stroke between the full range and an open day. Only for people who ask macOS to
    /// differentiate without color: solid lines are calmer, and the list beside them names every model.
    static func dashes(for bySlot: [LineSeries?], byModel: Bool) -> [[CGFloat]] {
        let empty = Array(repeating: [CGFloat](), count: bySlot.count)
        guard byModel else { return empty }
        let active = bySlot.indices.filter { bySlot[$0] != nil }
        guard active.count >= 2 else { return empty }
        let patterns: [[CGFloat]] = [[], [6, 4.5], [0.5, 4.5], [6, 4, 0.5, 4], [10, 4.5], [3, 4], [8, 3, 2, 3]]
        var result = empty
        for (rank, slot) in active.enumerated() {
            result[slot] = patterns[min(rank, patterns.count - 1)]
        }
        return result
    }

    private static func slots(from series: [LineSeries], byModel: Bool) -> [LineSeries?] {
        var result = [LineSeries?](repeating: nil, count: byModel ? ModelFamily.allCases.count : Maker.allCases.count)
        for item in series { result[byModel ? item.family.rawValue : item.maker.rawValue] = item }
        return result
    }

    private static func normalizedHeights(count: Int, bySlot: [LineSeries?], top: Double) -> Steps {
        guard count > 0, top > 0 else { return Steps() }
        var flat = [Double](repeating: 0, count: bySlot.count * count)
        for (slot, item) in bySlot.enumerated() {
            guard let item else { continue }
            let base = slot * count
            for i in 0..<count {
                flat[base + i] = min(max(item.values[i] / top, 0), 1)
            }
        }
        return Steps(flat)
    }
}

/// One cubic Bézier segment of a monotone spline.
struct CubicSegment: Equatable {
    var p0, c1, c2, p3: CGPoint

    func point(at t: CGFloat) -> CGPoint {
        let u = 1 - t
        let u2 = u * u, t2 = t * t
        let x = u2 * u * p0.x + 3 * u2 * t * c1.x + 3 * u * t2 * c2.x + t2 * t * p3.x
        let y = u2 * u * p0.y + 3 * u2 * t * c1.y + 3 * u * t2 * c2.y + t2 * t * p3.y
        return CGPoint(x: x, y: y)
    }
}

/// Monotone cubic Hermite interpolation (Fritsch-Carlson with harmonic interior tangents).
/// Never overshoots a data point and keeps zero stretches flat on zero.
enum MonotoneSpline {
    static func segments(for points: [CGPoint]) -> [CubicSegment] {
        let n = points.count
        guard n >= 2 else { return [] }
        if n == 2 {
            let p0 = points[0], p1 = points[1]
            let dx = (p1.x - p0.x) / 3, dy = (p1.y - p0.y) / 3
            return [CubicSegment(p0: p0, c1: CGPoint(x: p0.x + dx, y: p0.y + dy), c2: CGPoint(x: p1.x - dx, y: p1.y - dy), p3: p1)]
        }

        var dx = [CGFloat](repeating: 0, count: n - 1)
        var d = [CGFloat](repeating: 0, count: n - 1)
        for k in 0..<(n - 1) {
            dx[k] = points[k + 1].x - points[k].x
            d[k] = dx[k] > 0 ? (points[k + 1].y - points[k].y) / dx[k] : 0
        }

        var m = [CGFloat](repeating: 0, count: n)
        m[0] = d[0]
        m[n - 1] = d[n - 2]
        for k in 1..<(n - 1) {
            if d[k - 1] * d[k] <= 0 {
                m[k] = 0
            } else {
                let w1 = 2 * dx[k] + dx[k - 1]
                let w2 = dx[k] + 2 * dx[k - 1]
                m[k] = (w1 + w2) / (w1 / d[k - 1] + w2 / d[k])
            }
        }

        // Clamp tangents inside the radius-3 monotonicity circle.
        for k in 0..<(n - 1) {
            if d[k] == 0 {
                m[k] = 0
                m[k + 1] = 0
            } else {
                let a = max(m[k] / d[k], 0)
                let b = max(m[k + 1] / d[k], 0)
                if m[k] / d[k] < 0 { m[k] = 0 }
                if m[k + 1] / d[k] < 0 { m[k + 1] = 0 }
                let sq = a * a + b * b
                if sq > 9 {
                    let tau = 3 / sq.squareRoot()
                    m[k] = tau * a * d[k]
                    m[k + 1] = tau * b * d[k]
                }
            }
        }

        var result: [CubicSegment] = []
        result.reserveCapacity(n - 1)
        for k in 0..<(n - 1) {
            let h = dx[k] / 3
            result.append(CubicSegment(
                p0: points[k],
                c1: CGPoint(x: points[k].x + h, y: points[k].y + h * m[k]),
                c2: CGPoint(x: points[k + 1].x - h, y: points[k + 1].y - h * m[k + 1]),
                p3: points[k + 1]))
        }
        return result
    }

    static func strokePath(for segments: [CubicSegment]) -> Path {
        Path { path in
            guard let first = segments.first else { return }
            path.move(to: first.p0)
            for seg in segments { path.addCurve(to: seg.p3, control1: seg.c1, control2: seg.c2) }
        }
    }

    static func fillPath(for segments: [CubicSegment], baseline: CGFloat) -> Path {
        Path { path in
            guard let first = segments.first, let last = segments.last else { return }
            path.move(to: first.p0)
            for seg in segments { path.addCurve(to: seg.p3, control1: seg.c1, control2: seg.c2) }
            path.addLine(to: CGPoint(x: last.p3.x, y: baseline))
            path.addLine(to: CGPoint(x: first.p0.x, y: baseline))
            path.closeSubpath()
        }
    }
}

/// The names of the lines, each after a bit of its stroke. One drawing, as stacks of texts and shapes took longer than
/// all the lines together, and compared, as pointing at a day changes nothing in it.
private struct Key: View, Equatable {
    struct Item: Equatable {
        var name: String
        var color: Color
        var dash: [CGFloat]
    }

    var items: [Item]

    var body: some View {
        Canvas { context, size in
            var x = size.width
            for item in items.reversed() {
                let text = context.resolve(Text(item.name).font(.system(size: 11, weight: .medium)).foregroundStyle(Surface.secondary))
                let width = (text.measure(in: size).width * context.environment.displayScale).rounded(.up) / context.environment.displayScale
                x -= width
                context.draw(text, at: CGPoint(x: x, y: size.height / 2), anchor: .leading)
                x -= 5
                if item.dash.isEmpty {
                    x -= 10
                    context.fill(Capsule().path(in: CGRect(x: x, y: size.height / 2 - 1, width: 10, height: 2)), with: .color(item.color))
                } else {
                    let isDashDot = item.dash.count > 2, length: CGFloat = isDashDot ? 16 : 14
                    x -= length
                    var line = Path()
                    line.move(to: CGPoint(x: x + 1.5, y: size.height / 2))
                    line.addLine(to: CGPoint(x: x + length - 1.5, y: size.height / 2))
                    let keyDash: [CGFloat] = isDashDot ? [5, 4, 0.5, 4] : item.dash[0] <= 1 ? [0.5, 4.5] : [4.5, 4.5]
                    context.stroke(line, with: .color(item.color), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: keyDash))
                }
                x -= items.count > 3 ? 11 : 14
            }
        }
        .frame(height: 14)
    }
}

private struct LinePlot: View, Animatable {
    var count: Int
    var heights: Steps
    var visibility: Steps
    var progress: Double
    var colors: [Color]
    var dashes: [[CGFloat]]
    var order: [Int]
    var plotSize: CGSize

    /// Extra margin around the plot so strokes on the zero line and dots at the peak never clip.
    static let bleed: CGFloat = 8

    nonisolated var animatableData: AnimatablePair<Steps, AnimatablePair<Steps, Double>> {
        get { .init(heights, .init(visibility, progress)) }
        set { heights = newValue.first; visibility = newValue.second.first; progress = newValue.second.second }
    }

    var body: some View {
        let bleed = Self.bleed

        // Keep layout frame exact and center the slightly larger Canvas so (bleed, bleed) maps to (0, 0).
        Color.clear
            .frame(width: plotSize.width, height: plotSize.height)
            .overlay {
                Canvas { context, _ in
                    guard count > 0, plotSize.width > 0, plotSize.height > 0 else { return }
                    let slot = plotSize.width / CGFloat(count)
                    let baseline = plotSize.height
                    context.translateBy(x: bleed, y: bleed)

                    // Left-to-right entrance clip for fills and strokes.
                    if progress < 0.999 {
                        let width = plotSize.width * CGFloat(min(max(progress, 0), 1))
                        context.clip(to: Path(CGRect(x: -bleed, y: -bleed, width: width + bleed, height: plotSize.height + bleed * 2)))
                    }

                    for series in order {
                        let opacity = series < visibility.values.count ? min(max(visibility.values[series], 0), 1) : 0
                        guard opacity > 0.005 else { continue }
                        let points = (0..<count).map { i in
                            let place = series * count + i
                            let height = place < heights.values.count ? min(max(heights.values[place], 0), 1) : 0
                            return CGPoint(x: slot * (CGFloat(i) + 0.5), y: baseline * (1 - CGFloat(height)))
                        }
                        var layer = context
                        layer.opacity = opacity
                        let color = colors[series]
                        if count == 1 {
                            layer.fill(Path(ellipseIn: CGRect(x: points[0].x - 3.5, y: points[0].y - 3.5, width: 7, height: 7)), with: .color(color))
                            continue
                        }
                        let segments = MonotoneSpline.segments(for: points), top = points.reduce(baseline) { min($0, $1.y) }
                        let gradient = Gradient(colors: [color.opacity(0.22), color.opacity(0.02)])
                        layer.fill(
                            MonotoneSpline.fillPath(for: segments, baseline: baseline),
                            with: .linearGradient(gradient, startPoint: CGPoint(x: 0, y: max(top, 0)), endPoint: CGPoint(x: 0, y: baseline)))
                        layer.stroke(
                            MonotoneSpline.strokePath(for: segments), with: .color(color),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round, dash: dashes[series]))
                    }
                }
                .frame(width: plotSize.width + bleed * 2, height: plotSize.height + bleed * 2)
            }
    }
}

/// The hairline through what's pointed at, and a dot on each line. On its own, so that pointing never draws the lines again.
private struct PointedSlot: View, Animatable {
    var slot: Int
    var count: Int
    var heights: Steps
    var visibility: Steps
    var colors: [Color]
    var order: [Int]
    var plotSize: CGSize

    nonisolated var animatableData: AnimatablePair<Steps, Steps> {
        get { .init(heights, visibility) }
        set { heights = newValue.first; visibility = newValue.second }
    }

    var body: some View {
        let hairline = Surface.secondary.opacity(0.45), ring = Surface.page, bleed = LinePlot.bleed
        let middle = plotSize.width / CGFloat(count) * (CGFloat(slot) + 0.5), left = middle.rounded() - bleed
        Canvas { context, _ in
            context.translateBy(x: -left, y: bleed)
            var line = Path()
            line.move(to: CGPoint(x: middle, y: 0))
            line.addLine(to: CGPoint(x: middle, y: plotSize.height))
            context.stroke(line, with: .color(hairline), lineWidth: 1)

            for series in order {
                let place = series * count + slot
                let opacity = series < visibility.values.count ? min(max(visibility.values[series], 0), 1) : 0
                guard opacity > 0.005, place < heights.values.count else { continue }
                let y = plotSize.height * (1 - min(max(heights.values[place], 0), 1))
                var dot = context
                dot.opacity = opacity
                dot.fill(Path(ellipseIn: CGRect(x: middle - 5, y: y - 5, width: 10, height: 10)), with: .color(ring))
                dot.fill(Path(ellipseIn: CGRect(x: middle - 3.25, y: y - 3.25, width: 6.5, height: 6.5)), with: .color(colors[series]))
            }
        }
        .frame(width: bleed * 2, height: plotSize.height + bleed * 2)
        .offset(x: left, y: -bleed)
        .transaction { $0.animation = nil }
    }
}
