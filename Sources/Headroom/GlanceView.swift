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

    static let padding: CGFloat = 14
    static let width: CGFloat = 400
    /// The height below the bar with a sentence and without one.
    static let sentenceHeight: CGFloat = 196, plainHeight: CGFloat = 168

    /// The row beside the notch, with the buttons. Displays without a notch get one as well.
    static func bar(_ notchHeight: CGFloat) -> CGFloat { max(notchHeight, 30) }

    /// The size below the notch.
    static func size(for gauges: [Gauge], notchHeight: CGFloat) -> CGSize {
        CGSize(width: width, height: bar(notchHeight) - notchHeight + (Headline.make(gauges).isEmpty ? plainHeight : sentenceHeight))
    }

    /// The two buttons, measured from the panel's right edge. They sit in the bar.
    static let power: ClosedRange<CGFloat> = 12...38, gear: ClosedRange<CGFloat> = 40...66
    /// The dashboard's button, from the right edge as well.
    static let dashboard: ClosedRange<CGFloat> = width - 92...width - 12

    /// The button at a point measured from the top right corner. They reach up to the edge of the screen, where the
    /// pointer stops by itself. A click anywhere else opens the dashboard too.
    static func target(at point: CGPoint, notchHeight: CGFloat) -> GlanceHover {
        guard point.y <= bar(notchHeight) else { return .none }
        if dashboard.contains(point.x) { return .dashboard }
        guard point.x >= power.lowerBound - 4, point.x <= gear.upperBound + 4 else { return .none }
        return point.x <= power.upperBound ? .quit : .settings
    }

    /// Which of `count` gauges is at a point measured from the bottom left corner.
    static func gauge(at point: CGPoint, count: Int) -> Int? {
        let wide = width - 2 * padding, x = point.x - padding
        guard count > 0, x >= 0, x < wide, point.y > 0, point.y < plainHeight else { return nil }
        return Int(x / wide * CGFloat(count))
    }

    var body: some View {
        let bar = Self.bar(notchHeight), hasSentence = height + notchHeight - bar > Self.plainHeight
        VStack(spacing: 0) {
            buttons.frame(height: bar)
            if hasSentence { headline.padding(.top, 8) }
            GaugeRow(gauges: gauges, layout: layout, isFilled: isOpen, pointed: pointed).padding(.top, hasSentence ? 14 : 12)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.padding)
        .frame(width: Self.width, height: height + notchHeight, alignment: .top)
    }

    private var headline: some View {
        let headline = Headline.make(gauges)
        return (Text(headline.subject.isEmpty ? "" : headline.subject + " ")
            + Text(headline.warning).foregroundStyle(Surface.warning)
            + Text(headline.rest))
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(height: 18)
    }

    private var buttons: some View {
        HStack(spacing: Self.gear.lowerBound - Self.power.upperBound) {
            Text("Dashboard")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: Self.dashboard.upperBound - Self.dashboard.lowerBound, height: 22)
                .background(hover == .dashboard ? Surface.pressed : Surface.button, in: .rect(cornerRadius: 7))
                .padding(.leading, Self.width - Self.dashboard.upperBound - Self.padding)
            Spacer(minLength: 0)
            button("gearshape", .settings)
            button("power", .quit)
        }
        .padding(.trailing, Self.power.lowerBound - Self.padding)
        .animation(.easeOut(duration: 0.12), value: hover)
    }

    private func button(_ symbol: String, _ target: GlanceHover) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(hover == target ? 1 : 0.65))
            .frame(width: Self.gear.upperBound - Self.gear.lowerBound, height: 24)
            .background(Surface.chosen.opacity(hover == target ? 1 : 0), in: .rect(cornerRadius: 7))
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
        let showsSecondary = isWeek && hasSecondary
        let limit = showsSecondary ? week : fiveHour
        if let problem {
            if limit.used != nil, let fetchedAt, now.timeIntervalSince(fetchedAt) >= 1800 {
                return "\(problem.staleLabel) · \(When.shortAgo(fetchedAt, now: now))"
            }
            return problem.glanceLabel(now: now)
        }
        guard limit.used != nil else { return "Reading" }
        if limit.isUsedUp { return limit.resetsAt.map { "Back in \(When.left(until: $0, now: now))" } ?? "Used up" }
        // The secondary window says only when it's back: the pace mark already shows whether it will last.
        if !showsSecondary, let out = limit.runsOutAt { return "Runs out in \(When.length(out.timeIntervalSince(now)))" }
        return limit.resetsAt.map { "Resets in \(When.left(until: $0, now: now))" } ?? "Not started"
    }

    /// Claude inside Antigravity has a weekly limit of its own. It shows as one lit segment in
    /// Antigravity's graphic, like the peak on an audio meter.
    var claudeWeek: Limit? { others.first { $0.window == .week && $0.used != nil } }

    /// The color of whoever supplies it, as in the dashboard's line chart: Claude's, OpenAI's, or Google's.
    @MainActor var accent: UInt32 {
        switch id {
        case "claude": Preferences.shared.palette.hex(.opus)
        case "codex": 0x68C39F
        default: Preferences.shared.palette.hex(.neon)
        }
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

    static let size: CGFloat = 104

    private var showsSecondary: Bool { isWeek && gauge.hasSecondary }
    private var limit: Limit { showsSecondary ? gauge.week : gauge.fiveHour }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch layout {
                case .rings: ring
                case .meters: meter
                }
            }
            .frame(width: 110, height: Self.size)
            .animation(reduceMotion || !isFilled ? nil : .easeOut(duration: 0.22), value: showsSecondary)
            VStack(spacing: 1) {
                Text(gauge.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                Text(gauge.status(week: isWeek)).font(.system(size: 11)).foregroundStyle(gauge.problem == nil && (showsSecondary ? limit.isUsedUp : limit.needsAttention) ? Surface.warning : Surface.secondary)
            }
            .padding(.top, 8)
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.name)
        .accessibilityValue("\(gauge.fiveHour.percent) of \(gauge.fiveHour.windowLabel.lowercased()) used, \(gauge.status(week: false))"
            + (gauge.hasSecondary ? ". \(gauge.week.percent) of \(gauge.week.windowLabel.lowercased()), \(gauge.status(week: true))" : "")
            + (gauge.claudeWeek.map { ". Claude \($0.percent) of its week" } ?? ""))
    }

    private func peak(of count: Int) -> Peak? {
        guard showsSecondary, isFilled, let claude = gauge.claudeWeek, claude.lit(of: count) > 0 else { return nil }
        return Peak(segment: claude.lit(of: count) - 1, color: Color(hex: Preferences.shared.palette.hex(.opus)))
    }

    private var window: some View { Text(limit.windowLabel).font(.system(size: 11, weight: showsSecondary ? .semibold : .regular)).foregroundStyle(showsSecondary ? Color(hex: gauge.accent) : Surface.secondary).switchesAtOnce() }
    private func percent(_ size: CGFloat) -> some View { RollingText(limit.percent).font(.figure(size)).foregroundStyle(.white) }

    private var ring: some View {
        let lit = limit.lit(of: RingTicks.count)
        return RingTicks(level: isFilled ? Double(lit) : 0, pace: limit.pace, week: showsSecondary ? 1 : 0, accent: gauge.accent, peak: peak(of: RingTicks.count))
            .modifier(Filling(isFilled: isFilled, lit: lit))
            .frame(width: Self.size)
            .overlay { VStack(spacing: 1) { percent(16); window } }
    }

    private var meter: some View {
        let lit = limit.lit(of: MeterBlocks.count)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 5) { percent(17); window }
                .fixedSize()
                // Room to spill over, so the blocks don't move for a wide number.
                .frame(width: 100, height: 20, alignment: .leading)
                // The pace mark sits outside, so the number lines up with the blocks.
                .padding(.leading, MeterBlocks.margin)
            MeterBlocks(level: isFilled ? Double(lit) : 0, pace: limit.pace, week: showsSecondary ? 1 : 0, accent: gauge.accent, peak: peak(of: MeterBlocks.count))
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

/// Forty lines around a circle, 2.5% each, lighting up clockwise from the top.
private struct RingTicks: View, Animatable {
    static let count = 40

    var level: Double
    var pace: Double?
    /// 0 for the five hours, 1 for the week, and in between while one turns into the other.
    var week: Double
    var accent: UInt32
    var peak: Peak?
    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { .init(.init(level, pace ?? 0), week) }
        set { level = newValue.first.first; if pace != nil { pace = newValue.first.second }; week = newValue.second }
    }

    var body: some View {
        let lit = Surface.lit(week: week, accent: accent), unlit = Surface.unlit
        Canvas { context, size in
            let middle = CGPoint(x: size.width / 2, y: size.height / 2), outer = size.width / 2 - 7
            func line(at turn: Double, from inner: CGFloat, to outer: CGFloat) -> Path {
                let x = sin(turn * 2 * .pi), y = -cos(turn * 2 * .pi)
                return Path {
                    $0.move(to: CGPoint(x: middle.x + x * inner, y: middle.y + y * inner))
                    $0.addLine(to: CGPoint(x: middle.x + x * outer, y: middle.y + y * outer))
                }
            }
            for i in 0..<Self.count {
                let color = i == peak?.segment ? peak!.color : level >= Double(i) + 0.5 ? lit : unlit
                context.stroke(line(at: Double(i) / Double(Self.count), from: outer - 10, to: outer), with: .color(color),
                               lineWidth: 3)
            }
            if let pace {
                // Outside, like the meters' mark, so it's never lost among lit segments.
                var mark = context
                mark.translateBy(x: middle.x, y: middle.y)
                mark.rotate(by: .degrees(min(max(pace, 0), 1) * 360 + 90))
                mark.fill(PaceMark().path(in: CGRect(x: -size.width / 2, y: -3.5, width: 5, height: 7)), with: .color(.white))
            }
        }
    }
}

/// Fifteen blocks, switching on from the bottom.
private struct MeterBlocks: View, Animatable {
    static let count = 15
    private static let gap: CGFloat = 1.5
    static func row(_ i: Int, in size: CGSize) -> CGRect {
        let step = (size.height + gap) / CGFloat(count)
        return CGRect(x: 0, y: size.height - CGFloat(i + 1) * step + gap, width: size.width, height: step - gap)
    }

    /// Room beside the blocks for the pace mark.
    static let margin: CGFloat = 8

    var level: Double
    var pace: Double?
    /// 0 for the five hours, 1 for the week, and in between while one turns into the other.
    var week: Double
    var accent: UInt32
    var peak: Peak?
    nonisolated var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { .init(.init(level, pace ?? 0), week) }
        set { level = newValue.first.first; if pace != nil { pace = newValue.first.second }; week = newValue.second }
    }

    var body: some View {
        let lit = Surface.lit(week: week, accent: accent), unlit = Surface.unlit
        Canvas { context, size in
            let left = Self.margin, wide = size.width - left
            for i in 0..<Self.count {
                let row = Self.row(i, in: size), y = row.minY, height = row.height
                let color = i == peak?.segment ? peak!.color : level >= Double(i) + 0.5 ? lit : unlit
                context.fill(Path(tile: CGRect(x: left, y: y, width: wide, height: height)), with: .color(color))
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
