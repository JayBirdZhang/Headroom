import AppKit
import ServiceManagement
import SwiftUI

/// When the first-run window shows: once, to people who have never used the app.
enum FirstRun {
    static let shown = "firstRunShown"
    /// Anything the app saves once it's used. What an update or a move to a new app ID leaves behind isn't here.
    static let traces = [
        "layout", "chart", "palette", "measure", "range", "hiddenGauges", "shownGauges", "gaugeOrder",
        "movesPointer", "sendsAlerts", "alertsSent", "historyReadAt",
    ]

    /// `--first-run` shows it again. Made-up data alone never does, so benchmarks and tests aren't interrupted.
    static func isDue(arguments: [String], isSet: (String) -> Bool, hasLimits: () -> Bool) -> Bool {
        if arguments.contains("--first-run") { return true }
        return !arguments.contains("--demo") && !isSet(shown) && !hasLimits() && !traces.contains(where: isSet)
    }

    @MainActor static var isDue: Bool {
        isDue(arguments: CommandLine.arguments, isSet: { UserDefaults.standard.object(forKey: $0) != nil }, hasLimits: { LimitCache.isSaved })
    }
}

/// Where the app is, how it can look and what it found. Nothing here reads a login unless a button is pressed.
struct FirstRunView: View {
    var model: UsageModel
    var hasNotch = NSScreen.screens.contains(where: \.hasNotch)
    var done: () -> Void = {}
    @Bindable private var preferences = Preferences.shared
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var problem: String?

    var body: some View {
        let gauges = examples, days = Self.days
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Headroom").font(.figure(22)).accessibilityAddTraits(.isHeader)
                Text(Self.place(hasNotch: hasNotch))
            }
            VStack(alignment: .leading, spacing: 8) {
                heading("Limits", detail: "Example numbers")
                HStack(spacing: 8) {
                    card(GlanceLayout.rings.name, isChosen: preferences.layout == .rings, AnyView(glance(.rings, gauges))) { preferences.layout = .rings }
                    card(GlanceLayout.meters.name, isChosen: preferences.layout == .meters, AnyView(glance(.meters, gauges))) { preferences.layout = .meters }
                }
                heading("Dashboard").padding(.top, 8)
                HStack(spacing: 8) {
                    card(ChartStyle.line.name, isChosen: preferences.chart == .line, AnyView(chart(.line, days))) { preferences.chart = .line }
                    card(ChartStyle.bars.name, isChosen: preferences.chart == .bars, AnyView(chart(.bars, days))) { preferences.chart = .bars }
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                let found = Self.found(model.foundSources.filter { $0.provider != .gemini })
                row(found.title, detail: found.detail)
                line
                HStack(spacing: 10) {
                    row("Gemini", detail: geminiDetail)
                    if model.gemini == .off || model.gemini == .signedOut { RowActionButton(title: "Sign in", isEnabled: true, action: model.signInGemini) }
                }
                line
                Toggle(isOn: $opensAtLogin) { Text("Open at login").frame(maxWidth: .infinity, alignment: .leading) }
                    .toggleStyle(Switch())
                    .frame(height: 36)
                if let problem { Text(problem).foregroundStyle(Surface.warning) }
            }
            HStack {
                Text("Change this and more in Settings, the gear above your limits").font(.system(size: 11)).foregroundStyle(Surface.secondary)
                Spacer()
                RowActionButton(title: "Done", isEnabled: true, action: done).keyboardShortcut(.defaultAction)
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(Surface.primary)
        .padding(EdgeInsets(top: 12, leading: 32, bottom: 24, trailing: 32))
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .background { Color.black.ignoresSafeArea() }
        .movesWindow()
        .onExitCommand(perform: done)
        .onChange(of: opensAtLogin) { _, on in
            guard !model.isDemo else { return }
            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {
                problem = error.localizedDescription
                opensAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }

    // MARK: Words

    static func place(hasNotch: Bool) -> String {
        hasNotch ? "It lives in your notch. Point at it to see your limits, click for the dashboard."
            : "It lives in the middle of your screen's top edge.\nPoint there to see your limits, click for the dashboard."
    }

    /// The first reading comes with the first glance. Claude's login is usually in the Keychain, so that's when macOS could ask.
    static func found(_ sources: [LimitCache.Source]) -> (title: String, detail: String) {
        guard !sources.isEmpty else {
            return ("Nothing found yet", "Works with Claude Code, Codex and Antigravity. Sign in to one and Headroom finds it.")
        }
        let names = sources.map { $0.isBeta ? "\($0.name) (Beta)" : $0.name }.joined(separator: ", ")
        let asks = sources.contains { $0.provider == .claude }
        return sources.count == 1 ? ("Found \(names)", "Headroom uses its login." + (asks ? " macOS may ask you to allow that." : ""))
            : ("Found \(names)", "Headroom uses their logins." + (asks ? " macOS may ask you to allow Claude's." : ""))
    }

    private var geminiDetail: String {
        switch model.gemini {
        case .off: "Asks you to sign in to Google"
        case .signedOut: "Signed out"
        case let .signedIn(email): email ?? "Signed in"
        case .browser: "Uses your browser's Google login"
        }
    }

    // MARK: Previews

    /// The apps are this Mac's, but not the numbers: reading real ones could make macOS ask about a login.
    private var examples: [Gauge] {
        let samples = Snapshot.sampleGauges(Date()), found = model.foundSources.prefix(2)
        guard !found.isEmpty else { return [samples[0]] }
        return zip(found, [samples[0], samples[2]]).map { source, sample in
            var gauge = sample
            (gauge.id, gauge.name) = (source.id, source.name)
            return gauge
        }
    }

    /// Down to the names: when a limit resets matters less here. The pace mark sticks out on the left.
    private func glance(_ layout: GlanceLayout, _ gauges: [Gauge]) -> some View {
        GaugeRow(gauges: gauges, layout: layout, isFilled: true, pitch: 110)
            .frame(height: 127, alignment: .top)
            .padding(.horizontal, 8).clipped().padding(.horizontal, -8)
    }

    /// Two weeks with a few busy days and two makers.
    private static let days = Snapshot.sampleDashboard(Date(), range: .month).days.suffix(14).map { $0.models.mapValues(\.cost) }

    /// The dashboard's own chart at half its size, without the amounts and names around it, which would be too small to read.
    private func chart(_ style: ChartStyle, _ days: [[ModelFamily: Double]]) -> some View {
        Group {
            switch style {
            case .line: LineChart(values: days, measure: .cost, labels: [:], name: { _ in "" }, pointed: .constant(nil))
            case .bars: BarChart(values: days, measure: .cost, labels: [:], name: { _ in "" }, pointed: .constant(nil))
            }
        }
        .frame(width: 484, height: 176)
        .scaleEffect(0.5, anchor: .topLeading)
        .frame(width: 220, height: 78, alignment: .topLeading)
        .clipped()
    }

    // MARK: Parts

    private func card(_ name: String, isChosen: Bool, _ preview: AnyView, choose: @escaping () -> Void) -> some View {
        Button(action: choose) {
            VStack(spacing: 8) {
                preview.allowsHitTesting(false).accessibilityHidden(true)
                HStack {
                    Text(name).font(.system(size: 12, weight: .medium))
                    Spacer()
                    Image(systemName: isChosen ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
                }
                .foregroundStyle(isChosen ? Surface.primary : Surface.secondary)
            }
            .padding(12)
        }
        .buttonStyle(Card(isChosen: isChosen))
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func heading(_ title: String, detail: String = "") -> some View {
        HStack {
            Text(title).font(.system(size: 12, weight: .medium))
            Spacer()
            Text(detail).font(.system(size: 11))
        }
        .foregroundStyle(Surface.secondary)
    }

    private var line: some View { Rectangle().fill(Surface.hairline).frame(height: 1) }

    private func row(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.system(size: 11)).foregroundStyle(Surface.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Outlined like the palettes in Settings, but always black, so the unlit segments stay visible.
private struct Card: ButtonStyle {
    var isChosen: Bool
    @State private var isPointed = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(isChosen ? Surface.secondary : isPointed ? Surface.pressed : Surface.hairline, lineWidth: isChosen ? 1.5 : 1)
            }
            .contentShape(.rect)
            .onHover { isPointed = $0 }
            .animation(.easeOut(duration: 0.12), value: isPointed)
    }
}
