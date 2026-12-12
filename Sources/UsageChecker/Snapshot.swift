import AppKit
import SwiftUI

/// Developer tool: `UsageChecker --snapshot <folder>` draws the views with made-up data and quits.
/// It reads no logins; `--live` draws the saved readings and totals instead.
@MainActor
enum Snapshot {
    static func runIfRequested() async {
        guard let i = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > i + 1 else { return }
        let folder = URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
        let now = Date()
        let live = CommandLine.arguments.contains("--live")
        let glances = live ? [("live-glance", LimitCache.load().gauges())]
            : [("glance", sampleGauges(now)), ("glance-empty", emptyGauges), ("glance-full", fullGauges(now))]
        for (name, gauges) in glances {
            let state = GlanceState()
            state.notch = CGSize(width: 185, height: 32)
            state.isOpen = true
            let glance = GlanceShell(model: UsageModel(showing: gauges), state: state)
                .frame(width: 500, height: 230)
                .background(Color(hex: 0x8FA3AD))
            write(glance, to: folder.appendingPathComponent("\(name).png"), dark: true)
        }
        let icon = ZStack {
            RoundedRectangle(cornerRadius: 186, style: .continuous).fill(Color(hex: 0x111014))
            Circle().fill(Palette.claudeOnBlack.opacity(0.2)).frame(width: 560)
            Liquid(level: 0.56, phase: .pi).fill(Palette.claudeOnBlack.opacity(0.45)).frame(width: 560, height: 560).clipShape(Circle())
            Liquid(level: 0.56, phase: 0).fill(Palette.claudeOnBlack).frame(width: 560, height: 560).clipShape(Circle())
        }
        .frame(width: 824, height: 824).padding(100)
        write(icon, to: folder.appendingPathComponent("icon.png"), dark: true, scale: 1)
        for range in live ? DashboardRange.allCases : [.month] {
            let data = live ? await DashboardLoader.load(range) : sampleDashboard(now)
            for dark in [false, true] {
                let view = DashboardView(data: data, range: .constant(range))
                let name = (live ? "live-\(range.rawValue)" : "dashboard") + (dark ? "-dark" : "-light")
                write(view, to: folder.appendingPathComponent("\(name).png"), dark: dark)
            }
        }
        exit(0)
    }

    private static func write(_ view: some View, to url: URL, dark: Bool, scale: CGFloat = 2) {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        appearance.performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: view.environment(\.colorScheme, dark ? .dark : .light))
            renderer.scale = scale
            guard let image = renderer.cgImage else { return print("couldn't draw \(url.lastPathComponent)") }
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
        }
    }

    static func sampleGauges(_ now: Date) -> [Gauge] {
        [
            Gauge(id: "claude", name: "Claude", hue: .claude, used: 0.31, pace: 0.42),
            Gauge(id: "gemini", name: "Gemini", hue: .gemini, used: 0.08, pace: 0.10),
            Gauge(id: "antigravity-gemini", name: "Gemini", group: "Antigravity", hue: .gemini, used: 0.05, pace: 0.46),
            Gauge(id: "antigravity-claude", name: "Claude", group: "Antigravity", hue: .claude, used: 0.50, pace: 0.29,
                  runsOutAt: now.addingTimeInterval(2 * 86400)),
        ]
    }

    private static var emptyGauges: [Gauge] {
        sampleGauges(Date()).map { Gauge(id: $0.id, name: $0.name, group: $0.group, hue: $0.hue, problem: $0.id == "gemini" ? "Sign in" : nil) }
    }

    private static func fullGauges(_ now: Date) -> [Gauge] {
        zip(sampleGauges(now), [1, 0.93, 0.72, 0.004]).map { gauge, used in
            var gauge = gauge
            gauge.used = used
            gauge.resetsAt = now.addingTimeInterval(3600 * 40)
            gauge.runsOutAt = used > 0.9 ? now.addingTimeInterval(3600 * 20) : nil
            return gauge
        }
    }

    static func sampleDashboard(_ now: Date) -> DashboardData {
        var random = SystemRandomNumberGenerator.Seeded(seed: 7)
        let start = Calendar.current.startOfDay(for: now)
        let days = (0..<30).map { i -> DashboardData.Day in
            let busy = [3, 4, 9, 10, 11, 15, 16, 22, 26, 27, 28].contains(i)
            let scale = busy ? Double.random(in: 25...95, using: &random) : Double.random(in: 0...5, using: &random)
            var cost: [ModelFamily: Double] = i % 7 == 6 ? [:] : [
                .opus: scale * 0.62, .sonnet: scale * 0.14, .fable: scale * 0.12]
            if i > 12, i % 7 != 6 { cost[.neon] = scale * 0.2; cost[.otherGemini] = scale * 0.06 }
            return .init(date: Calendar.current.date(byAdding: .day, value: i - 29, to: start)!, cost: cost)
        }
        let shares = ModelFamily.allCases.map { f in DashboardData.Share(family: f, cost: days.reduce(0) { $0 + ($1.cost[f] ?? 0) }) }
            .filter { $0.cost > 0 }
        let heat = (0..<7).map { _ in (0..<24).map { h in
            (h > 8 || h < 2) && Bool.random(using: &random) ? pow(Double.random(in: 0...1, using: &random), 2) * 1000 : 0
        } }
        return DashboardData(
            totalCost: shares.reduce(0) { $0 + $1.cost }, days: days, shares: shares, heat: heat,
            agentSeconds: 87_240, toolCalls: 4_210, linesAdded: 9_875)
    }
}

extension SystemRandomNumberGenerator {
    /// The same made-up numbers every time, so two snapshots can be compared.
    struct Seeded: RandomNumberGenerator {
        private var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
