import SwiftUI

/// Who makes each model family, for grouping the line chart's curves.
enum Maker: Int, CaseIterable, Identifiable, Hashable {
    case claude, google, openai, other

    var id: Int { rawValue }

    var name: String {
        switch self {
        case .claude: "Claude"
        case .google: "Google"
        case .openai: "OpenAI"
        case .other: "Other"
        }
    }

    init(_ family: ModelFamily) {
        switch family {
        case .opus, .sonnet, .fable: self = .claude
        case .neon, .carbon: self = .google
        case .gpt: self = .openai
        case .other: self = .other
        }
    }

    var fallbackFamily: ModelFamily {
        switch self {
        case .claude: .opus
        case .google: .neon
        case .openai: .gpt
        case .other: .other
        }
    }
}

/// One maker's values over a chart's slots, paired with the model family that colours it.
struct LineSeries: Equatable {
    var maker: Maker
    var family: ModelFamily
    var values: [Double]
    var peak: Double
    var total: Double
}

/// Smooth overlapping curves by maker on the same frame as `BarChart`.
struct LineChart: View {
    var values: [[ModelFamily: Double]]
    var measure: Measure
    var labels: [Int: String]
    var name: (Int) -> String
    @Binding var pointed: Int?
    var open: ((Int) -> Void)?

    @State private var progress = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSnapshot) private var isSnapshot

    static func series(from values: [[ModelFamily: Double]]) -> [LineSeries] {
        let count = values.count
        guard count > 0 else { return [] }
        let families = ModelFamily.allCases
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
            result.append(LineSeries(maker: maker, family: bestFamily, values: makerValues[m], peak: makerPeaks[m], total: makerTotals[m]))
        }
        return result
    }

    static func peakValue(in series: [LineSeries]) -> Double {
        series.reduce(0) { max($0, $1.peak) }
    }

    var body: some View {
        let series = Self.series(from: values)
        let peak = Self.peakValue(in: series)
        let shown = isSnapshot || reduceMotion ? 1 : progress
        let palette = Preferences.shared.palette
        let byMaker = Dictionary(uniqueKeysWithValues: series.map { ($0.maker, $0) })
        let colors = Maker.allCases.map { palette.color(byMaker[$0]?.family ?? $0.fallbackFamily) }
        // Draw the larger series first so smaller curves stay readable on top.
        let order = Maker.allCases.sorted { lhs, rhs in
            let lt = byMaker[lhs]?.total ?? 0
            let rt = byMaker[rhs]?.total ?? 0
            return lt != rt ? lt > rt : lhs.rawValue < rhs.rawValue
        }

        ChartFrame(
            count: values.count, peak: peak, measure: measure, labels: labels, name: name,
            pointed: $pointed, open: open, baselineAbovePlot: false
        ) { size, scale, _ in
            let heights = Self.normalizedHeights(count: values.count, byMaker: byMaker, top: scale.top)
            let visibility = Steps(Maker.allCases.map { byMaker[$0] != nil ? 1.0 : 0.0 })
            LinePlot(
                count: values.count, heights: heights, visibility: visibility, progress: shown,
                colors: colors, order: order, pointed: pointed, plotSize: size)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: values)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: shown)
                .overlay(alignment: .topTrailing) {
                    if series.count >= 2 {
                        // A quiet key above the top grid line stays clear of nested peaks and dense 90-day spikes.
                        HStack(spacing: 14) {
                            ForEach(series, id: \.maker) { item in
                                HStack(spacing: 5) {
                                    Capsule().fill(palette.color(item.family)).frame(width: 10, height: 2)
                                    Text(item.maker.name)
                                }
                            }
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Surface.secondary)
                        .offset(y: -22)
                        .allowsHitTesting(false)
                    }
                }
        }
        // Not `withAnimation`: that would also animate the window settling into its size.
        .onAppear { progress = 1 }
    }

    private static func normalizedHeights(count: Int, byMaker: [Maker: LineSeries], top: Double) -> Steps {
        guard count > 0, top > 0 else { return Steps() }
        var flat = [Double](repeating: 0, count: Maker.allCases.count * count)
        for maker in Maker.allCases {
            guard let s = byMaker[maker] else { continue }
            let base = maker.rawValue * count
            for i in 0..<count {
                flat[base + i] = min(max(s.values[i] / top, 0), 1)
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

private struct LinePlot: View, Animatable {
    var count: Int
    var heights: Steps
    var visibility: Steps
    var progress: Double
    var colors: [Color]
    var order: [Maker]
    var pointed: Int?
    var plotSize: CGSize

    /// Extra margin around the plot so strokes on the zero line and dots at the peak never clip.
    private static let bleed: CGFloat = 8

    nonisolated var animatableData: AnimatablePair<Steps, AnimatablePair<Steps, Double>> {
        get { .init(heights, .init(visibility, progress)) }
        set { heights = newValue.first; visibility = newValue.second.first; progress = newValue.second.second }
    }

    var body: some View {
        let hairline = Surface.secondary.opacity(0.45)
        let ring = Surface.page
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

                    struct Drawn {
                        var color: Color
                        var opacity: Double
                        var points: [CGPoint]
                        var segments: [CubicSegment]
                        var minY: CGFloat
                    }

                    var drawn: [Drawn] = []
                    drawn.reserveCapacity(order.count)

                    for maker in order {
                        let m = maker.rawValue
                        let opacity = m < visibility.values.count ? min(max(visibility.values[m], 0), 1) : 0
                        guard opacity > 0.005 else { continue }
                        let base = m * count
                        var pts: [CGPoint] = []
                        pts.reserveCapacity(count)
                        var minY = baseline
                        for i in 0..<count {
                            let idx = base + i
                            let h = idx < heights.values.count ? min(max(heights.values[idx], 0), 1) : 0
                            let x = slot * (CGFloat(i) + 0.5)
                            let y = baseline * (1 - CGFloat(h))
                            pts.append(CGPoint(x: x, y: y))
                            if y < minY { minY = y }
                        }
                        drawn.append(Drawn(color: colors[m], opacity: opacity, points: pts, segments: MonotoneSpline.segments(for: pts), minY: minY))
                    }

                    // Left-to-right entrance clip for fills and strokes.
                    let revealWidth = plotSize.width * CGFloat(min(max(progress, 0), 1))
                    var clipped = context
                    if progress < 0.999 {
                        clipped.clip(to: Path(CGRect(x: -bleed, y: -bleed, width: revealWidth + bleed, height: plotSize.height + bleed * 2)))
                    }

                    for item in drawn {
                        var layer = clipped
                        layer.opacity = item.opacity
                        if item.points.count == 1 {
                            let p = item.points[0]
                            layer.fill(Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)), with: .color(item.color))
                        } else if !item.segments.isEmpty {
                            let fill = MonotoneSpline.fillPath(for: item.segments, baseline: baseline)
                            let gradient = Gradient(stops: [
                                .init(color: item.color.opacity(0.22), location: 0),
                                .init(color: item.color.opacity(0.02), location: 1),
                            ])
                            layer.fill(fill, with: .linearGradient(gradient, startPoint: CGPoint(x: 0, y: max(item.minY, 0)), endPoint: CGPoint(x: 0, y: baseline)))
                            let stroke = MonotoneSpline.strokePath(for: item.segments)
                            layer.stroke(stroke, with: .color(item.color), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        }
                    }

                    // Pointing hairline and dots on each line.
                    if let pointed, pointed >= 0, pointed < count {
                        let x = slot * (CGFloat(pointed) + 0.5)
                        var line = Path()
                        line.move(to: CGPoint(x: x, y: 0))
                        line.addLine(to: CGPoint(x: x, y: baseline))
                        context.stroke(line, with: .color(hairline), lineWidth: 1)

                        for item in drawn {
                            let p = item.points[pointed]
                            var dotLayer = context
                            dotLayer.opacity = item.opacity
                            dotLayer.fill(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(ring))
                            dotLayer.fill(Path(ellipseIn: CGRect(x: p.x - 3.25, y: p.y - 3.25, width: 6.5, height: 6.5)), with: .color(item.color))
                        }
                    }
                }
                .frame(width: plotSize.width + bleed * 2, height: plotSize.height + bleed * 2)
            }
    }
}
