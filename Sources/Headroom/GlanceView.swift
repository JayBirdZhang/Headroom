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

    private static let column: CGFloat = 110
    private static let row: CGFloat = 40
    static let padding: CGFloat = 20

    /// The size below the notch.
    static func size(gauges: Int, layout: GlanceLayout) -> CGSize {
        switch layout {
        case .meters: CGSize(width: max(CGFloat(gauges) * column + 2 * padding, 380), height: 250)
        case .rows: CGSize(width: 480, height: 102 + CGFloat(max(gauges, 1)) * row)
        }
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
        let items = Array(gauges.enumerated())
        switch layout {
        case .meters:
            HStack(alignment: .top, spacing: 0) {
                ForEach(items, id: \.element.id) { i, gauge in
                    MeterColumn(gauge: gauge, isFilled: isOpen, delay: Double(i) * 0.06).frame(width: Self.column, alignment: .leading)
                }
            }
        case .rows:
            VStack(spacing: 0) {
                ForEach(items, id: \.element.id) { i, gauge in
                    MeterRow(gauge: gauge, isFilled: isOpen, delay: Double(i) * 0.06).frame(height: Self.row, alignment: .top)
                }
            }
        }
    }

    private var footer: some View {
        let families = ModelFamily.allCases.filter { f in gauges.contains { $0.parts.contains { $0.family == f } } }
        return HStack(spacing: 10) {
            ForEach(families) { family in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Preferences.shared.palette.onBlack(family)).frame(width: 8, height: 8)
                    Text(family.name)
                }
            }
            HStack(spacing: 4) {
                PaceMark().fill(.white).frame(width: 5, height: 7)
                Text("Steady use")
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                Text("Open dashboard")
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
    var percent: String { used.map { "\(Int(($0 * 100).rounded()))%" } ?? "–" }

    /// The day that matters for this limit: when it empties, or when it fills up again.
    var status: String {
        if let problem { return problem }
        guard used != nil else { return "Reading" }
        if let back = blockedUntil { return "Back at \(When.time(back))" }
        if isUsedUp { return resetsAt.map { "Back \(When.hour($0))" } ?? "Used up" }
        if let out = runsOutAt { return "Runs out \(When.hour(out))" }
        return resetsAt.map { "Resets \(When.hour($0))" } ?? " "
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
    var delay: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(gauge.percent).font(.figure(18)).foregroundStyle(.white)
                Text("used").font(.system(size: 11)).foregroundStyle(.white.opacity(0.65))
            }
            .frame(height: 20)
            Meter(gauge: gauge, isFilled: isFilled, delay: delay, axis: .vertical)
                .frame(width: 88, height: 20 * 3.5 + 19 * 1.5)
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
    var delay: Double

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            MeterLabel(gauge: gauge).frame(width: 132, alignment: .leading)
            Meter(gauge: gauge, isFilled: isFilled, delay: delay, axis: .horizontal).frame(height: 26)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            (Text(gauge.name).fontWeight(.semibold).foregroundStyle(.white)
                + Text(gauge.place.map { " in \($0)" } ?? "").foregroundStyle(.white.opacity(0.65)))
                .font(.system(size: 11.5))
            Text(gauge.status).font(.system(size: 11))
                .foregroundStyle(gauge.needsAttention ? Surface.warningOnBlack : .white.opacity(0.65))
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.trailing, 4)
    }
}

/// Twenty blocks, 5% each, switching on one after another. The models that used the limit share the
/// other direction, so a nearly empty meter still shows all of them.
struct Meter: View {
    var gauge: Gauge
    var isFilled: Bool
    var delay: Double
    var axis: Axis
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        MeterBlocks(level: isFilled ? Double(lit) : 0, pace: gauge.pace, colors: gauge.colors, axis: axis)
            // Steady, like a level climbing: every block takes the same time.
            .animation(reduceMotion || !isFilled ? nil : .linear(duration: 0.12 + Double(lit) * 0.032).delay(0.1 + delay), value: isFilled)
            .animation(reduceMotion ? nil : .linear(duration: 0.3), value: lit)
    }

    /// Whole blocks only. Any use at all lights the first.
    private var lit: Int {
        guard let used = gauge.used, used > 0 else { return 0 }
        return min(max(Int((used * Double(MeterBlocks.count)).rounded()), 1), MeterBlocks.count)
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
