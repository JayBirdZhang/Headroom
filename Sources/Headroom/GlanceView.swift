import SwiftUI

/// What opens when the pointer rests on the notch: a sentence with the answer, the five-hour limit of
/// each app drawn large, with its weekly limit as a row of smaller segments around or beside it.
struct GlanceView: View {
    var gauges: [Gauge]
    var layout: GlanceLayout
    /// The height hidden behind the notch itself.
    var notchHeight: CGFloat
    var isOpen: Bool
    var hover = GlanceHover.none

    static let padding: CGFloat = 20
    /// The size below the notch.
    static let size = CGSize(width: 520, height: 258)

    /// The gear, measured from the panel's bottom right corner. Everything else opens the dashboard.
    static let gear = CGRect(x: 14, y: 12, width: 30, height: 28)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headline.padding(.top, 22)
            GaugeRow(gauges: gauges, layout: layout, isFilled: isOpen).padding(.top, 12)
            Spacer(minLength: 0)
            footer
        }
        .padding(.horizontal, Self.padding)
        .padding(.top, notchHeight)
        .frame(width: Self.size.width, height: Self.size.height + notchHeight, alignment: .topLeading)
    }

    private var headline: some View {
        let headline = Headline.make(gauges)
        return (Text(headline.subject.isEmpty ? "" : headline.subject + " ")
            + Text(headline.warning).foregroundStyle(Surface.warning)
            + Text(headline.rest))
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(height: 18)
    }

    private var footer: some View {
        let families = ModelFamily.allCases.filter { f in gauges.contains { $0.parts.contains { $0.family == f } } }
        return HStack(spacing: 9) {
            ForEach(families) { family in
                HStack(spacing: 4) {
                    Rectangle().fill(Preferences.shared.palette.color(family)).frame(width: 8, height: 8)
                    Text(family.name)
                }
            }
            HStack(spacing: 4) {
                switch layout {
                case .rings: Rectangle().fill(.white).frame(width: 2, height: 10)
                case .meters: PaceMark().fill(.white).frame(width: 5, height: 7)
                }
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
            .background(hover == .dashboard ? Surface.chosen : Surface.raised, in: .rect(cornerRadius: 8))
            Image(systemName: "gearshape")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(hover == .settings ? 1 : 0.65))
                .frame(width: Self.gear.width, height: Self.gear.height)
                .background(Surface.chosen.opacity(hover == .settings ? 1 : 0), in: .rect(cornerRadius: 8))
                .padding(.leading, -4)
                .padding(.trailing, Self.gear.minX - Self.padding)
        }
        .font(.system(size: 11))
        .foregroundStyle(Surface.secondary)
        .lineLimit(1)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, Self.gear.minY)
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

/// What a click would do right now.
enum GlanceHover { case none, dashboard, settings }

extension Limit {
    var percent: String { used.map { $0 > 0 && $0 < 0.005 ? "<1%" : "\(Int(($0 * 100).rounded()))%" } ?? "–" }

    /// How many of `count` steps are on. Any use at all lights the first.
    func lit(of count: Int) -> Int {
        guard let used, used > 0 else { return 0 }
        return min(max(Int((used * Double(count)).rounded()), 1), count)
    }
}

extension Gauge {
    /// The moment that matters for the five hours: when they run out, or when they start over.
    var status: String {
        if let problem { return problem }
        guard fiveHour.used != nil else { return "Reading" }
        if fiveHour.isUsedUp { return fiveHour.resetsAt.map { "Back at \(When.time($0))" } ?? "Used up" }
        if let out = fiveHour.runsOutAt { return "Runs out around \(When.hour(out, day: false))" }
        return fiveHour.resetsAt.map { "Resets at \(When.time($0))" } ?? "Not started"
    }

    /// The weekly limits, each a thin line next to the big level. Claude inside Antigravity is one of
    /// Antigravity's.
    var weeks: [(label: String, limit: Limit)] {
        [("Week", week)] + others.filter { $0.window == .week }.map { ("Claude", $0) }
    }

    @MainActor var colors: [(Color, Double)] {
        let total = parts.map(\.share).reduce(0, +)
        // Without history there's no model to name, so the level is plain white.
        guard total > 0 else {
            let palette = Preferences.shared.palette
            return [(palette == .makers && id == "gemini" ? palette.color(.neon) : Color(hex: 0xD4D4D8), 1)]
        }
        return parts.map { (Preferences.shared.palette.color($0.family), $0.share / total) }
    }
}

struct GaugeRow: View {
    var gauges: [Gauge]
    var layout: GlanceLayout
    var isFilled: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(gauges) { GaugeColumn(gauge: $0, layout: layout, isFilled: isFilled).frame(maxWidth: .infinity) }
        }
    }
}

struct GaugeColumn: View {
    var gauge: Gauge
    var layout: GlanceLayout
    var isFilled: Bool

    static let size: CGFloat = 124

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch layout {
                case .rings: rings
                case .meters: meters
                }
            }
            .frame(width: layout == .rings ? Self.size : 138, height: Self.size)
            VStack(spacing: 1) {
                Text(gauge.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                Text(gauge.status).font(.system(size: 11))
                    .foregroundStyle(gauge.fiveHour.needsAttention ? Surface.warning : Surface.secondary)
            }
            .padding(.top, 8)
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.name)
        .accessibilityValue((["\(gauge.fiveHour.percent) of five hours used, \(gauge.status)"] + gauge.weeks.map { "\($0.label) \($0.limit.percent)" }).joined(separator: ", "))
    }

    private var rings: some View {
        let lit = gauge.fiveHour.lit(of: RingTicks.count)
        return ZStack {
            ForEach(Array(gauge.weeks.enumerated()), id: \.offset) { i, week in
                let lit = week.limit.lit(of: RingTicks.count)
                WeekRing(level: isFilled ? Double(lit) : 0, color: week.limit.ink)
                    .modifier(Filling(isFilled: isFilled, lit: lit))
                    .padding(CGFloat(i) * 4.5)
            }
            RingTicks(level: isFilled ? Double(lit) : 0, lit: lit, pace: gauge.fiveHour.pace, colors: gauge.colors)
                .modifier(Filling(isFilled: isFilled, lit: lit))
                .padding(10.5)
            VStack(spacing: 1) {
                Text(gauge.fiveHour.percent).font(.figure(19)).foregroundStyle(.white)
                    .minimumScaleFactor(0.7).frame(width: 58)
                weekText
            }
        }
    }

    private var meters: some View {
        let lit = gauge.fiveHour.lit(of: MeterBlocks.count)
        return VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 0) {
                Text(gauge.fiveHour.percent).font(.figure(19)).foregroundStyle(.white).fixedSize()
                Spacer(minLength: 0)
                weekText.padding(.bottom, 3)
            }
            .frame(height: 24, alignment: .bottom)
            // The pace mark sits outside, so the number lines up with the blocks.
            .padding(.leading, MeterBlocks.margin)
            HStack(spacing: 3) {
                MeterBlocks(level: isFilled ? Double(lit) : 0, pace: gauge.fiveHour.pace, colors: gauge.colors)
                    .modifier(Filling(isFilled: isFilled, lit: lit))
                    .padding(.trailing, 2)
                ForEach(Array(gauge.weeks.enumerated()), id: \.offset) { _, week in
                    let lit = week.limit.lit(of: MeterBlocks.count)
                    WeekBlocks(level: isFilled ? Double(lit) : 0, color: week.limit.ink)
                        .modifier(Filling(isFilled: isFilled, lit: lit))
                        .frame(width: 5)
                }
            }
        }
        .padding(.trailing, MeterBlocks.margin)
    }

    private var weekText: some View {
        VStack(alignment: layout == .rings ? .center : .trailing, spacing: 0) {
            ForEach(Array(gauge.weeks.enumerated()), id: \.offset) { _, week in
                Text("\(week.label) \(week.limit.percent)").foregroundStyle(week.limit.ink)
            }
        }
        .font(.system(size: 10).monospacedDigit())
        .fixedSize()
    }
}

private extension Limit {
    var ink: Color { needsAttention ? Surface.warning : Surface.secondary }
}

/// A weekly limit around the ring: one short dash for each line inside it.
private struct WeekRing: View, Animatable {
    var level: Double
    var color: Color
    nonisolated var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let middle = CGPoint(x: size.width / 2, y: size.height / 2), turn = 360 / Double(RingTicks.count)
            for i in 0..<RingTicks.count {
                let at = Double(i) * turn - 90
                let dash = Path { $0.addArc(center: middle, radius: size.width / 2 - 1.25, startAngle: .degrees(at - turn * 0.34), endAngle: .degrees(at + turn * 0.34), clockwise: false) }
                context.stroke(dash, with: .color(level >= Double(i) + 0.5 ? color : Surface.unlit), lineWidth: 2.5)
            }
        }
    }
}

/// A weekly limit beside the meter, in the same rows.
private struct WeekBlocks: View, Animatable {
    var level: Double
    var color: Color
    nonisolated var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    var body: some View {
        Canvas { context, size in
            for i in 0..<MeterBlocks.count {
                context.fill(Path(MeterBlocks.row(i, in: size)), with: .color(level >= Double(i) + 0.5 ? color : Surface.unlit))
            }
        }
    }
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
            let middle = CGPoint(x: size.width / 2, y: size.height / 2), outer = size.width / 2 - 2.5
            func line(at turn: Double, from inner: CGFloat, to outer: CGFloat) -> Path {
                let x = sin(turn * 2 * .pi), y = -cos(turn * 2 * .pi)
                return Path {
                    $0.move(to: CGPoint(x: middle.x + x * inner, y: middle.y + y * inner))
                    $0.addLine(to: CGPoint(x: middle.x + x * outer, y: middle.y + y * outer))
                }
            }
            for i in 0..<Self.count {
                let color = level >= Double(i) + 0.5 ? color((Double(i) + 0.5) / Double(max(lit, 1))) : Surface.unlit
                context.stroke(line(at: Double(i) / Double(Self.count), from: outer - 9, to: outer), with: .color(color),
                               lineWidth: 3)
            }
            if let pace {
                // Between two lines, so it never hides one.
                let turn = ((min(max(pace, 0), 0.999) * Double(Self.count)).rounded(.down) + 0.5) / Double(Self.count)
                context.stroke(line(at: turn, from: outer - 12.5, to: outer + 1.5), with: .color(.white), lineWidth: 2)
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

/// Twenty blocks, 5% each, switching on from the bottom. The models that used the limit sit side by
/// side, so a nearly empty meter still shows all of them.
private struct MeterBlocks: View, Animatable {
    static let count = 20
    private static let gap: CGFloat = 1.5
    static func row(_ i: Int, in size: CGSize) -> CGRect {
        let step = (size.height + gap) / CGFloat(count)
        return CGRect(x: 0, y: size.height - CGFloat(i + 1) * step + gap, width: size.width, height: step - gap)
    }

    /// Room beside the blocks for the pace mark.
    static let margin: CGFloat = 8

    var level: Double
    var pace: Double?
    var colors: [(Color, Double)]
    nonisolated var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    var body: some View {
        Canvas { context, size in
            let left = Self.margin, wide = size.width - left
            for i in 0..<Self.count {
                let row = Self.row(i, in: size), y = row.minY, height = row.height
                guard level >= Double(i) + 0.5 else {
                    context.fill(Path(CGRect(x: left, y: y, width: wide, height: height)), with: .color(Surface.unlit))
                    continue
                }
                var x: CGFloat = 0
                for (color, share) in colors {
                    let width = wide * share, isLast = x + width > wide - 0.5
                    context.fill(Path(CGRect(x: left + x, y: y, width: max(width - (isLast ? 0 : 1), 0.5), height: height)), with: .color(color))
                    x += width
                }
            }
            if let pace {
                let y = size.height * (1 - min(max(pace, 0), 1))
                context.fill(PaceMark().path(in: CGRect(x: 0, y: min(max(y - 3.5, 0), size.height - 7), width: 5, height: 7)), with: .color(.white))
            }
        }
    }
}

/// A small pointer at where steady use would be by now.
struct PaceMark: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.maxX, y: rect.midY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}
