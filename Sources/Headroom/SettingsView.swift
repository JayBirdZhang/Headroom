import AppKit
import ServiceManagement
import SwiftUI

/// One short page, built from the dashboard's parts. The glance at the top is the real one, so every
/// choice about its looks shows at once.
struct SettingsView: View {
    var model: UsageModel
    var alerts: Alerts?
    var updates: Updates?
    /// On a screen that's too small for all of it, the height there is. The page scrolls then.
    var room: CGFloat?
    @Bindable private var preferences = Preferences.shared
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var problem: String?
    @State private var pointed: Dial.ID?
    @State private var copiedAntigravityLink = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var showingBugReport = false

    var body: some View {
        if let room { ScrollView { page }.frame(height: room).background(.black) } else { page }
    }

    /// Nothing when all of it fits, with space for a row or two to grow a second line.
    func room(on height: CGFloat) -> CGFloat? {
        NSHostingController(rootView: self).view.fittingSize.height + 24 > height ? height : nil
    }

    private var page: some View {
        WindowPage {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Settings").font(.figure(22))
                    Spacer()
                    Segments(options: GlanceLayout.allCases, chosen: $preferences.layout, name: \.name)
                }
                preview
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Dashboard").font(.system(size: 12, weight: .medium)).foregroundStyle(Surface.secondary)
                    Spacer()
                    Segments(options: ChartStyle.allCases, chosen: $preferences.chart, name: \.name)
                }
                HStack(spacing: 5) {
                    ForEach(Palette.allCases) { PaletteCard(palette: $0, chosen: $preferences.palette) }
                }
            }
            providersSection
            section("Behavior") {
                row("Warn me when a weekly limit will run out early", detail: "At most once a week for each limit", isOn: $preferences.sendsAlerts)
                line
                row("Move the pointer out from behind the notch", isOn: $preferences.movesPointer)
                line
                row("Open at login", isOn: $opensAtLogin)
                if let updates {
                    line
                    updateRow(updates)
                }
            }
            HStack {
                Text("Report a bug")
                Spacer()
                RowActionButton(title: "Report…", isEnabled: true) { showingBugReport = true }
            }
            .frame(height: 36)
            if let problem { Text(problem).foregroundStyle(Surface.warning) }
        }
        .onChange(of: preferences.sendsAlerts) { _, on in
            guard on else { alerts?.turnOff(); return }
            Task {
                guard let alerts, await !alerts.turnOn() else { return problem = nil }
                preferences.sendsAlerts = false
                problem = "macOS is blocking notifications. Allow them in System Settings, Notifications."
            }
        }
        .onChange(of: opensAtLogin) { _, on in
            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {
                problem = error.localizedDescription
                opensAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
        .onChange(of: model.isSigningInAntigravity) { _, signingIn in
            if !signingIn {
                copiedAntigravityLink = false
                copyResetTask?.cancel()
                copyResetTask = nil
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .sheet(isPresented: $showingBugReport) {
            BugReportSheet(report: BugReport.make(model: model, preferences: preferences))
        }
    }

    private func shows(_ source: LimitCache.Source) -> Binding<Bool> {
        Binding { model.isProviderEnabled(source) } set: { model.setProviderEnabled(source, $0) }
    }

    private var providersSection: some View {
        let found = model.foundSources
        let others = model.otherSources
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text("In the notch").font(.system(size: 12, weight: .medium)).foregroundStyle(Surface.secondary)
                Spacer()
                if model.enabledSourceCount > LimitCache.maxVisibleGauges {
                    Text("First \(LimitCache.maxVisibleGauges) show in the notch")
                        .font(.system(size: 11))
                        .foregroundStyle(Surface.secondary)
                }
            }
            .padding(.bottom, 4)

            ForEach(Array(found.enumerated()), id: \.element.id) { index, source in
                sourceRow(source, canMoveUp: index > 0, canMoveDown: index < found.count - 1, showOrder: found.count > 1)
                if index < found.count - 1 { line }
            }

            if !others.isEmpty {
                if !found.isEmpty { line.padding(.vertical, 4) }
                HStack(spacing: 8) {
                    Text("Not found")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Surface.secondary)
                    Spacer(minLength: 4)
                    HStack(spacing: 6) {
                        ForEach(others) { source in
                            RowActionButton(title: source.isBeta ? "+ \(source.name) · Beta" : "+ \(source.name)", isEnabled: true) {
                                model.setProviderEnabled(source, true)
                            }
                        }
                    }
                }
                .frame(height: 36)
            }
        }
    }

    private var preview: some View {
        Group {
            if model.visibleGauges.isEmpty {
                Text("Nothing chosen to show").foregroundStyle(.white.opacity(0.65))
            } else {
                GaugeRow(gauges: model.visibleGauges, layout: preferences.layout, isFilled: true, pointed: pointed) { pointed = $0 }
                    .frame(width: GlanceView.width(for: model.visibleGauges) - 2 * GlanceView.padding)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 156)
        .background(Surface.page, in: .rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Surface.hairline) }
    }

    private func section(_ title: String, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Surface.secondary).padding(.bottom, 4)
            rows()
        }
    }

    private var line: some View { Rectangle().fill(Surface.hairline).frame(height: 1) }

    private func row(_ title: String, detail: String? = nil, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(Surface.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(Switch())
        .frame(height: detail == nil ? 36 : 48)
    }

    private func sourceRow(_ source: LimitCache.Source, canMoveUp: Bool, canMoveDown: Bool, showOrder: Bool) -> some View {
        let on = shows(source)
        let order = showOrder ? OrderButtons(canMoveUp: canMoveUp, canMoveDown: canMoveDown) { delta in
            model.moveProvider(source.id, by: delta)
        } : nil
        var detail: String?
        var actionTitle: String?
        var actionEnabled = true
        var action: (() -> Void)?
        var secondaryTitle: String?
        var secondaryAction: (() -> Void)?

        if source.provider == .antigravity, model.isSigningInAntigravity {
            detail = "Finish in your browser"
            actionTitle = copiedAntigravityLink ? "Copied" : "Copy link"
            actionEnabled = model.antigravitySignInURL != nil
            action = copyAntigravityLink
        } else if source.provider == .gemini, model.gemini == .off {
            detail = "Asks you to sign in to Google"
        } else if let problem = model.problems[source.provider] {
            let usesBrowser = source.provider == .gemini && model.gemini == .browser
            detail = problem.settingsDetail(for: source.provider, usesBrowser: usesBrowser)
            if source.provider == .antigravity, problem.reason == .signedOut {
                actionTitle = "Sign in"
                action = { model.signInAntigravity() }
            } else if source.provider == .gemini, !usesBrowser, problem.reason == .signedOut {
                actionTitle = "Sign in"
                action = model.signInGemini
            } else if problem.reason == .badFormat {
                actionTitle = "Report"
                action = { showingBugReport = true }
            } else if problem.canRetry() {
                actionTitle = "Retry"
                action = { model.refreshLimits(only: [source.provider], force: true) }
                if problem.canReport {
                    secondaryTitle = "Report"
                    secondaryAction = { showingBugReport = true }
                }
            }
        } else if source.provider == .gemini {
            switch model.gemini {
            case .off: detail = "Asks you to sign in to Google"
            case .signedOut:
                detail = "Signed out"
                actionTitle = "Sign in"
                action = model.signInGemini
            case let .signedIn(email): detail = email
            case .browser: detail = "Uses your browser's Google login"
            }
        }
        return SwitchRow(
            title: source.name, isBeta: source.isBeta, detail: detail,
            actionTitle: actionTitle, actionEnabled: actionEnabled, action: action,
            secondaryTitle: secondaryTitle, secondaryAction: secondaryAction,
            order: order, isOn: on)
    }

    private func updateRow(_ updates: Updates) -> some View {
        var detail = "Version \(updates.version)", action = "Check now", next: String?
        switch updates.state {
        case .idle: break
        case .checking: detail = "Checking…"
        case .current: detail = "Version \(updates.version) is the latest"
        case let .failed(why): detail = why
        case let .available(version): (detail, action, next) = ("Version \(version) is out", "Update", version)
        case let .downloading(version): detail = "Downloading version \(version)…"
        case let .ready(version): detail = "Version \(version) installs when you close this"
        }
        return SwitchRow(
            title: "Update automatically", detail: detail, actionTitle: action, actionEnabled: !updates.isBusy,
            action: { if let next { updates.install(next) } else { updates.checkNow() } },
            isOn: Binding { updates.isAutomatic } set: { updates.isAutomatic = $0 })
    }

    private func copyAntigravityLink() {
        guard let url = model.antigravitySignInURL else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url.absoluteString, forType: .string)
        // Mark transient so clipboard history managers don't archive the one-time sign-in URL.
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        copiedAntigravityLink = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedAntigravityLink = false
        }
    }
}

/// The page that fills a window of its own. It hides what's in it from the type
/// system: a whole page's type is hundreds of bytes long, and the app would hold it once for every modifier.
struct WindowPage: View {
    private let width: CGFloat
    private let bottom: CGFloat
    private let content: AnyView

    init(width: CGFloat = 560, spacing: CGFloat = 20, bottom: CGFloat = 24, @ViewBuilder content: () -> some View) {
        self.width = width
        self.bottom = bottom
        self.content = AnyView(VStack(alignment: .leading, spacing: spacing, content: content))
    }

    var body: some View {
        content
            .font(.system(size: 13))
            .foregroundStyle(Surface.primary)
            .padding(EdgeInsets(top: 12, leading: 32, bottom: bottom, trailing: 32))
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .background { Color.black.ignoresSafeArea() }
            .movesWindow()
    }
}

/// A switch with room for what it's about, a button or two, and its place among the others.
private struct SwitchRow: View {
    var title: String
    var isBeta = false
    var detail: String?
    var actionTitle: String?
    var actionEnabled = true
    var action: (() -> Void)?
    var secondaryTitle: String?
    var secondaryAction: (() -> Void)?
    var order: OrderButtons?
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 10) {
            Button { isOn.toggle() } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(title)
                        if isBeta {
                            Text("Beta")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Surface.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Surface.raised, in: .rect(cornerRadius: 4))
                                .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(Surface.hairline) }
                        }
                    }
                    if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(Surface.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if secondaryTitle != nil || actionTitle != nil {
                HStack(spacing: 6) {
                    if let secondaryTitle, let secondaryAction { RowActionButton(title: secondaryTitle, isEnabled: true, action: secondaryAction) }
                    if let actionTitle, let action { RowActionButton(title: actionTitle, isEnabled: actionEnabled, action: action) }
                }
            }
            order
            Toggle(isOn: $isOn) { EmptyView() }
                .toggleStyle(Switch())
                .accessibilityLabel(title)
        }
        .frame(height: detail == nil ? 36 : 48)
    }
}

/// Quiet up/down buttons to put providers in order without drag-and-drop chrome.
private struct OrderButtons: View {
    var canMoveUp: Bool
    var canMoveDown: Bool
    var move: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            arrow("chevron.up", enabled: canMoveUp, label: "Move up") { move(-1) }
            arrow("chevron.down", enabled: canMoveDown, label: "Move down") { move(1) }
        }
    }

    private func arrow(_ symbol: String, enabled: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(enabled ? Surface.secondary : Surface.secondary.opacity(0.25))
                .frame(width: 20, height: 22)
                .contentShape(.rect)
        }
        .buttonStyle(HoverButton())
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

/// A small quiet button that sits inside a settings row alongside its switch.
struct RowActionButton: View {
    var title: String
    var isEnabled: Bool
    var action: () -> Void
    @State private var isPointed = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isEnabled ? (isPointed ? Surface.primary : Surface.secondary) : Surface.secondary.opacity(0.5))
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(isPointed && isEnabled ? Surface.chosen : Surface.raised, in: .rect(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Surface.hairline) }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { isPointed = $0 }
        .animation(.easeOut(duration: 0.12), value: isPointed)
    }
}

/// A small switch, white when it's on so it doesn't look like a model's colour.
struct Switch: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 12) {
                configuration.label
                Capsule()
                    .fill(configuration.isOn ? .white : Surface.chosen)
                    .frame(width: 34, height: 20)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill(configuration.isOn ? .black : Surface.secondary).padding(3)
                    }
                    .animation(reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.16), value: configuration.isOn)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// A palette as one stacked bar, the way the dashboard uses it.
private struct PaletteCard: View {
    var palette: Palette
    @Binding var chosen: Palette
    @State private var isPointed = false

    var body: some View {
        let isChosen = palette == chosen
        Button { chosen = palette } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 1) {
                    ForEach(ModelFamily.allCases.filter { $0 != .other }) { Tile().fill(palette.color($0)) }
                }
                .frame(height: 14)
                Text(palette.name).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.9).foregroundStyle(isChosen ? Surface.primary : Surface.secondary)
            }
            .padding(7)
            .background(Surface.raised.opacity(isChosen || isPointed ? 1 : 0), in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(isChosen ? Surface.secondary : Surface.hairline, lineWidth: isChosen ? 1.5 : 1) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isPointed = $0 }
        .animation(.easeOut(duration: 0.12), value: isPointed)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

extension View {
    /// Hold and drag anywhere that isn't a control to move the window.
    @ViewBuilder func movesWindow() -> some View {
        if #available(macOS 15, *) { gesture(WindowDragGesture()) } else { self }
    }
}
