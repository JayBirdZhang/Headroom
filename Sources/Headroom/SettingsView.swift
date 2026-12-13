import AppKit
import ServiceManagement
import SwiftUI

/// One short page, built from the dashboard's parts. The glance at the top is the real one, so every
/// choice about its looks shows at once.
struct SettingsView: View {
    var model: UsageModel
    var alerts: Alerts?
    var updates: Updates?
    @Bindable private var preferences = Preferences.shared
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var problem: String?
    @State private var pointed: Gauge.ID?
    @State private var copiedAntigravityLink = false
    @State private var copyResetTask: Task<Void, Never>?

    private static let width: CGFloat = 560

    var body: some View {
        // Just short enough for the smallest MacBook screen.
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Settings").font(.figure(22))
                    Spacer()
                    Segments(options: GlanceLayout.allCases, chosen: $preferences.layout, name: \.name)
                }
                preview
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Dashboard").font(.system(size: 12, weight: .medium)).foregroundStyle(Surface.secondary)
                    Spacer()
                    Segments(options: ChartStyle.allCases, chosen: $preferences.chart, name: \.name)
                }
                LazyVGrid(columns: Array(repeating: GridItem(spacing: 8), count: 3), spacing: 8) {
                    ForEach(Palette.allCases) { PaletteCard(palette: $0, chosen: $preferences.palette) }
                }
            }
            section("In the notch") {
                ForEach(LimitCache.sources) { source in
                    sourceRow(source)
                    if source.id != LimitCache.sources.last?.id { line }
                }
            }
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
            if let problem { Text(problem).foregroundStyle(Surface.warning) }
        }
        .font(.system(size: 13))
        .foregroundStyle(Surface.primary)
        .padding(EdgeInsets(top: 12, leading: 32, bottom: 24, trailing: 32))
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background { Color.black.ignoresSafeArea() }
        .movesWindow()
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
    }

    private func shows(_ source: LimitCache.Source) -> Binding<Bool> {
        if source.provider == .gemini {
            return Binding { model.gemini != .off } set: { on in if on { model.signInGemini() } else { model.turnOffGemini() } }
        }
        return Binding { !preferences.hiddenGauges.contains(source.id) } set: { on in
            if on { preferences.hiddenGauges.remove(source.id) } else { preferences.hiddenGauges.insert(source.id) }
        }
    }

    private var preview: some View {
        Group {
            if model.visibleGauges.isEmpty {
                Text("Nothing chosen to show").foregroundStyle(.white.opacity(0.65))
            } else {
                GaugeRow(gauges: model.visibleGauges, layout: preferences.layout, isFilled: true, pointed: pointed) { pointed = $0 }
                    .frame(width: GlanceView.width - 2 * GlanceView.padding)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 172)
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

    @ViewBuilder
    private func sourceRow(_ source: LimitCache.Source) -> some View {
        if source.provider == .antigravity {
            if model.isSigningInAntigravity {
                actionRow(
                    source.name, detail: "Finish in your browser",
                    actionTitle: copiedAntigravityLink ? "Copied" : "Copy link",
                    actionEnabled: model.antigravitySignInURL != nil,
                    isOn: shows(source), action: copyAntigravityLink)
            } else if model.antigravityNeedsSignIn {
                actionRow(
                    source.name, detail: "Signed out",
                    actionTitle: "Sign in", actionEnabled: true,
                    isOn: shows(source)) { model.signInAntigravity() }
            } else {
                row(source.name, isOn: shows(source))
            }
        } else if source.provider == .gemini {
            switch model.gemini {
            case .off: row(source.name, detail: "Asks you to sign in to Google", isOn: shows(source))
            case .signedOut: actionRow(source.name, detail: "Signed out", actionTitle: "Sign in", actionEnabled: true, isOn: shows(source), action: model.signInGemini)
            case let .signedIn(email): row(source.name, detail: email, isOn: shows(source))
            case .browser: row(source.name, detail: "Uses your browser's Google login", isOn: shows(source))
            }
        } else {
            row(source.name, isOn: shows(source))
        }
    }

    private func actionRow(
        _ title: String, detail: String, actionTitle: String, actionEnabled: Bool,
        isOn: Binding<Bool>, action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Button { isOn.wrappedValue.toggle() } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(detail).font(.system(size: 11)).foregroundStyle(Surface.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            RowActionButton(title: actionTitle, isEnabled: actionEnabled, action: action)
            Toggle(isOn: isOn) { EmptyView() }
                .toggleStyle(Switch())
                .accessibilityLabel(title)
        }
        .frame(height: 48)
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
        return actionRow(
            "Update automatically", detail: detail, actionTitle: action, actionEnabled: !updates.isBusy,
            isOn: Binding { updates.isAutomatic } set: { updates.isAutomatic = $0 }
        ) { if let next { updates.install(next) } else { updates.checkNow() } }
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

/// A small quiet button that sits inside a settings row alongside its switch.
private struct RowActionButton: View {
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
private struct Switch: ToggleStyle {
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
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 1.5) {
                    ForEach(ModelFamily.allCases.filter { $0 != .other }) { Tile().fill(palette.color($0)) }
                }
                .frame(height: 16)
                Text(palette.name).font(.system(size: 12, weight: .medium)).foregroundStyle(isChosen ? Surface.primary : Surface.secondary)
            }
            .padding(12)
            .background(Surface.raised.opacity(isChosen || isPointed ? 1 : 0), in: .rect(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(isChosen ? Surface.secondary : Surface.hairline, lineWidth: isChosen ? 1.5 : 1) }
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
