import AppKit
import SwiftUI

/// Developer tool: `Headroom --snapshot <folder>` draws the views with made-up data and quits.
/// It reads no logins; `--live` draws the saved readings and totals instead.
@MainActor
enum Snapshot {
    static func runIfRequested() async {
        guard let i = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > i + 1 else { return }
        let folder = URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
        let now = Date()
        let live = CommandLine.arguments.contains("--live")
        // A throwaway copy, so drawing never changes what the user chose.
        let preferences = Preferences.shared
        preferences.isTemporary = true
        let glances = live ? [("live-glance", LimitCache.load().gauges())]
            : [("glance", sampleGauges(now)), ("glance-empty", emptyGauges), ("glance-full", fullGauges(now))]
        for layout in GlanceLayout.allCases {
            for palette in Palette.allCases {
                preferences.layout = layout
                preferences.palette = palette
                for (name, gauges) in glances where palette == .lagoon || name.hasSuffix("glance") {
                    write(glance(gauges, layout: layout), to: folder, "\(name)-\(layout)-\(palette)", dark: true)
                }
            }
        }
        write(AppIcon(), to: folder, "icon", dark: true, scale: 1)
        for range in live ? DashboardRange.allCases : [.month] {
            let data = live ? await DashboardLoader.load(range) : sampleDashboard(now, range: range)
            for palette in Palette.allCases {
                preferences.palette = palette
                for dark in [false, true] {
                    let name = "\(live ? "live-\(range.rawValue)" : "dashboard")-\(palette)-\(dark ? "dark" : "light")"
                    write(DashboardView(data: data, range: .constant(range)), to: folder, name, dark: dark)
                }
            }
            preferences.palette = .lagoon
            let day = data?.days.lastIndex { $0.total().cost > 0 }
            write(DashboardView(data: data, range: .constant(range), pointedDay: day.map { $0 - 1 }), to: folder, "day-\(range.rawValue)", dark: true)
            write(DashboardView(data: data, range: .constant(range), openDay: day), to: folder, "hours-\(range.rawValue)", dark: true)
            write(DashboardView(data: data, range: .constant(range), only: .opus), to: folder, "only-\(range.rawValue)", dark: true)
        }
        for dark in [false, true] {
            writeWindow(SettingsView(model: UsageModel(showing: sampleGauges(now))), to: folder, "settings-\(dark ? "dark" : "light")", dark: dark)
        }
        exit(0)
    }

    private static func glance(_ gauges: [Gauge], layout: GlanceLayout) -> some View {
        let state = GlanceState()
        state.notch = CGSize(width: 185, height: 32)
        state.content = GlanceView.size(gauges: gauges.count, layout: layout)
        state.isOpen = true
        state.hover = .dashboard
        return GlanceShell(model: UsageModel(showing: gauges), state: state)
            .frame(width: 540, height: 330)
            .background(Color(hex: 0x8FA3AD))
    }

    private static func write(_ view: some View, to folder: URL, _ name: String, dark: Bool, scale: CGFloat = 2) {
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: view.environment(\.isSnapshot, true).environment(\.colorScheme, dark ? .dark : .light))
            renderer.scale = scale
            guard let image = renderer.cgImage else { return print("couldn't draw \(name)") }
            save(NSBitmapImageRep(cgImage: image), folder, name)
        }
    }

    /// Form controls are AppKit's, which only draws them in a window. This one never goes on screen.
    private static func writeWindow(_ view: some View, to folder: URL, _ name: String, dark: Bool) {
        let host = NSHostingView(rootView: view.environment(\.isSnapshot, true))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return print("couldn't draw \(name)") }
        host.cacheDisplay(in: host.bounds, to: image)
        save(image, folder, name)
    }

    private static func save(_ image: NSBitmapImageRep, _ folder: URL, _ name: String) {
        try? image.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
    }

    // MARK: Made-up data

    static func sampleGauges(_ now: Date) -> [Gauge] {
        [
            Gauge(id: "claude-weekly", name: "Claude", used: 0.31, pace: 0.42, resetsAt: now.addingTimeInterval(4 * 86400),
                  parts: [.init(family: .opus, share: 0.68), .init(family: .sonnet, share: 0.2), .init(family: .fable, share: 0.12)]),
            Gauge(id: "gemini-weekly", name: "Gemini", used: 0.08, pace: 0.10, resetsAt: now.addingTimeInterval(6.3 * 86400)),
            Gauge(id: "antigravity-weekly", name: "Gemini", place: "Antigravity", used: 0.22, pace: 0.46, resetsAt: now.addingTimeInterval(3.8 * 86400),
                  parts: [.init(family: .neon, share: 0.75), .init(family: .carbon, share: 0.25)]),
            Gauge(id: "antigravity-third-party-weekly", name: "Claude", place: "Antigravity", used: 0.50, pace: 0.29,
                  resetsAt: now.addingTimeInterval(5 * 86400), runsOutAt: now.addingTimeInterval(2 * 86400),
                  parts: [.init(family: .opus, share: 0.9), .init(family: .sonnet, share: 0.1)]),
        ]
    }

    private static var emptyGauges: [Gauge] {
        sampleGauges(Date()).map { Gauge(id: $0.id, name: $0.name, place: $0.place, problem: $0.place == nil ? nil : "Sign in") }
    }

    private static func fullGauges(_ now: Date) -> [Gauge] {
        zip(sampleGauges(now), [1, 0.93, 0.72, 0.004]).map { gauge, used in
            var gauge = gauge
            gauge.used = used
            gauge.resetsAt = now.addingTimeInterval(3600 * 40)
            gauge.runsOutAt = (0.9..<1).contains(used) ? now.addingTimeInterval(3600 * 20) : nil
            return gauge
        }
    }

    static func sampleDashboard(_ now: Date, range: DashboardRange) -> DashboardData {
        var random = SystemRandomNumberGenerator.Seeded(seed: 7)
        let start = Calendar.current.startOfDay(for: now)
        let days = (0..<range.rawValue).map { i -> DashboardData.Day in
            let date = Calendar.current.date(byAdding: .day, value: i - range.rawValue + 1, to: start)!
            var day = DashboardData.Day(date: date, weekday: (Calendar.current.component(.weekday, from: date) + 5) % 7)
            let scale = [3, 4, 9, 10, 11, 15, 16, 22, 26, 27].contains(i % 30) ? Double.random(in: 25...95, using: &random) : Double.random(in: 0...9, using: &random)
            guard i % 7 != 6 else { return day }
            for (family, share) in [(ModelFamily.opus, 0.62), (.sonnet, 0.14), (.fable, 0.12), (.neon, i > 12 ? 0.2 : 0), (.carbon, i > 12 ? 0.06 : 0)] where share > 0 {
                let cost = scale * share * Double.random(in: 0.6...1.4, using: &random)
                var activity = Activity(
                    cost: cost, tokens: cost * 1.4e6, agentSeconds: cost * 60, toolCalls: Int(cost * 5), linesAdded: Int(cost * 11), linesRemoved: Int(cost * 4))
                let hours = (0..<24).map { h in (h > 8 || h < 2) && Bool.random(using: &random) ? pow(Double.random(in: 0...1, using: &random), 2) : 0 }
                let sum = max(hours.reduce(0, +), 0.01)
                activity.hours = hours.map { $0 / sum * activity.tokens }
                day.models[family] = activity
            }
            return day
        }
        return DashboardData(range: range, days: days)
    }
}

/// A meter, half full.
private struct AppIcon: View {
    var body: some View {
        VStack(spacing: 26) {
            ForEach(0..<7, id: \.self) { row in
                HStack(spacing: 26) {
                    ForEach(Array([ModelFamily.opus, .sonnet, .fable].enumerated()), id: \.offset) { i, family in
                        RoundedRectangle(cornerRadius: 10)
                            .fill(row >= [3, 1, 4][i] ? Palette.lagoon.onBlack(family) : .white.opacity(0.1))
                    }
                }
            }
        }
        .padding(150)
        .frame(width: 824, height: 824)
        .background(Color(hex: 0x141415), in: .rect(cornerRadius: 186, style: .continuous))
        .padding(100)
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
