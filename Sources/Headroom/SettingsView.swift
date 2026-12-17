import AppKit
import ServiceManagement
import SwiftUI
import UsageCore

/// One short page, built from the dashboard's parts.
struct SettingsView: View {
    var model: UsageModel
    var alerts: Alerts?
    var updates: Updates?
    /// The window's. The page scrolls under its title then; without one it's all there.
    var height: CGFloat?
    @Bindable private var preferences = Preferences.shared
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var problem: String?
    @State private var drag: Reorder?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copiedAntigravityLink = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var showingBugReport = false
    @State private var screens: [ScreenDescriptor] = DisplaySelection.live().map(\.descriptor)
    /// The gauge being renamed, and its new name.
    @State private var renaming: LimitCache.Source?
    @State private var newName = ""

    var body: some View {
        if let height {
            VStack(alignment: .leading, spacing: 0) {
                title.padding(EdgeInsets(top: 12, leading: 32, bottom: 14, trailing: 32))
                line
                ScrollView { page }
            }
            .frame(height: height)
            .background { Color.black.ignoresSafeArea() }
            .movesWindow()
        } else {
            page
        }
    }

    private var title: some View {
        Text("Settings").font(.figure(22)).foregroundStyle(Surface.primary).accessibilityAddTraits(.isHeader)
    }

    private var page: some View {
        WindowPage {
            if height == nil { title }
            VStack(alignment: .leading, spacing: 10) {
                LookCards(model: model, isCompact: true)
                HStack(spacing: 5) {
                    ForEach(Palette.allCases) { PaletteCard(palette: $0, chosen: $preferences.palette) }
                }
            }
            providersSection
            section("Behavior") {
                row("Notify me about limits", detail: "When a weekly or monthly limit will run out early, and when a used-up limit is back", isOn: $preferences.sendsAlerts)
                if screens.count > 1 || !preferences.display.isEmpty {
                    line
                    displayRow
                }
                line
                row("Move the pointer out from behind the notch", isOn: $preferences.movesPointer)
                line
                row("Open at login", isOn: $opensAtLogin)
                if let updates {
                    line
                    updateRow(updates)
                }
                line
                HStack {
                    Text("Report a bug")
                    Spacer()
                    RowActionButton(title: "Report…", isEnabled: true) { showingBugReport = true }
                }
                .frame(height: 36)
            }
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
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            screens = DisplaySelection.live().map(\.descriptor)
        }
        .sheet(isPresented: $showingBugReport) {
            BugReportSheet(report: BugReport.make(model: model, preferences: preferences))
        }
        .alert("Rename \(renaming?.name ?? "")", isPresented: Binding { renaming != nil } set: { if !$0 { renaming = nil } }) {
            TextField("Name", text: $newName)
            Button("Rename") { if let renaming { model.rename(renaming.id, to: newName) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Leave it empty for the usual name.")
        }
    }

    private func shows(_ source: LimitCache.Source) -> Binding<Bool> {
        Binding { model.isProviderEnabled(source) } set: { model.setProviderEnabled(source, $0) }
    }

    private var providersSection: some View {
        let found = model.foundSources, others = model.otherSources
        let rows = found.map { sourceRow($0, in: found) }
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text("In the notch").font(.system(size: 12, weight: .medium))
                Spacer()
                Text((model.enabledSourceCount > LimitCache.maxDials ? "The first \(LimitCache.maxDials) show. " : "")
                    + (found.count > 1 ? "Drag to reorder, or hold ⌘ and drag in the notch" : ""))
                    .font(.system(size: 11))
            }
            .foregroundStyle(Surface.secondary)
            .padding(.bottom, 4)

            ForEach(Array(zip(found, rows)), id: \.0.id) { source, row in
                VStack(spacing: 2) {
                    row
                    line.opacity(drag?.isLast(source.id) ?? (source.id == found.last?.id) ? 0 : 1)
                }
                .reorders(source.id, .vertical) { drag }
            }

            // Only once an app has a second login (ADR 0020).
            if model.hasAnyAccounts {
                line
                row("Group accounts", detail: "One dial per app, with all its logins together", isOn: $preferences.groupsAccounts)
            }

            // Another login in a folder of its own (ADR 0020).
            let addable = found.filter { $0.account == nil && Account.supports($0.provider) }
            if !addable.isEmpty {
                line
                HStack(alignment: .top, spacing: 8) {
                    Text("Another login")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Surface.secondary)
                        .fixedSize()
                        .padding(.top, 7)
                    FlowLayout(spacing: 6, alignment: .trailing) {
                        ForEach(addable) { source in
                            RowActionButton(title: "+ \(source.provider.displayName)", isEnabled: true) { addLogin(source.provider) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.vertical, 5)
            }

            if !others.isEmpty {
                if !found.isEmpty { line.padding(.bottom, 4) }
                HStack(alignment: .top, spacing: 8) {
                    Text("Not found")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Surface.secondary)
                        .fixedSize()
                        .padding(.top, 7)
                    FlowLayout(spacing: 6, alignment: .trailing) {
                        ForEach(others) { source in
                            RowActionButton(title: source.isBeta ? "+ \(source.name) · Beta" : "+ \(source.name)", isEnabled: true) {
                                model.setProviderEnabled(source, true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.vertical, 5)
            }
        }
    }

    private var displayRow: some View {
        let options = DisplaySelection.menuOptions(preference: preferences.display, screens: screens)
        return HStack {
            Text("Display")
            Spacer()
            Picker("", selection: $preferences.display) {
                ForEach(options) { option in
                    Text(option.name).tag(option.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
        }
        .frame(height: 36)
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

    private func sourceRow(_ source: LimitCache.Source, in found: [LimitCache.Source]) -> SwitchRow {
        let on = shows(source)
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
        } else if let problem = model.problem(source) {
            let usesBrowser = source.provider == .gemini && model.gemini == .browser
            let hasSignIn = model.signInCommand(source) != nil
            detail = problem.settingsDetail(for: source.provider, usesBrowser: usesBrowser, hasSignIn: hasSignIn)
            if source.provider == .antigravity, problem.reason == .signedOut {
                actionTitle = "Sign in"
                action = { model.signInAntigravity() }
            } else if source.provider == .gemini, !usesBrowser, problem.reason == .signedOut {
                actionTitle = "Sign in"
                action = model.signInGemini
            } else if problem.reason == .needsConsent {
                actionTitle = "Allow"
                action = { model.allowCursorKeychain() }
            } else if hasSignIn {
                actionTitle = "Sign in"
                action = { model.signInWithTerminal(source) }
                // For someone who has signed in already, in a terminal of their own.
                secondaryTitle = "Retry"
                secondaryAction = { model.retry(source) }
            } else if problem.reason == .badFormat {
                actionTitle = "Report"
                action = { showingBugReport = true }
            } else if problem.canRetry() {
                actionTitle = "Retry"
                action = { model.retry(source) }
                if problem.reason == .outage, let page = ServiceStatus.page(for: source.provider) {
                    secondaryTitle = "Status"
                    secondaryAction = { NSWorkspace.shared.open(page) }
                } else if problem.canReport {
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
        } else if let account = source.account {
            detail = (account.folder as NSString).abbreviatingWithTildeInPath
        }
        return SwitchRow(
            title: source.name, isBeta: source.isBeta, detail: detail,
            actionTitle: actionTitle, actionEnabled: actionEnabled, action: action,
            secondaryTitle: secondaryTitle, secondaryAction: secondaryAction,
            reorder: found.count > 1 ? { drag(source, $0) } : nil, moves: moves(source, in: found),
            menu: model.hasAccounts(source.provider) ? accountMenu(source) : [], isOn: on)
    }

    /// Rename and remove: only once an app has a second login (ADR 0020).
    private func accountMenu(_ source: LimitCache.Source) -> [SwitchRow.Move] {
        var items = [SwitchRow.Move(name: "Rename…") { newName = source.name; renaming = source }]
        if source.account != nil { items.append(SwitchRow.Move(name: "Remove") { model.removeAccount(source.id) }) }
        return items
    }

    /// Asks for the folder another login keeps its files in.
    private func addLogin(_ provider: ProviderID) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.showsHiddenFiles = true
        panel.directoryURL = Paths.home
        panel.prompt = "Add"
        panel.message = "Choose the folder \(Account.folderVariables[provider] ?? "") points to for that login, or make a new one."
        panel.begin { response in
            guard response == .OK, let folder = panel.url else { return }
            problem = model.addAccount(provider, folder: folder)
        }
    }

    /// Picks up a row, moves it, and puts it down where it is once there's no distance.
    private func drag(_ source: LimitCache.Source, _ distance: CGFloat?) {
        if let distance {
            if drag == nil {
                let found = model.foundSources
                guard let from = found.firstIndex(where: { $0.id == source.id }) else { return }
                // Below each row: a space, a line and another space.
                drag = Reorder(found.map(\.id), lengths: found.map { sourceRow($0, in: found).height + 5 }, from: from)
            }
            drag?.move(by: distance)
        } else if let dropped = drag {
            func settle() {
                drag = nil
                model.moveProvider(source.id, to: dropped.ids[dropped.target])
            }
            if reduceMotion { return settle() }
            withAnimation(.reorder) { drag?.move(by: dropped.rest) } completion: { settle() }
        }
    }

    /// For VoiceOver, which can't drag.
    private func moves(_ source: LimitCache.Source, in found: [LimitCache.Source]) -> [SwitchRow.Move] {
        guard let index = found.firstIndex(where: { $0.id == source.id }) else { return [] }
        return [("Move up", index - 1), ("Move down", index + 1)].filter { found.indices.contains($0.1) }.map { name, to in
            SwitchRow.Move(name: name) { model.moveProvider(source.id, to: found[to].id) }
        }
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

/// A switch with room for what it's about, a button or two, and a grip when it has a place among others.
private struct SwitchRow: View {
    struct Move: Identifiable {
        var name: String
        var run: () -> Void
        var id: String { name }
    }

    var title: String
    var isBeta = false
    var detail: String?
    var actionTitle: String?
    var actionEnabled = true
    var action: (() -> Void)?
    var secondaryTitle: String?
    var secondaryAction: (() -> Void)?
    var reorder: ((CGFloat?) -> Void)?
    var moves: [Move] = []
    /// A "⋯" button's menu.
    var menu: [Move] = []
    @Binding var isOn: Bool

    var height: CGFloat { detail == nil ? 36 : 48 }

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
                // The whole height of the row, or what's above and below the name would move the window.
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .overlay { if let reorder { DragArea(click: { isOn.toggle() }, drag: reorder) } }
            if secondaryTitle != nil || actionTitle != nil {
                HStack(spacing: 6) {
                    if let secondaryTitle, let secondaryAction { RowActionButton(title: secondaryTitle, isEnabled: true, action: secondaryAction) }
                    if let actionTitle, let action { RowActionButton(title: actionTitle, isEnabled: actionEnabled, action: action) }
                }
            }
            if !menu.isEmpty {
                Menu {
                    ForEach(menu) { Button($0.name, action: $0.run) }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12, weight: .medium)).foregroundStyle(Surface.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .frame(width: 24)
                .accessibilityLabel("\(title) options")
            }
            if let reorder {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Surface.secondary)
                    .frame(width: 28)
                    .frame(maxHeight: .infinity)
                    .overlay { DragArea(drag: reorder) }
                    .accessibilityHidden(true)
            }
            Toggle(isOn: $isOn) { EmptyView() }
                .toggleStyle(Switch())
                .accessibilityLabel(title)
                .accessibilityActions { ForEach(moves) { Button($0.name, action: $0.run) } }
        }
        .frame(height: height)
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
                Text(palette.name).font(.system(size: 10, weight: .medium)).lineLimit(1).fixedSize().foregroundStyle(isChosen ? Surface.primary : Surface.secondary)
            }
            // The name's line leaves room below for letters that hang down. Without that it's ten all around.
            .padding(EdgeInsets(top: 10, leading: 10, bottom: 7, trailing: 10))
            .background(Surface.raised.opacity(isChosen ? 1 : 0), in: .rect(cornerRadius: 10))
            .outlined(10, isChosen: isChosen, isPointed: isPointed)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .pointed($isPointed)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

extension View {
    /// Hold and drag anywhere that isn't a control to move the window.
    @ViewBuilder func movesWindow() -> some View {
        if #available(macOS 15, *) { gesture(WindowDragGesture()) } else { self }
    }
}

/// Wraps action pills onto additional compact rows when horizontal space runs out.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var alignment: HorizontalAlignment = .leading

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(in maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var result: [Row] = []
        var current = Row()
        for (i, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let needed = current.items.isEmpty ? size.width : current.width + spacing + size.width
            if !current.items.isEmpty && needed > maxWidth {
                result.append(current)
                current = Row()
            }
            if !current.items.isEmpty { current.width += spacing }
            current.items.append((i, size))
            current.width += size.width
            current.height = max(current.height, size.height)
        }
        if !current.items.isEmpty { result.append(current) }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let built = rows(in: maxWidth, subviews: subviews)
        let width = built.map(\.width).max() ?? 0
        let height = built.reduce(0) { $0 + $1.height } + CGFloat(max(built.count - 1, 0)) * spacing
        return CGSize(width: maxWidth.isFinite && maxWidth > 0 ? min(width, maxWidth) : width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let built = rows(in: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in built {
            var x: CGFloat = switch alignment {
            case .trailing: bounds.maxX - row.width
            case .center: bounds.minX + (bounds.width - row.width) / 2
            default: bounds.minX
            }
            for item in row.items {
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2),
                    proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += row.height + spacing
        }
    }
}
