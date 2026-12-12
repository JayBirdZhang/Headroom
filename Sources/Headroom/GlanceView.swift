import SwiftUI

/// What opens when the pointer rests on the notch: a sentence with the answer, and a level for each
/// weekly limit, standing up or lying down.
struct GlanceView: View {
    var gauges: [Gauge]
    var layout: GlanceLayout
    /// The height hidden behind the notch itself.
    var notchHeight: CGFloat
    var isOpen: Bool
    var hover = GlanceHover.none

    private static let width: CGFloat = 520
    private static let row: CGFloat = 40
    static let padding: CGFloat = 20

    /// The size below the notch.
    static func size(gauges: Int, layout: GlanceLayout) -> CGSize {
        CGSize(width: width, height: layout == .rows ? 106 + CGFloat(max(gauges, 1)) * row : 262)
    }

    /// The gear, measured from the panel's bottom right corner. Everything else opens the dashboard.
    static let gear = CGRect(x: 14, y: 12, width: 30, height: 28)

    var body: some View {
        let size = Self.size(gauges: gauges.count, layout: layout)
        VStack(alignment: .leading, spacing: 0) {
            headline.padding(.top, 22)
            levels.padding(.top, 14)
            Spacer(minLength: 0)
            footer
        }
        .padding(.horizontal, Self.padding)
        .padding(.top, notchHeight)
        .frame(width: size.width, height: size.height + notchHeight, alignment: .topLeading)
    }

    private var headline: some View {
        let headline = Headline.make(gauges)
        return (Text(headline.subject.isEmpty ? "" : headline.subject + " ")
            + Text(headline.warning).foregroundStyle(Surface.warningOnBlack)
            + Text(headline.rest))
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(height: 18)
    }

    @ViewBuilder private var levels: some View {
        switch layout {
        case .meters:
            HStack(alignment: .top, spacing: 0) {
                ForEach(gauges) { MeterColumn(gauge: $0, isFilled: isOpen).frame(maxWidth: .infinity, alignment: .leading) }
            }
        case .rings:
            HStack(alignment: .top, spacing: 0) {
                ForEach(gauges) { RingColumn(gauge: $0, isFilled: isOpen).frame(maxWidth: .infinity) }
            }
        case .rows:
            VStack(spacing: 0) {
                ForEach(gauges) { MeterRow(gauge: $0, isFilled: isOpen).frame(height: Self.row, alignment: .top) }
            }
        }
    }

    private var footer: some View {
        let families = ModelFamily.allCases.filter { f in gauges.contains { $0.parts.contains { $0.family == f } } }
        return HStack(spacing: 9) {
            ForEach(families) { family in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Preferences.shared.palette.onBlack(family)).frame(width: 8, height: 8)
                    Text(family.name)
                }
            }
            HStack(spacing: 4) {
                if layout == .rings { Capsule().fill(.white).frame(width: 2, height: 10) }
                else { PaceMark().fill(.white).frame(width: 5, height: 7).rotationEffect(.degrees(layout == .rows ? 90 : 0)) }
                Text("Steady use")
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                Text("Dashboard")
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(.white.opacity(hover == .dashboard ? 0.28 : 0.14), in: .rect(cornerRadius: 8))
            Image(systemName: "gearshape")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(hover == .settings ? 1 : 0.65))
                .frame(width: Self.gear.width, height: Self.gear.height)
                .background(.white.opacity(hover == .settings ? 0.2 : 0), in: .rect(cornerRadius: 8))
                .padding(.leading, -4)
                .padding(.trailing, Self.gear.minX - Self.padding)
        }
        .font(.system(size: 11))
        .foregroundStyle(.white.opacity(0.65))
        .lineLimit(1)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, Self.gear.minY)
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

/// What a click would do right now.
enum GlanceHover { case none, dashboard, settings }

extension Gauge {
    var percent: String { used.map { $0 > 0 && $0 < 0.005 ? "<1%" : "\(Int(($0 * 100).rounded()))%" } ?? "–" }

    /// The day that matters for this limit: when it empties, or when it fills up again.
    var status: String {
        if let problem { return problem }
        guard used != nil else { return "Reading" }
        if let back = blockedUntil { return "Back at \(When.time(back))" }
        if isUsedUp { return resetsAt.map { "Back \(When.hour($0))" } ?? "Used up" }
        if let out = runsOutAt { return "Runs out \(When.hour(out))" }
        return resetsAt.map { "Resets \(When.hour($0))" } ?? " "
    }

    /// How many of `count` steps are on. Any use at all lights the first.
    func lit(of count: Int) -> Int {
        guard let used, used > 0 else { return 0 }
        return min(max(Int((used * Double(count)).rounded()), 1), count)
    }

    @MainActor var colors: [(Color, Double)] {
        let total = parts.map(\.share).reduce(0, +)
        // Without history there's no model to name, so the level is plain white.
        guard total > 0 else { return [(Color(hex: 0xD4D4D8), 1)] }
        return parts.map { (Preferences.shared.palette.onBlack($0.family), $0.share / total) }
    }
}

struct MeterColumn: View {
    var gauge: Gauge
    var isFilled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(gauge.percent).font(.figure(18)).foregroundStyle(.white)
                if gauge.used != nil { Text("used").font(.system(size: 11)).foregroundStyle(.white.opacity(0.65)) }
            }
            .frame(height: 20)
            Meter(gauge: gauge, isFilled: isFilled, axis: .vertical)
                .frame(maxWidth: 150)
                .frame(height: 20 * 3.5 + 19 * 1.5)
                .padding(.trailing, 16)
                .padding(.top, 6)
            MeterLabel(gauge: gauge).padding(.top, 8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.fullName)
        .accessibilityValue("\(gauge.percent) used, \(gauge.status)")
    }
}

struct MeterRow: View {
    var gauge: Gauge
    var isFilled: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            MeterLabel(gauge: gauge).frame(width: 132, alignment: .leading)
            Meter(gauge: gauge, isFilled: isFilled, axis: .horizontal).frame(height: 26)
            Text(gauge.percent).font(.figure(16)).foregroundStyle(.white)
                .frame(width: 58, height: 20, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.fullName)
        .accessibilityValue("\(gauge.percent) used, \(gauge.status)")
    }
}

/// Whose limit it is, over the day that matters.
struct MeterLabel: View {
    var gauge: Gauge
    var alignment = HorizontalAlignment.leading

    var body: some View {
        VStack(alignment: alignment, spacing: 1) {
            (Text(gauge.name).fontWeight(.semibold).foregroundStyle(.white)
                + Text(gauge.place.map { " in \($0)" } ?? "").foregroundStyle(.white.opacity(0.65)))
                .font(.system(size: 11))
            Text(gauge.status).font(.system(size: 11))
                .foregroundStyle(gauge.needsAttention ? Surface.warningOnBlack : .white.opacity(0.65))
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.trailing, alignment == .leading ? 4 : 0)
    }
}

/// Twenty blocks, 5% each, switching on one after another. The models that used the limit share the
/// other direction, so a nearly empty meter still shows all of them.
struct Meter: View {
    var gauge: Gauge
    var isFilled: Bool
    var axis: Axis

    var body: some View {
        MeterBlocks(level: isFilled ? Double(lit) : 0, pace: gauge.pace, colors: gauge.colors, axis: axis)
            .modifier(Filling(isFilled: isFilled, lit: lit))
    }

    private var lit: Int { gauge.lit(of: MeterBlocks.count) }
}

/// Every level gets there together, one step after another, in about the time the panel takes to open.
private struct Filling: ViewModifier {
    var isFilled: Bool
    var lit: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .animation(reduceMotion || !isFilled ? nil : .linear(duration: 0.24), value: isFilled)
            .animation(reduceMotion ? nil : .linear(duration: 0.2), value: lit)
    }
}

struct RingColumn: View {
    var gauge: Gauge
    var isFilled: Bool

    var body: some View {
        let lit = gauge.lit(of: RingTicks.count)
        VStack(spacing: 9) {
            RingTicks(level: isFilled ? Double(lit) : 0, lit: lit, pace: gauge.pace, colors: gauge.colors)
                .modifier(Filling(isFilled: isFilled, lit: lit))
                .overlay {
                    VStack(spacing: -1) {
                        Text(gauge.percent).font(.figure(19)).foregroundStyle(.white)
                        if gauge.used != nil { Text("used").font(.system(size: 11)).foregroundStyle(.white.opacity(0.65)) }
                    }
                }
                .frame(width: 118, height: 118)
            MeterLabel(gauge: gauge, alignment: .center)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.fullName)
        .accessibilityValue("\(gauge.percent) used, \(gauge.status)")
    }
}

/// Forty lines around a circle, 2.5% each, lighting up clockwise from the top. Models follow one
/// another around the ring.
private struct RingTicks: View, Animatable {
    static let count = 40

    var level: Double
    /// Where the level ends up, which decides where one model's lines stop and the next one's start.
    var lit: Int
    var pace: Double?
    var colors: [(Color, Double)]
    nonisolated var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let middle = CGPoint(x: size.width / 2, y: size.height / 2), outer = size.width / 2 - 4
            func line(at turn: Double, from inner: CGFloat, to outer: CGFloat) -> Path {
                let x = sin(turn * 2 * .pi), y = -cos(turn * 2 * .pi)
                return Path {
                    $0.move(to: CGPoint(x: middle.x + x * inner, y: middle.y + y * inner))
                    $0.addLine(to: CGPoint(x: middle.x + x * outer, y: middle.y + y * outer))
                }
            }
            for i in 0..<Self.count {
                let color = level >= Double(i) + 0.5 ? color((Double(i) + 0.5) / Double(max(lit, 1))) : .white.opacity(0.18)
                context.stroke(line(at: Double(i) / Double(Self.count), from: outer - 12, to: outer), with: .color(color),
                               style: StrokeStyle(lineWidth: 3, lineCap: .round))
            }
            if let pace {
                // Between two lines, so it never hides one.
                let turn = ((min(max(pace, 0), 1) * Double(Self.count)).rounded(.down) + 0.5) / Double(Self.count)
                context.stroke(line(at: turn, from: outer - 16, to: outer + 2.5), with: .color(.white), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
    }

    private func color(_ place: Double) -> Color {
        var sum = 0.0
        for (color, share) in colors {
            sum += share
            if place <= sum { return color }
        }
        return colors.last?.0 ?? .white
    }
}

private struct MeterBlocks: View, Animatable {
    static let count = 20
    private static let gap: CGFloat = 1.5
    /// Room beside the blocks for the pace mark.
    private static let margin: CGFloat = 8

    var level: Double
    var pace: Double?
    var colors: [(Color, Double)]
    var axis: Axis
    nonisolated var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    var body: some View {
        Canvas { context, canvas in
            let isVertical = axis == .vertical
            let long = isVertical ? canvas.height : canvas.width, wide = (isVertical ? canvas.width : canvas.height) - Self.margin
            let step = (long + Self.gap) / CGFloat(Self.count)
            /// A rectangle by how far along and across the meter it is.
            func rect(_ along: CGFloat, _ length: CGFloat, _ across: CGFloat, _ width: CGFloat) -> CGRect {
                isVertical ? CGRect(x: across, y: long - along - length, width: width, height: length)
                    : CGRect(x: along, y: across, width: length, height: width)
            }
            for i in 0..<Self.count {
                let start = CGFloat(i) * step, length = step - Self.gap
                guard level >= Double(i) + 0.5 else {
                    context.fill(Path(rect(start, length, 0, wide)), with: .color(.white.opacity(0.13)))
                    continue
                }
                var across: CGFloat = 0
                for (color, share) in colors {
                    let width = wide * share, isLast = across + width > wide - 0.5
                    context.fill(Path(rect(start, length, across, max(width - (isLast ? 0 : 1), 0.5))), with: .color(color))
                    across += width
                }
            }
            if let pace {
                let mark = PaceMark().path(in: CGRect(x: 0, y: 0, width: 5, height: 7))
                let at = min(max(pace, 0), 1) * long
                context.fill(isVertical ? mark.offsetBy(dx: wide + 3, dy: long - at - 3.5)
                    : mark.applying(CGAffineTransform(rotationAngle: .pi / 2)).offsetBy(dx: at + 3.5, dy: wide + 3), with: .color(.white))
            }
        }
    }
}

/// A small pointer at where steady use would be by now.
struct PaceMark: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}
