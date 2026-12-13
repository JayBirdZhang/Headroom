import SwiftUI

/// What opens when the pointer rests on the notch: the five-hour limit of each app drawn large, under a
/// sentence when one of them needs attention. Pointing at one turns it into that app's weekly limit.
/// With only one app, its five hours and its week stand side by side instead.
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
        CGSize(width: width, height: bar(notchHeight) - notchHeight + (headline(gauges).isEmpty ? plainHeight : sentenceHeight))
    }

    /// The sentence is for a week that's out of view. One app's week is always in view, and says it itself.
    static func headline(_ gauges: [Gauge], now: Date = Date()) -> Headline {
        gauges.count == 1 ? Headline() : Headline.make(gauges, now: now)
    }

    /// The two buttons, measured from the panel's right edge. They sit in the bar.
    static let power: ClosedRange<CGFloat> = 12...38, gear: ClosedRange<CGFloat> = 40...66
    /// The dashboard's button, from the right edge as well.
    static let dashboard: ClosedRange<CGFloat> = dashboardRange(width: width)
    static func dashboardRange(width: CGFloat) -> ClosedRange<CGFloat> { width - 92...width - 12 }

    /// The button at a point measured from the top right corner. They reach up to the edge of the screen, where the
    /// pointer stops by itself. A click anywhere else opens the dashboard too.
    static func target(at point: CGPoint, width: CGFloat = Self.width, notchHeight: CGFloat) -> GlanceHover {
        guard point.y <= bar(notchHeight) else { return .none }
        if dashboardRange(width: width).contains(point.x) { return .dashboard }
        guard point.x >= power.lowerBound - 4, point.x <= gear.upperBound + 4 else { return .none }
        return point.x <= power.upperBound ? .quit : .settings
    }

    /// Which of `count` gauges is at a point measured from the bottom left corner.
    static func gauge(at point: CGPoint, count: Int, width: CGFloat = Self.width) -> Int? {
        let wide = width - 2 * padding, x = point.x - padding
        guard count > 0, x >= 0, x < wide, point.y > 0, point.y < plainHeight else { return nil }
        return Int(x / wide * CGFloat(count))
    }

    /// Which gauge is under a point measured from the bottom left corner, accounting for one-provider pairs.
    static func gauge(at point: CGPoint, gauges: [Gauge], width: CGFloat = Self.width) -> Gauge? {
        guard !gauges.isEmpty, point.y > 0, point.y < plainHeight else { return nil }
        let dials = Dial.make(gauges)
        if Dial.arePair(dials) {
            let span = 2 * GaugeRow.pairPitch, left = (width - span) / 2
            return point.x >= left && point.x < left + span ? dials[0].gauge : nil
        }
        return gauge(at: point, count: gauges.count, width: width).map { gauges[$0] }
    }

    /// Which gauge swaps to its week while pointed at. Nil when every limit is already in view.
    static func pointed(at point: CGPoint, gauges: [Gauge], width: CGFloat = Self.width) -> Gauge.ID? {
        guard gauges.count > 1, let hit = gauge(at: point, gauges: gauges, width: width) else { return nil }
        return Dial.make(gauges).first(where: { $0.gauge.id == hit.id })?.inView == true ? nil : hit.id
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
        let headline = Self.headline(gauges)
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
    /// The time left that matters: until a limit runs out, or until it starts over. A week seen only while
    /// pointing says just when it's back, as the sentence and the pace mark already tell whether it will last.
    /// One that's always in view gives its forecast like the five hours.
    func status(week isWeek: Bool, inView: Bool = false, now: Date = Date()) -> String {
        let limit = isWeek ? week : fiveHour
        if let problem {
            if limit.used != nil, let fetchedAt, now.timeIntervalSince(fetchedAt) >= 1800 {
                return "\(problem.staleLabel) · \(When.shortAgo(fetchedAt, now: now))"
            }
            return problem.glanceLabel(now: now)
        }
        guard limit.used != nil else { return "Reading" }
        if limit.isUsedUp { return limit.resetsAt.map { "Back in \(When.left(until: $0, now: now))" } ?? "Used up" }
        if !isWeek || inView, let out = limit.runsOutAt { return "Runs out in \(When.length(out.timeIntervalSince(now)))" }
        return limit.resetsAt.map { "Resets in \(When.left(until: $0, now: now))" } ?? "Not started"
    }

    /// Whether that status is a warning.
    func warns(week isWeek: Bool, inView: Bool = false) -> Bool {
        guard problem == nil else { return false }
        let limit = isWeek ? week : fiveHour
        return !isWeek || inView ? limit.needsAttention : limit.isUsedUp
    }

    /// Claude inside Antigravity has a weekly limit of its own. It shows as one lit segment in
    /// Antigravity's graphic, like the peak on an audio meter.
    var claudeWeek: Limit? { others.first { $0.window == .week && $0.used != nil } }

    /// The color of whoever supplies it, as in the dashboard's line chart: Claude's, OpenAI's, or Google's.
    @MainActor var accent: UInt32 {
        Preferences.shared.palette.hex(id == "claude" ? .opus : id == "codex" ? .gpt : .neon)
    }
}

/// One graphic in the glance. Each app gets one, showing its five hours until it's pointed at. With only
/// one app, each of its limits gets one, so nothing is hidden and nothing needs pointing at.
struct Dial: Identifiable, Equatable {
    var gauge: Gauge
    /// The limit it always shows, or nil for five hours that turn into the week while pointed at.
    var window: Limit.Window?

    var id: String { window.map { "\(gauge.id).\($0.rawValue)" } ?? gauge.id }
    var inView: Bool { window != nil }

    static func make(_ gauges: [Gauge]) -> [Dial] {
        guard gauges.count == 1, let gauge = gauges[first: 0] else {
            return gauges.map { Dial(gauge: $0, window: $0.windows.count == 1 ? $0.windows.first : nil) }
        }
        let windows = [Limit.Window.fiveHour, .week].filter(gauge.windows.contains)
        return (windows.isEmpty ? [.fiveHour, .week] : windows).map { Dial(gauge: gauge, window: $0) }
    }

    /// Both limits of one app. They share its name, and anything wrong with it.
    static func arePair(_ dials: [Dial]) -> Bool { dials.count == 2 && dials[0].gauge.id == dials[1].gauge.id }

    func isWeek(pointed: Gauge.ID?) -> Bool { window.map { $0 == .week } ?? (pointed == gauge.id) }
    func status(pointed: Gauge.ID?, now: Date = Date()) -> String { gauge.status(week: isWeek(pointed: pointed), inView: inView, now: now) }
    func warns(pointed: Gauge.ID?) -> Bool { gauge.warns(week: isWeek(pointed: pointed), inView: inView) }
}

private extension Array {
    subscript(first index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

struct GaugeRow: View {
    var gauges: [Gauge]
    var layout: GlanceLayout
    var isFilled: Bool
    var pointed: Gauge.ID?
    var point: (Gauge.ID?) -> Void = { _ in }

    /// How far apart a pair stands: wider than three apps so it fills the panel, closer than two so it reads as one.
    static let pairPitch: CGFloat = 144

    var body: some View {
        let dials = Dial.make(gauges)
        if Dial.arePair(dials) {
            pair(dials)
        } else {
            HStack(alignment: .top, spacing: 0) {
                ForEach(dials) { dial in
                    GaugeColumn(dial: dial, layout: layout, isFilled: isFilled, pointed: pointed)
                        .frame(maxWidth: .infinity)
                        .contentShape(.rect)
                        .onHover { point($0 && !dial.inView ? dial.gauge.id : nil) }
                }
            }
        }
    }

    /// One name for both, and one line for what they have in common.
    private func pair(_ dials: [Dial]) -> some View {
        let gauge = dials[0].gauge, statuses = dials.map { $0.status(pointed: nil) }
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(dials) { dial in
                    GaugeGraphic(gauge: gauge, layout: layout, isFilled: isFilled, isWeek: dial.window == .week)
                        .frame(width: Self.pairPitch)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(gauge.name), \(dial.window == .week ? gauge.week.windowLabel.lowercased() : gauge.fiveHour.windowLabel.lowercased())")
                        .accessibilityValue(GaugeColumn.spoken(dial))
                }
            }
            VStack(spacing: 1) {
                Text(gauge.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                if statuses[0] == statuses[1] {
                    Text(statuses[0]).font(.system(size: 11)).foregroundStyle(dials[0].warns(pointed: nil) ? Surface.warning : Surface.secondary)
                } else {
                    HStack(spacing: 0) {
                        ForEach(dials) { dial in
                            Text(dial.status(pointed: nil)).font(.system(size: 11))
                                .foregroundStyle(dial.warns(pointed: nil) ? Surface.warning : Surface.secondary)
                                .frame(width: Self.pairPitch)
                        }
                    }
                }
            }
            .padding(.top, 8)
            .accessibilityHidden(true)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity)
    }
}

/// A gauge with its name and status under it.
struct GaugeColumn: View {
    var dial: Dial
    var layout: GlanceLayout
    var isFilled: Bool
    var pointed: Gauge.ID?

    var body: some View {
        let gauge = dial.gauge
        VStack(spacing: 0) {
            GaugeGraphic(gauge: gauge, layout: layout, isFilled: isFilled, isWeek: dial.isWeek(pointed: pointed))
            VStack(spacing: 1) {
                Text(gauge.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                Text(dial.status(pointed: pointed)).font(.system(size: 11)).foregroundStyle(dial.warns(pointed: pointed) ? Surface.warning : Surface.secondary)
            }
            .padding(.top, 8)
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gauge.name)
        .accessibilityValue(Self.spoken(dial))
    }

    /// Everything the graphic shows, for VoiceOver, which can't point at it.
    static func spoken(_ dial: Dial) -> String {
        let gauge = dial.gauge
        if let problem = gauge.problem { return problem.glanceLabel() }
        let fiveHours = "\(gauge.fiveHour.percent) of \(gauge.fiveHour.windowLabel.lowercased()) used, \(gauge.status(week: false))"
        let week = "\(gauge.week.percent) of \(gauge.week.windowLabel.lowercased()) used, \(gauge.status(week: true, inView: dial.inView))"
            + (gauge.claudeWeek.map { ". Claude \($0.percent) of its week" } ?? "")
        switch dial.window {
        case .fiveHour: return fiveHours
        case .week: return week
        case nil: return "\(fiveHours). \(week)"
        }
    }
}

/// The five hours, or the week. It's one graphic either way: the same segments light up to another level.
struct GaugeGraphic: View {
    var gauge: Gauge
    var layout: GlanceLayout
    var isFilled: Bool
    var isWeek = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let size: CGFloat = 104

    private var limit: Limit { isWeek ? gauge.week : gauge.fiveHour }

    var body: some View {
        Group {
            switch layout {
            case .rings: ring
            case .meters: meter
            }
        }
        .frame(width: 110, height: Self.size)
        .animation(reduceMotion || !isFilled ? nil : .easeOut(duration: 0.22), value: isWeek)
    }

    private func peak(of count: Int) -> Peak? {
        guard isWeek, isFilled, let claude = gauge.claudeWeek, claude.lit(of: count) > 0 else { return nil }
        return Peak(segment: claude.lit(of: count) - 1, color: Color(hex: Preferences.shared.palette.hex(.opus)))
    }

    private var window: some View { Text(limit.windowLabel).font(.system(size: 11, weight: isWeek ? .semibold : .regular)).foregroundStyle(isWeek ? Color(hex: gauge.accent) : Surface.secondary).switchesAtOnce() }
    private func percent(_ size: CGFloat) -> some View { RollingText(limit.percent).font(.figure(size)).foregroundStyle(.white) }

    private var ring: some View {
        let lit = limit.lit(of: RingTicks.count)
        return RingTicks(level: isFilled ? Double(lit) : 0, pace: limit.pace, week: isWeek ? 1 : 0, accent: gauge.accent, peak: peak(of: RingTicks.count))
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
            MeterBlocks(level: isFilled ? Double(lit) : 0, pace: limit.pace, week: isWeek ? 1 : 0, accent: gauge.accent, peak: peak(of: MeterBlocks.count))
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
