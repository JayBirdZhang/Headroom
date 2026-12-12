import SwiftUI

/// What opens when the pointer rests on the notch: the five-hour limit of each app drawn large, under a
/// sentence when one of them needs attention. Pointing at one turns it into that app's weekly limit.
struct GlanceView: View {
    var gauges: [Gauge]
    var layout: GlanceLayout
    /// The height hidden behind the notch itself.
    var notchHeight: CGFloat
    var isOpen: Bool
    var hover = GlanceHover.none
    /// The gauge showing its week.
    var pointed: Gauge.ID?
    /// Below the notch. Tall enough for the sentence or not, whatever the gauges say by now: they hold still while the glance is open.
    var height = sentenceHeight

    static let padding: CGFloat = 20
    static let width: CGFloat = 520
    /// The height below the notch with a sentence and without one.
    static let sentenceHeight: CGFloat = 257, plainHeight: CGFloat = 225

    /// The size below the notch.
    static func size(for gauges: [Gauge]) -> CGSize {
        CGSize(width: width, height: Headline.make(gauges).isEmpty ? plainHeight : sentenceHeight)
    }

    /// The two buttons, measured from the panel's bottom right corner.
    static let power = CGRect(x: 14, y: 12, width: 30, height: 28)
    static let gear = CGRect(x: 48, y: 12, width: 30, height: 28)

    /// What a click does at a point measured from the bottom right corner. Everything but the two buttons opens the dashboard.
    static func target(at point: CGPoint) -> GlanceHover {
        if gear.insetBy(dx: -4, dy: -6).contains(point) { return .settings }
        return power.insetBy(dx: -4, dy: -6).contains(point) ? .quit : .dashboard
    }

    /// Which of `count` gauges is at a point measured from the bottom left corner.
    static func gauge(at point: CGPoint, count: Int) -> Int? {
        let wide = width - 2 * padding, x = point.x - padding
        guard count > 0, x >= 0, x < wide, point.y > gear.maxY, point.y < 207 else { return nil }
        return Int(x / wide * CGFloat(count))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if height > Self.plainHeight { headline.padding(.top, 22) }
            GaugeRow(gauges: gauges, layout: layout, isFilled: isOpen, pointed: pointed).padding(.top, height > Self.plainHeight ? 14 : 22)
            Spacer(minLength: 0)
            footer
        }
        .padding(.horizontal, Self.padding)
        .padding(.top, notchHeight)
        .frame(width: Self.width, height: height + notchHeight, alignment: .topLeading)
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
        // Grey is everything else, and there's no room to say so.
        let families = ModelFamily.allCases.filter { f in f != .other && gauges.contains { ($0.parts + $0.weekParts).contains { $0.family == f } } }
        return HStack(spacing: 8) {
            ForEach(families) { family in
                HStack(spacing: 4) {
                    Tile().fill(Preferences.shared.palette.color(family)).frame(width: 8, height: 8)
                    Text(family.name)
                }
            }
            HStack(spacing: 4) {
                switch layout {
                case .rings: Rectangle().fill(.white).frame(width: 2, height: 10)
                case .meters: PaceMark().fill(.white).frame(width: 5, height: 7)
                }
                Text("Pace")
            }
            Spacer(minLength: 0)
            Text("Dashboard")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .fixedSize()
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(hover == .dashboard ? Surface.chosen : Surface.raised, in: .rect(cornerRadius: 8))
            HStack(spacing: Self.gear.minX - Self.power.maxX) {
                button("gearshape", .settings)
                button("power", .quit)
            }
            .padding(.leading, -4)
            .padding(.trailing, Self.power.minX - Self.padding)
        }
        .font(.system(size: 11))
        .foregroundStyle(Surface.secondary)
        .lineLimit(1)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, Self.gear.minY)
        .animation(.easeOut(duration: 0.12), value: hover)
    }

    private func button(_ symbol: String, _ target: GlanceHover) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white.opacity(hover == target ? 1 : 0.65))
            .frame(width: Self.gear.width, height: Self.gear.height)
            .background(Surface.chosen.opacity(hover == target ? 1 : 0), in: .rect(cornerRadius: 8))
    }
}

/// What a click would do right now.
enum GlanceHover { case none, dashboard, settings, quit }

extension Limit {
    var percent: String { used.map { $0 > 0 && $0 < 0.005 ? "<1%" : "\(Int(($0 * 100).rounded()))%" } ?? "–" }

    /// How many of `count` steps are on. Any use at all lights the first.
    func lit(of count: Int) -> Int {
        guard let used, used > 0 else { return 0 }
        return min(max(Int((used * Double(count)).rounded()), 1), count)
    }
}

extension Gauge {
    /// The time left that matters: until a limit runs out, or until it starts over.
    func status(week isWeek: Bool, now: Date = Date()) -> String {
        if let problem { return problem }
        let limit = isWeek ? week : fiveHour
        guard limit.used != nil else { return "Reading" }
        if limit.isUsedUp { return limit.resetsAt.map { "Back in \(When.left(until: $0, now: now))" } ?? "Used up" }
        // The week says only when it's back: the pace mark already shows whether it will last.
        if !isWeek, let out = limit.runsOutAt { return "Runs out in \(When.length(out.timeIntervalSince(now)))" }
        return limit.resetsAt.map { "Resets in \(When.left(until: $0, now: now))" } ?? "Not started"
    }

    /// Claude inside Antigravity has a weekly limit of its own. It shows as one lit segment in
    /// Antigravity's graphic, like the peak on an audio meter.
    var claudeWeek: Limit? { others.first { $0.window == .week && $0.used != nil } }

    @MainActor func colors(week isWeek: Bool) -> [(Color, Double)] {
        let parts = isWeek ? weekParts : parts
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
    var pointed: Gauge.ID?
    var point: (Gauge.ID?) -> Void = { _ in }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(gauges) { gauge in
                GaugeColumn(gauge: gauge, layout: layout, isFilled: isFilled, isWeek: pointed == gauge.id)
                    .frame(maxWidth: .infinity)
                    .contentShape(.rect)
                    .onHover { point($0 ? gauge.id : nil) }
            }
        }
    }
}

/// The five hours, or the week while it's pointed at. It's one graphic either way: the same segments
/// light up to another level.
struct GaugeColumn: View {
    var gauge: Gauge
    var layout: GlanceLayout
    var isFilled: Bool
    var isWeek = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let size: CGFloat = 116

    private var limit: Limit { isWeek ? gauge.week : gauge.fiveHour }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch layout {
                case .rings: ring
                case .meters: meter
                }
            }
            .frame(width: 124, height: Self.size)
            .animation(reduceMotion || !isFilled ? nil : .easeOut(duration: 0.22), value: isWeek)
            VStack(spacing: 1) {
                Text(gauge.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                Text(gauge.status(week: isWeek)).font(.system(size: 11)).foregroundStyle((isWeek ? limit.isUsedUp : limit.needsAttention) ? Surface.warning : Surface.secondary)
            }
            .padding(.top, 8)
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.name)
        .accessibilityValue("\(gauge.fiveHour.percent) of five hours used, \(gauge.status(week: false)). \(gauge.week.percent) of the week, \(gauge.status(week: true))"
            + (gauge.claudeWeek.map { ". Claude \($0.percent) of its week" } ?? ""))
    }

    private func peak(of count: Int) -> Peak? {
        guard isWeek, isFilled, let claude = gauge.claudeWeek, claude.lit(of: count) > 0 else { return nil }
        return Peak(segment: claude.lit(of: count) - 1, color: Preferences.shared.palette.color(.opus))
    }

    private var window: some View { Text(isWeek ? "Week" : "5 hours").font(.system(size: 11)).foregroundStyle(Surface.secondary).switchesAtOnce() }
    private var percent: some View { RollingText(limit.percent).font(.figure(19)).foregroundStyle(.white) }

    private var ring: some View {
        let lit = limit.lit(of: RingTicks.count)
        return RingTicks(level: isFilled ? Double(lit) : 0, lit: lit, pace: limit.pace, colors: gauge.colors(week: isWeek), peak: peak(of: RingTicks.count))
            .modifier(Filling(isFilled: isFilled, lit: lit))
            .frame(width: Self.size)
            .overlay { VStack(spacing: 1) { percent; window } }
    }

    private var meter: some View {
        let lit = limit.lit(of: MeterBlocks.count)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) { percent; window }
                .fixedSize()
                // Room to spill over, so the blocks don't move for a wide number.
                .frame(width: 100, height: 20, alignment: .leading)
                // The pace mark sits outside, so the number lines up with the blocks.
                .padding(.leading, MeterBlocks.margin)
            MeterBlocks(level: isFilled ? Double(lit) : 0, pace: limit.pace, colors: gauge.colors(week: isWeek), peak: peak(of: MeterBlocks.count))
                .modifier(Filling(isFilled: isFilled, lit: lit))
        }
        .padding(.trailing, MeterBlocks.margin)
    }
}

/// One segment lit on its own, at another limit's level.
private struct Peak: Equatable {
    var segment: Int
    var color: Color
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
    /// Where the level ends up. It decides where one model stops and the next starts, so colours hold
    /// still while the level climbs.
    var lit: Int
    var pace: Double?
    var colors: [(Color, Double)]
    var peak: Peak?
    nonisolated var animatableData: AnimatablePair<Double, Double> {
        get { .init(level, pace ?? 0) }
        set { level = newValue.first; if pace != nil { pace = newValue.second } }
    }

    var body: some View {
        let unlit = Surface.unlit
        Canvas { context, size in
            let middle = CGPoint(x: size.width / 2, y: size.height / 2), outer = size.width / 2 - 2
            func line(at turn: Double, from inner: CGFloat, to outer: CGFloat) -> Path {
                let x = sin(turn * 2 * .pi), y = -cos(turn * 2 * .pi)
                return Path {
                    $0.move(to: CGPoint(x: middle.x + x * inner, y: middle.y + y * inner))
                    $0.addLine(to: CGPoint(x: middle.x + x * outer, y: middle.y + y * outer))
                }
            }
            for i in 0..<Self.count {
                let color = i == peak?.segment ? peak!.color : level >= Double(i) + 0.5 ? color((Double(i) + 0.5) / max(Double(lit), level, 1)) : unlit
                context.stroke(line(at: Double(i) / Double(Self.count), from: outer - 12, to: outer), with: .color(color),
                               lineWidth: 3)
            }
            if let pace {
                // Between two lines, so it never hides one.
                let turn = ((min(max(pace, 0), 0.999) * Double(Self.count)).rounded(.down) + 0.5) / Double(Self.count)
                context.stroke(line(at: turn, from: outer - 15.5, to: outer + 2), with: .color(.white), lineWidth: 2)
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
    var peak: Peak?
    nonisolated var animatableData: AnimatablePair<Double, Double> {
        get { .init(level, pace ?? 0) }
        set { level = newValue.first; if pace != nil { pace = newValue.second } }
    }

    var body: some View {
        let unlit = Surface.unlit
        Canvas { context, size in
            let left = Self.margin, wide = size.width - left
            for i in 0..<Self.count {
                let row = Self.row(i, in: size), y = row.minY, height = row.height
                guard level >= Double(i) + 0.5, i != peak?.segment else {
                    let color = i == peak?.segment ? peak!.color : unlit
                    context.fill(Path(tile: CGRect(x: left, y: y, width: wide, height: height)), with: .color(color))
                    continue
                }
                var x: CGFloat = 0
                for (color, share) in colors {
                    let width = wide * share, isLast = x + width > wide - 0.5
                    context.fill(Path(tile: CGRect(x: left + x, y: y, width: max(width - (isLast ? 0 : 1), 0.5), height: height)), with: .color(color))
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
