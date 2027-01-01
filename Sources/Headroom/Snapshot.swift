import AppKit
import SwiftUI
import UsageCore

/// Developer tool: `Headroom --snapshot <folder>` draws the views with made-up data and quits.
/// It reads no logins; `--live` draws the saved readings and totals instead. `--clear` leaves out what's
/// behind the glance, for `Scripts/readme-images.sh`.
@MainActor
enum Snapshot {
    #if DEBUG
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
                for (name, gauges) in glances where palette == .makers || name.hasSuffix("glance") {
                    write(glance(gauges, layout: layout), to: folder, "\(name)-\(layout)-\(palette)")
                }
            }
        }
        preferences.palette = .makers
        write(glance(sampleGauges(now), layout: .meters, isGreeting: true), to: folder, "greeting")
        write(glance([sampleGauges(now)[0]], layout: .meters, isGreeting: true), to: folder, "one-greeting")
        for range in DashboardRange.allCases {
            let data = live ? liveData[range] : sampleDashboard(now, range: range)
            for palette in Palette.allCases {
                preferences.palette = palette
                write(DashboardView(data: data, range: .constant(range)), to: folder, "\(live ? "live" : "dashboard")-\(range.rawValue)-\(palette)")
            }
            preferences.palette = .makers
            let day = data?.days.lastIndex { $0.total().cost > 0 }
            write(DashboardView(data: data, range: .constant(range), pointedDay: day.map { $0 - 1 }), to: folder, "day-\(range.rawValue)")
            write(DashboardView(data: data, range: .constant(range), openDay: day, pointedHour: 14), to: folder, "hours-\(range.rawValue)")
            write(DashboardView(data: data, range: .constant(range), heatOpen: HeatGrid.Cell(day: range == .week ? 2 : 0, hour: range == .quarter ? 23 : 14)), to: folder, "square-\(range.rawValue)")
            if range == .month, let days = data?.days, let busiest = days.indices.max(by: { days[$0].total().cost < days[$1].total().cost }) {
                write(DashboardView(data: data, range: .constant(range), openDay: busiest), to: folder, "busiest-day")
            }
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
                if let days = data?.days, let busiest = days.indices.max(by: { days[$0].total().cost < days[$1].total().cost }) {
                    write(DashboardView(data: data, range: .constant(range), openDay: busiest), to: folder, "line-busiest-day")
                }
            }
        }
        // One-provider dashboard: lines by model across palettes, ranges, hours, filtering and sparse/empty states.
        if !live {
            for range in DashboardRange.allCases {
                let claude = sampleDashboard(now, range: range, models: [.opus, .sonnet, .fable])
                for palette in Palette.allCases where palette == .makers || range == .month {
                    preferences.palette = palette
                    write(DashboardView(data: claude, range: .constant(range)), to: folder, "one-line-\(range.rawValue)-\(palette)")
                }
                if range == .month {
                    preferences.palette = .makers
                    let day = claude.days.lastIndex { $0.total().cost > 0 }
                    write(DashboardView(data: claude, range: .constant(range), pointedDay: day.map { $0 - 1 }), to: folder, "one-line-day-30")
                    write(DashboardView(data: claude, range: .constant(range), openDay: day, pointedHour: 14), to: folder, "one-line-hours-30")
                    write(DashboardView(data: claude, range: .constant(range), only: .sonnet), to: folder, "one-line-only-30")

                    let google = sampleDashboard(now, range: range, models: [.neon, .carbon])
                    write(DashboardView(data: google, range: .constant(range)), to: folder, "one-google-line-30-makers")

                    let oneModel = sampleDashboard(now, range: range, models: [.opus])
                    write(DashboardView(data: oneModel, range: .constant(range)), to: folder, "one-model-line-30")
                    preferences.chart = .bars
                    write(DashboardView(data: oneModel, range: .constant(range)), to: folder, "one-model-bars-30")

                    preferences.chart = .line
                    let brandNew = sampleDashboard(now, range: range, models: [.opus], activeDays: 1)
                    write(DashboardView(data: brandNew, range: .constant(range)), to: folder, "one-new-30")
                    let empty = sampleDashboard(now, range: range, models: [])
                    write(DashboardView(data: empty, range: .constant(range)), to: folder, "dashboard-empty-30")
                }
            }
        }
        preferences.palette = .makers
        preferences.chart = .line
        preferences.layout = .rings
        writeReadme(now, to: folder)
        for (name, height) in [("settings", 600), ("settings-all", nil)] as [(String, CGFloat?)] {
            writeWindow(SettingsView(model: UsageModel(showing: sampleGauges(now), gemini: .signedIn("you@example.com")), updates: Updates(showing: "1.0"), height: height), to: folder, name)
        }
        do {
            let news = Updates(showing: "1.0", hasNews: true)
            writeWindow(SettingsView(model: UsageModel(showing: sampleGauges(now)), updates: news, height: 600), to: folder, "news-settings")
            write(glance(sampleGauges(now), layout: .rings, updates: news), to: folder, "news-glance")
            write(glance([sampleGauges(now)[0]], layout: .rings, updates: news), to: folder, "news-glance-one")
            write(DashboardView(data: sampleDashboard(now, range: .month), range: .constant(.month), hasNews: news.hasNews), to: folder, "news-dashboard")
        }
        for layout in GlanceLayout.allCases {
            preferences.layout = layout
            for gauge in sampleGauges(now) {
                write(glance(sampleGauges(now), layout: layout, pointed: gauge.id), to: folder, "week-\(gauge.id)-\(layout)")
            }
            for (name, gauge) in oneProviderGauges(now) {
                write(glance([gauge], layout: layout), to: folder, "one-\(name)-\(layout)")
            }
            // One-provider hover: shows model split on the pointed dial only.
            let samples = sampleGauges(now)
            write(glance([samples[0]], layout: layout, pointed: "claude.fiveHour"), to: folder, "one-models-5h-\(layout)")
            write(glance([samples[0]], layout: layout, pointed: "claude.week"), to: folder, "one-models-week-\(layout)")
            write(glance([samples[2]], layout: layout, pointed: "antigravity.week"), to: folder, "one-models-single-\(layout)")
            // Two providers (narrow panel, with and without a warning sentence).
            let pair = [samples[0], samples[2]]
            write(glance(pair, layout: layout), to: folder, "two-\(layout)")
            var pairWarn = pair
            pairWarn[1].week.used = 1
            write(glance(pairWarn, layout: layout), to: folder, "two-warning-\(layout)")
            var pairStale = pair
            pairStale[0].problem = ReadingProblem(.offline)
            pairStale[0].fetchedAt = now - 2 * 3600
            write(glance(pairStale, layout: layout), to: folder, "two-stale-\(layout)")
            var drag = Reorder(samples.map(\.id), lengths: [124, 124, 124], from: 0)
            drag.move(by: 90)
            write(glance(samples, layout: layout, drag: drag), to: folder, "reordering-\(layout)")
        }
        preferences.layout = .rings
        // More than one account (ADR 0020): separate, grouped, many, and where they're listed.
        let (accounts, accountGauges) = sampleAccounts(now)
        preferences.accounts = accounts
        for layout in GlanceLayout.allCases {
            preferences.layout = layout
            write(glance(Array(accountGauges.prefix(4)), layout: layout), to: folder, "accounts-four-\(layout)")
            write(glance(accountGauges.filter { $0.id != "codex-3" }, layout: layout), to: folder, "accounts-separate-\(layout)")
            write(glance(accountGauges, layout: layout, pointed: "claude-2"), to: folder, "accounts-many-\(layout)")
            preferences.groupsAccounts = true
            write(glance(accountGauges, layout: layout), to: folder, "accounts-grouped-\(layout)")
            write(glance(accountGauges.filter { $0.id.hasPrefix("claude") }, layout: layout), to: folder, "accounts-grouped-one-\(layout)")
            preferences.groupsAccounts = false
        }
        preferences.layout = .rings
        preferences.groupsAccounts = true
        let grouped = LimitCache.fitting(accountGauges, grouped: true).filter { $0.count > 0 }.flatMap(\.members)
        write(DashboardView(data: sampleDashboard(now, range: .month), range: .constant(.month), accounts: grouped), to: folder, "accounts-dashboard")
        preferences.groupsAccounts = false
        writeWindow(SettingsView(model: UsageModel(showing: Array(accountGauges.prefix(5)))), to: folder, "accounts-settings")
        write(glance(accountGauges, layout: .meters, isGreeting: true), to: folder, "accounts-greeting")
        write(glance(sampleProvidersAndAccounts(now), layout: .rings), to: folder, "providers-accounts-rings")
        preferences.accounts = []
        // Unnotched display (narrower) and wider 200 pt Air notch.
        write(glance([sampleGauges(now)[0]], layout: .rings, notch: CGSize(width: 185, height: 6)), to: folder, "one-no-notch-rings")
        write(glance([sampleGauges(now)[0]], layout: .rings, notch: CGSize(width: 200, height: 32)), to: folder, "one-air-notch-rings")
        var fiveHourOnly = sampleGauges(now)[0]; fiveHourOnly.windows = [.fiveHour]
        write(glance([fiveHourOnly], layout: .rings, notch: CGSize(width: 185, height: 6)), to: folder, "one-single-no-notch-rings")
        writeWindow(SettingsView(model: UsageModel(showing: [sampleGauges(now)[0]])), to: folder, "one-settings")
        writeWindow(SettingsView(model: UsageModel(showing: [sampleGauges(now)[0]]), isAdding: true), to: folder, "adding-settings")
        writeWindow(SettingsView(model: UsageModel(showing: Array(sampleGauges(now).prefix(3))), removing: "claude"), to: folder, "removing-settings")
        // Claude, Codex and Antigravity; Claude alone; and nothing, on a Mac without a notch.
        var codex = sampleGauges(now)[1]
        (codex.id, codex.name) = ("codex", "Codex")
        for (name, gauges) in [("three", [sampleGauges(now)[0], codex, sampleGauges(now)[2]]), ("one", [sampleGauges(now)[0]]), ("none", [])] {
            writeWindow(FirstRunView(model: UsageModel(showing: gauges), hasNotch: !gauges.isEmpty), to: folder, "first-run-\(name)")
        }
        if !live {
            let problemModel = UsageModel(
                showing: sampleGauges(now),
                gemini: .signedIn("you@example.com"),
                problems: [
                    .claude: ReadingProblem(.signedOut, detail: "HTTP 403"),
                    .antigravity: ReadingProblem(.unavailable, detail: "HTTP 503"),
                ])
            writeWindow(SettingsView(model: problemModel), to: folder, "settings-problems")
            let sampleReport = BugReport.make(
                providers: [
                    .init(name: "Claude", fetchedAt: now - 120),
                    .init(name: "Codex", problem: ReadingProblem(.badFormat, detail: "missing rate_limit"), fetchedAt: now - 7200),
                    .init(name: "Gemini", fetchedAt: now - 300),
                ],
                layout: .rings, chart: .bars, now: now,
                appVersion: "1.0 (1)", macOSVersion: "15.4 (24E248)", macModel: "Mac16,1 (Apple M4)",
                redactor: BugReport.Redactor(home: "/Users/example", userNames: []))
            writeWindow(BugReportSheet(report: sampleReport, openURL: { _ in }), to: folder, "bug-report")
        }
    }

    /// The README's pictures, with the apps most people have. Drawn in rings, lines and the makers palette.
    private static func writeReadme(_ now: Date, to folder: URL) {
        func codex(_ gauges: [Gauge]) -> [Gauge] {
            var gauges = gauges
            (gauges[1].id, gauges[1].name) = ("codex", "Codex")
            return gauges
        }
        var week = codex(sampleGauges(now))
        week[0].usable = 0.45
        write(glance(codex(sampleGauges(now)), layout: .rings), to: folder, "readme-glance")
        write(glance(week, layout: .rings, pointed: "claude"), to: folder, "readme-week")
        write(glance(codex(fullGauges(now)), layout: .rings), to: folder, "readme-warning")
        writeWindow(SettingsView(model: UsageModel(showing: codex(sampleGauges(now))), updates: Updates(showing: "1.0"), height: 600), to: folder, "readme-settings")
        // Some of Opus's share, given to Codex's model.
        let sample = sampleDashboard(now, range: .month)
        let days = sample.days.map { day in
            var day = day
            guard let all = day.models[.opus] else { return day }
            func part(_ share: Double) -> Activity {
                var part = Activity(
                    cost: all.cost * share, tokens: all.tokens * share, agentSeconds: all.agentSeconds * share, toolCalls: Int(Double(all.toolCalls) * share),
                    linesAdded: Int(Double(all.linesAdded) * share), linesRemoved: Int(Double(all.linesRemoved) * share))
                part.hours = all.hours.map { $0 * share }
                return part
            }
            (day.models[.opus], day.models[.astra]) = (part(0.6), part(0.4))
            return day
        }
        write(DashboardView(data: DashboardData(range: .month, days: days), range: .constant(.month)), to: folder, "readme-dashboard")
    }

    private static func glance(
        _ gauges: [Gauge], layout: GlanceLayout, pointed: Dial.ID? = nil, drag: Reorder? = nil,
        isGreeting: Bool = false, updates: Updates? = nil, notch: CGSize = CGSize(width: 185, height: 32)
    ) -> some View {
        let state = GlanceState()
        state.notch = notch
        state.content = isGreeting ? Greeting.size : GlanceView.size(for: gauges, notch: notch)
        state.isGreeting = isGreeting
        state.isOpen = true
        state.pointed = pointed
        state.drag = drag
        state.updates = updates
        return GlanceShell(model: UsageModel(showing: gauges), state: state)
            // Two rows of dials need more.
            .frame(width: 540, height: state.content.height > 250 ? 400 : 330)
            .background(CommandLine.arguments.contains("--clear") ? .clear : Color(hex: 0x8FA3AD))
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
    #endif

    // MARK: Made-up data

    static func sampleGauges(_ now: Date) -> [Gauge] {
        func limit(_ id: String, _ name: String, _ window: Limit.Window, _ used: Double, pace: Double, out: Double? = nil) -> Limit {
            let length: Double = window == .week ? 7 * 86400 : 5 * 3600
            return Limit(id: id, name: name, window: window, used: used, pace: pace, resetsAt: now + length * (1 - pace), runsOutAt: out.map { now + length * $0 })
        }
        return [
            Gauge(
                id: "claude", name: "Claude",
                fiveHour: limit("c5", "Claude", .fiveHour, 0.62, pace: 0.7),
                week: limit("cw", "Claude", .week, 0.31, pace: 0.42),
                parts: [.init(family: .opus, share: 0.62), .init(family: .sonnet, share: 0.28), .init(family: .fable, share: 0.10)],
                weekParts: [.init(family: .opus, share: 0.56), .init(family: .sonnet, share: 0.30), .init(family: .fable, share: 0.14)]),
            Gauge(id: "gemini", name: "Gemini", fiveHour: limit("g5", "Gemini", .fiveHour, 0.08, pace: 0.3), week: limit("gw", "Gemini", .week, 0.04, pace: 0.1)),
            Gauge(
                id: "antigravity", name: "Antigravity",
                fiveHour: limit("a5", "Antigravity", .fiveHour, 0.25, pace: 0.5),
                week: limit("aw", "Antigravity", .week, 0.1, pace: 0.48),
                others: [limit("acw", "Claude in Antigravity", .week, 0.5, pace: 0.29, out: 0.29)],
                parts: [.init(family: .neon, share: 0.70), .init(family: .carbon, share: 0.30)],
                weekParts: [.init(family: .neon, share: 1.0)]),
        ]
    }

    #if DEBUG

    private static var emptyGauges: [Gauge] {
        sampleGauges(Date()).map { gauge in
            func clear(_ limit: Limit) -> Limit { Limit(id: limit.id, name: limit.name, window: limit.window) }
            return Gauge(id: gauge.id, name: gauge.name, fiveHour: clear(gauge.fiveHour), week: clear(gauge.week), others: gauge.others.map(clear),
                         problem: gauge.id == "claude" ? ReadingProblem(.signedOut) : nil)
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

    /// Two Claude logins, three Codex ones, and Antigravity.
    private static func sampleAccounts(_ now: Date) -> ([Account], [Gauge]) {
        let samples = sampleGauges(now)
        func account(_ base: Gauge, _ id: String, _ name: String, fiveHour: Double, week: Double, resetIn: Double, pace: Double) -> Gauge {
            var gauge = base
            (gauge.id, gauge.name, gauge.parts, gauge.weekParts) = (id, name, [], [])
            gauge.fiveHour = Limit(id: "\(id).session", name: name, window: .fiveHour, used: fiveHour, pace: pace, resetsAt: now + resetIn)
            gauge.week = Limit(id: "\(id).weekly", name: name, window: .week, used: week, pace: 0.4, resetsAt: now + 4 * 86400)
            return gauge
        }
        let accounts = [
            Account(id: "claude-2", provider: .claude, folder: NSHomeDirectory() + "/.claude-home"),
            Account(id: "codex-2", provider: .codex, folder: NSHomeDirectory() + "/.codex-work"),
            Account(id: "codex-3", provider: .codex, folder: NSHomeDirectory() + "/.codex-side"),
        ]
        let gauges = [
            account(samples[0], "claude", "Claude", fiveHour: 0.62, week: 0.31, resetIn: 2 * 3600, pace: 0.6),
            account(samples[0], "claude-2", "Claude Home", fiveHour: 0.18, week: 0.72, resetIn: 4 * 3600, pace: 0.2),
            account(samples[0], "codex", "Codex", fiveHour: 0.05, week: 0.12, resetIn: 3 * 3600 + 1200, pace: 0.35),
            account(samples[0], "codex-2", "Codex Work", fiveHour: 0.81, week: 0.44, resetIn: 50 * 60, pace: 0.83),
            samples[2],
            account(samples[0], "codex-3", "Codex 3", fiveHour: 0.33, week: 0.2, resetIn: 90 * 60, pace: 0.7),
        ]
        return (accounts, gauges)
    }

    /// Two Claude logins plus Codex, Antigravity, Cursor, Copilot and Grok (monthly windows).
    private static func sampleProvidersAndAccounts(_ now: Date) -> [Gauge] {
        let samples = sampleGauges(now)
        func fiveHour(_ id: String, _ name: String, used: Double, week: Double, resetIn: Double, pace: Double) -> Gauge {
            Gauge(
                id: id, name: name,
                fiveHour: Limit(id: "\(id).session", name: name, window: .fiveHour, used: used, pace: pace, resetsAt: now + resetIn),
                week: Limit(id: "\(id).weekly", name: name, window: .week, used: week, pace: 0.4, resetsAt: now + 4 * 86400))
        }
        func monthly(_ id: String, _ name: String, used: Double, daysLeft: Double, pace: Double) -> Gauge {
            Gauge(
                id: id, name: name,
                fiveHour: Limit(id: "\(id).session", name: name, window: .fiveHour),
                week: Limit(id: "\(id).monthly", name: name, window: .week, label: "Month", used: used, pace: pace, resetsAt: now + daysLeft * 86400),
                windows: [.week])
        }
        return [
            fiveHour("claude", "Claude", used: 0.62, week: 0.31, resetIn: 2 * 3600, pace: 0.6),
            fiveHour("claude-2", "Claude Home", used: 0.18, week: 0.45, resetIn: 4 * 3600, pace: 0.2),
            fiveHour("codex", "Codex", used: 0.35, week: 0.22, resetIn: 3 * 3600 + 1200, pace: 0.4),
            samples[2],
            monthly("cursor", "Cursor plan", used: 0.42, daysLeft: 12, pace: 0.6),
            monthly("copilot", "Copilot", used: 0.58, daysLeft: 9, pace: 0.7),
            monthly("grok", "Grok Build", used: 0.24, daysLeft: 18, pace: 0.4),
        ]
    }

    private static func oneProviderGauges(_ now: Date) -> [(String, Gauge)] {
        let samples = sampleGauges(now)
        var usedUp = samples[0]
        usedUp.fiveHour.used = 1
        usedUp.week.used = 1

        var early = samples[0]
        early.fiveHour.used = 0.88
        early.fiveHour.runsOutAt = now + 1800
        early.week.used = 0.78
        early.week.runsOutAt = now + 2 * 86400

        let signedOut = emptyGauges[0]
        var reading = emptyGauges[0]
        reading.problem = nil

        var fiveHourOnly = samples[0]
        fiveHourOnly.windows = [.fiveHour]

        var weekOnly = samples[0]
        weekOnly.windows = [.week]
        weekOnly.week.used = 0.78
        weekOnly.week.runsOutAt = now + 2 * 86400

        var stale = samples[0]
        stale.problem = ReadingProblem(.offline)
        stale.fetchedAt = now - 2 * 3600

        let codexMonthly = Gauge(
            id: "codex", name: "Codex",
            fiveHour: Limit(id: "codex.session", name: "Codex", window: .fiveHour),
            week: Limit(id: "codex.monthly", name: "Codex", window: .week, label: "30 days", used: 0.44, pace: 0.52, resetsAt: now + 14 * 86400),
            windows: [.week])

        return [
            ("claude", samples[0]),
            ("gemini", samples[1]),
            ("antigravity", samples[2]),
            ("used-up", usedUp),
            ("early", early),
            ("signed-out", signedOut),
            ("reading", reading),
            ("stale", stale),
            ("fivehour-only", fiveHourOnly),
            ("week-only", weekOnly),
            ("codex-30d", codexMonthly),
        ]
    }
    #endif

    static func sampleDashboard(
        _ now: Date, range: DashboardRange,
        models: Set<ModelFamily>? = nil,
        activeDays: Int? = nil
    ) -> DashboardData {
        var random = SystemRandomNumberGenerator.Seeded(seed: 7)
        let start = Calendar.current.startOfDay(for: now)
        let days = (0..<range.rawValue).map { i -> DashboardData.Day in
            let date = Calendar.current.date(byAdding: .day, value: i - range.rawValue + 1, to: start)!
            var day = DashboardData.Day(date: date, weekday: (Calendar.current.component(.weekday, from: date) + 5) % 7)
            let scale = [3, 4, 9, 10, 11, 15, 16, 22, 26, 27].contains(i % 30) ? Double.random(in: 25...95, using: &random) : Double.random(in: 0...9, using: &random)
            if let activeDays, i < range.rawValue - activeDays { return day }
            guard activeDays != nil || i % 7 != 6 else { return day }
            let defaultShares: [(ModelFamily, Double)] = [(.opus, 0.62), (.sonnet, 0.14), (.fable, 0.12), (.neon, i > 12 ? 0.2 : 0), (.carbon, i > 12 ? 0.06 : 0)]
            let shares: [(ModelFamily, Double)] = models.map { chosen in
                [(ModelFamily.opus, 0.56), (.sonnet, 0.26), (.fable, 0.18), (.neon, 0.68), (.carbon, 0.32)].filter { chosen.contains($0.0) }
            } ?? defaultShares
            for (family, share) in shares where share > 0 {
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
