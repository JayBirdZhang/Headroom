import SwiftUI

/// What opens when the pointer rests on the notch: circles that fill like a glass.
/// Gauges that share a `group` sit together over the group's name.
struct GlanceView: View {
    var gauges: [Gauge]
    /// The height hidden behind the notch itself.
    var notchHeight: CGFloat
    var isOpen: Bool

    static let size = CGSize(width: 404, height: 160)

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(gauges.filter { $0.group == nil }) { GaugeView(gauge: $0, isFilled: isOpen) }
            ForEach(groups, id: \.self) { name in
                VStack(spacing: 7) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(gauges.filter { $0.group == name }) { GaugeView(gauge: $0, isFilled: isOpen) }
                    }
                    HStack(spacing: 8) {
                        line
                        Text(name).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.6)).fixedSize()
                        line
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, notchHeight + 8)
        .frame(width: Self.size.width, height: Self.size.height + notchHeight, alignment: .top)
    }

    private var line: some View { Color.white.opacity(0.16).frame(height: 1) }

    private var groups: [String] {
        gauges.compactMap(\.group).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
}

struct GaugeView: View {
    var gauge: Gauge
    var isFilled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let diameter: CGFloat = 76
    private var hue: Color { gauge.hue == .claude ? Palette.claudeOnBlack : Palette.geminiOnBlack }

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle().fill(hue.opacity(0.17))
                // A paler wave behind the surface gives the liquid some depth.
                Liquid(level: shown, phase: .pi).fill(hue.opacity(0.45)).clipShape(Circle())
                Liquid(level: shown, phase: 0).fill(hue).clipShape(Circle())
                number
            }
            .overlay { if let pace = gauge.pace { PaceMarks(level: pace) } }
            .animation(reduceMotion ? nil : .spring(duration: 0.65, bounce: 0.2), value: shown)
            .frame(width: Self.diameter, height: Self.diameter)

            VStack(spacing: 1) {
                Text(gauge.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                Text(status).font(.system(size: 11, weight: .medium))
                    .foregroundStyle(gauge.isOverPace ? Palette.alert : .white.opacity(0.6))
            }
            .lineLimit(1)
            .fixedSize()
        }
        .frame(width: 82)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([gauge.name, gauge.group.map { "in \($0)" }].compactMap { $0 }.joined(separator: " "))
        .accessibilityValue(gauge.used.map { "\(Int(($0 * 100).rounded())) percent used, \(status)" } ?? status)
    }

    /// Anything used at all shows at least a sliver.
    private var shown: Double {
        guard isFilled, let used = gauge.used, used > 0 else { return 0 }
        return min(max(used, 0.05), 1)
    }

    private var number: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0.5) {
            if let used = gauge.used {
                Text("\(Int((used * 100).rounded()))").font(.system(size: 22, weight: .bold, design: .rounded))
                Text("%").font(.system(size: 11, weight: .bold, design: .rounded)).opacity(0.8)
            } else {
                Text("–").font(.system(size: 22, weight: .bold, design: .rounded)).opacity(0.5)
            }
        }
        .monospacedDigit()
        .foregroundStyle(.white)
    }

    /// The answer in words, so nobody has to learn what the marks mean.
    private var status: String {
        if let problem = gauge.problem { return problem }
        guard let used = gauge.used else { return "Checking" }
        if used >= 0.995 { return gauge.resetsAt.map { "Back \(Self.moment($0))" } ?? "Used up" }
        if let back = gauge.blockedUntil { return "Back \(back.formatted(date: .omitted, time: .shortened))" }
        if let out = gauge.runsOutAt { return "Out \(Self.moment(out))" }
        guard let pace = gauge.pace else { return " " }
        let spare = Int(((pace - used) * 100).rounded())
        return spare >= 3 ? "\(spare)% to spare" : "On pace"
    }

    static func moment(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated)) + " " + date.formatted(date: .omitted, time: .shortened)
    }
}

/// A still surface with one shallow wave. Only `level` animates, when the glance opens.
struct Liquid: Shape {
    var level: Double
    var phase: Double
    var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard level > 0.001 else { return Path() }
        let surface = rect.maxY - rect.height * level
        // The wave flattens near empty and full, where it would look like a wrong reading.
        let height = rect.height * 0.035 * min(1, max(4 * level * (1 - level), 0) + 0.1)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        for step in 0...24 {
            let x = Double(step) / 24
            path.addLine(to: CGPoint(x: rect.minX + rect.width * x, y: surface + sin(x * 2 * .pi + phase) * height))
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Two marks outside the rim, like a measuring cup, at the height an even pace would reach by now.
struct PaceMarks: View {
    var level: Double

    var body: some View {
        Canvas { context, size in
            let r = size.width / 2, angle = asin(min(max(level, 0.02), 0.98) * 2 - 1)
            var marks = Path()
            for side in [-1.0, 1.0] {
                let dx = side * cos(angle), dy = -sin(angle)
                marks.move(to: CGPoint(x: r + dx * (r - 8), y: r + dy * (r - 8)))
                marks.addLine(to: CGPoint(x: r + dx * (r - 4), y: r + dy * (r - 4)))
            }
            context.stroke(marks, with: .color(.white), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        }
    }
}
