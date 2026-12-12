import AppKit
import SwiftUI

/// Developer tool: `Headroom --snapshot <folder>` draws the views with made-up data and quits.
/// It reads no logins; `--live` draws the saved readings and totals instead.
@MainActor
enum Snapshot {
    static func runIfRequested() {
        guard let i = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.count > i + 1 else { return }
        let folder = URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
        let live = CommandLine.arguments.contains("--live")
        if live {
            Task { @MainActor in
                var liveData: [DashboardRange: DashboardData] = [:]
                for range in DashboardRange.allCases {
                    if let d = await DashboardLoader.load(range) { liveData[range] = d }
                }
                writeAll(to: folder, live: true, liveData: liveData)
                exit(0)
            }
            RunLoop.main.run()
        } else {
            writeAll(to: folder, live: false, liveData: [:])
            exit(0)
        }
    }

    private static func writeAll(to folder: URL, live: Bool, liveData: [DashboardRange: DashboardData]) {
        let now = Date()
        // A throwaway copy, so drawing never changes what the user chose.
        let preferences = Preferences.shared
        preferences.isTemporary = true
        preferences.measure = .cost
        preferences.chart = .bars
        let glances = live ? [("live-glance", LimitCache.load().gauges())]
            : [("glance", sampleGauges(now)), ("glance-empty", emptyGauges), ("glance-full", fullGauges(now))]
        for layout in GlanceLayout.allCases {
            for palette in Palette.allCases {
                preferences.layout = layout
                preferences.palette = palette
                for (name, gauges) in glances where palette == .catppuccin || name.hasSuffix("glance") {
                    write(glance(gauges, layout: layout), to: folder, "\(name)-\(layout)-\(palette)")
                }
            }
        }
        preferences.palette = .catppuccin
        write(glance(sampleGauges(now), layout: .meters, isGreeting: true), to: folder, "greeting")
        for range in DashboardRange.allCases {
            let data = live ? liveData[range] : sampleDashboard(now, range: range)
            for palette in Palette.allCases {
                preferences.palette = palette
                write(DashboardView(data: data, range: .constant(range)), to: folder, "\(live ? "live" : "dashboard")-\(range.rawValue)-\(palette)")
            }
            preferences.palette = .catppuccin
            let day = data?.days.lastIndex { $0.total().cost > 0 }
            write(DashboardView(data: data, range: .constant(range), pointedDay: day.map { $0 - 1 }), to: folder, "day-\(range.rawValue)")
            write(DashboardView(data: data, range: .constant(range), openDay: day, pointedHour: 14), to: folder, "hours-\(range.rawValue)")
            preferences.measure = .tokens
            write(DashboardView(data: data, range: .constant(range)), to: folder, "tokens-\(range.rawValue)")
            preferences.measure = .cost
            write(DashboardView(data: data, range: .constant(range), only: .opus), to: folder, "only-\(range.rawValue)")
        }
        preferences.chart = .line
        preferences.palette = .makers
        for range in DashboardRange.allCases {
            let data = live ? liveData[range] : sampleDashboard(now, range: range)
            write(DashboardView(data: data, range: .constant(range)), to: folder, "line-\(range.rawValue)-makers")
            if range == .month {
                let day = data?.days.lastIndex { $0.total().cost > 0 }
                write(DashboardView(data: data, range: .constant(range), pointedDay: day.map { $0 - 1 }), to: folder, "line-day-\(range.rawValue)")
                write(DashboardView(data: data, range: .constant(range), openDay: day, pointedHour: 14), to: folder, "line-hours-\(range.rawValue)")
                preferences.measure = .tokens
                write(DashboardView(data: data, range: .constant(range)), to: folder, "line-tokens-\(range.rawValue)")
                preferences.measure = .cost
                write(DashboardView(data: data, range: .constant(range), only: .opus), to: folder, "line-only-\(range.rawValue)")
            }
        }
        preferences.chart = .bars
        preferences.palette = .catppuccin
        preferences.layout = .rings
        writeWindow(SettingsView(model: UsageModel(showing: sampleGauges(now))), to: folder, "settings")
        for texture in Texture.available {
            preferences.texture = texture
            for layout in GlanceLayout.allCases {
                preferences.layout = layout
                if !texture.isGlass { write(glance(sampleGauges(now), layout: layout), to: folder, "texture-\(texture)-\(layout)") }
                for gauge in texture == .solid ? sampleGauges(now) : [] {
                    write(glance(sampleGauges(now), layout: layout, pointed: gauge.id), to: folder, "week-\(gauge.id)-\(layout)")
                }
            }
            let dashboard = DashboardView(data: sampleDashboard(now, range: .month), range: .constant(.month))
            if !texture.isGlass { write(dashboard, to: folder, "texture-\(texture)-dashboard"); continue }
            #if DEBUG
            for (name, desktop) in GlassShot.desktops.sorted(by: { $0.key < $1.key }) {
                let settings = SettingsView(model: UsageModel(showing: sampleGauges(now))).clipShape(.rect(cornerRadius: 16))
                GlassShot.write(settings, over: desktop, size: CGSize(width: 660, height: 900), to: folder.appendingPathComponent("\(texture)-settings-\(name).png"))
                let greeting = glance(sampleGauges(now), layout: .meters, backdrop: .clear, isGreeting: true)
                GlassShot.write(greeting.frame(width: 640, height: 360, alignment: .top), over: desktop, size: CGSize(width: 640, height: 360),
                                to: folder.appendingPathComponent("\(texture)-greeting-\(name).png"))
                for layout in GlanceLayout.allCases {
                    preferences.layout = layout
                    GlassShot.write(glance(sampleGauges(now), layout: layout, backdrop: .clear).frame(width: 640, height: 360, alignment: .top), over: desktop,
                                    size: CGSize(width: 640, height: 360), to: folder.appendingPathComponent("\(texture)-\(layout)-\(name).png"))
                }
                GlassShot.write(dashboard.clipShape(.rect(cornerRadius: 16)), over: desktop, size: CGSize(width: 920, height: 680),
                                to: folder.appendingPathComponent("\(texture)-dashboard-\(name).png"))
            }
            #endif
        }
    }

    private static func glance(_ gauges: [Gauge], layout: GlanceLayout, pointed: Gauge.ID? = nil, backdrop: Color = Color(hex: 0x8FA3AD), isGreeting: Bool = false) -> some View {
        let state = GlanceState()
        state.notch = CGSize(width: 185, height: 32)
        state.content = isGreeting ? Greeting.size : GlanceView.size
        state.isGreeting = isGreeting
        state.isOpen = true
        state.hover = .dashboard
        state.pointed = pointed
        return GlanceShell(model: UsageModel(showing: gauges), state: state)
            .frame(width: 540, height: 330)
            .background(backdrop)
    }

    private static func write(_ view: some View, to folder: URL, _ name: String, scale: CGFloat = 2) {
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: view.environment(\.isSnapshot, true).environment(\.colorScheme, .dark))
            renderer.scale = scale
            guard let image = renderer.cgImage else { return print("couldn't draw \(name)") }
            save(NSBitmapImageRep(cgImage: image), folder, name)
        }
    }

    /// Form controls are AppKit's, which only draws them in a window. This one never goes on screen.
    private static func writeWindow(_ view: some View, to folder: URL, _ name: String) {
        let host = NSHostingView(rootView: view.environment(\.isSnapshot, true))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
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
        func limit(_ id: String, _ name: String, _ window: Limit.Window, _ used: Double, pace: Double, out: Double? = nil) -> Limit {
            let length: Double = window == .week ? 7 * 86400 : 5 * 3600
            return Limit(id: id, name: name, window: window, used: used, pace: pace, resetsAt: now + length * (1 - pace), runsOutAt: out.map { now + length * $0 })
        }
        return [
            Gauge(id: "claude", name: "Claude", fiveHour: limit("c5", "Claude", .fiveHour, 0.62, pace: 0.7), week: limit("cw", "Claude", .week, 0.31, pace: 0.42),
                  parts: [.init(family: .opus, share: 0.68), .init(family: .sonnet, share: 0.2), .init(family: .fable, share: 0.12)],
                  weekParts: [.init(family: .opus, share: 0.8), .init(family: .sonnet, share: 0.2)]),
            Gauge(id: "gemini", name: "Gemini", fiveHour: limit("g5", "Gemini", .fiveHour, 0.08, pace: 0.3), week: limit("gw", "Gemini", .week, 0.04, pace: 0.1)),
            Gauge(id: "antigravity", name: "Antigravity", fiveHour: limit("a5", "Antigravity", .fiveHour, 0.25, pace: 0.5),
                  week: limit("aw", "Antigravity", .week, 0.1, pace: 0.48),
                  others: [limit("acw", "Claude in Antigravity", .week, 0.5, pace: 0.29, out: 0.29)],
                  parts: [.init(family: .neon, share: 0.75), .init(family: .carbon, share: 0.25)], weekParts: [.init(family: .neon, share: 1)]),
        ]
    }

    private static var emptyGauges: [Gauge] {
        sampleGauges(Date()).map { gauge in
            func clear(_ limit: Limit) -> Limit { Limit(id: limit.id, name: limit.name, window: limit.window) }
            return Gauge(id: gauge.id, name: gauge.name, fiveHour: clear(gauge.fiveHour), week: clear(gauge.week), others: gauge.others.map(clear),
                         problem: gauge.id == "claude" ? "Sign in" : nil)
        }
    }

    private static func fullGauges(_ now: Date) -> [Gauge] {
        var gauges = sampleGauges(now)
        gauges[0].fiveHour.used = 1
        gauges[1].fiveHour.used = 0.93
        gauges[1].fiveHour.runsOutAt = now + 1800
        gauges[2].fiveHour.used = 0.003
        gauges[2].week.used = 1
        return gauges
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
