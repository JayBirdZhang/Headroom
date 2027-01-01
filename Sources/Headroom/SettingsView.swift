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
    @Environment(\.undoManager) private var undoManager
    @State private var copiedAntigravityLink = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var showingBugReport = false
    @State private var screens: [ScreenDescriptor] = DisplaySelection.live().map(\.descriptor)
    /// The gauge being renamed, and its new name.
    @State private var renaming: String?
    @State private var newName = ""
    /// The gauge whose row is asking whether to remove it.
    @State var removing: String?
    /// Whether the accounts to add are showing.
    @State var isAdding = false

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
            .frame(maxWidth: .infinity, alignment: .leading)
            // Where the dot on the Settings button leads. The link by the version number is below the fold.
            .overlay(alignment: .trailing) {
                if let updates, updates.hasNews { RowActionButton(title: "What's new", isEnabled: true, hasDot: true) { showNews(updates) } }
            }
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
                    RowActionButton(title: "Report", isEnabled: true) { showingBugReport = true }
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
        .onDisappear { finishRenaming() }
    }

    private func shows(_ source: LimitCache.Source) -> Binding<Bool> {
        Binding { model.isProviderEnabled(source) } set: { model.setProviderEnabled(source, $0) }
    }

    private var providersSection: some View {
        let found = model.foundSources, others = model.sourcesToAdd
        let rows = found.map { sourceRow($0, in: found) }
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text("In the notch").font(.system(size: 12, weight: .medium))
                Spacer()
                Text((model.enabledSourceCount > LimitCache.maxDials ? "The first \(LimitCache.maxDials) show. " : "")
                    + (model.canUndoRemove ? "⌘Z to undo" : found.count > 1 ? "Drag to reorder, double-click to rename" : found.isEmpty ? "" : "Double-click to rename"))
                    .font(.system(size: 11))
            }
            .foregroundStyle(Surface.secondary)
            .padding(.bottom, 4)

            ForEach(Array(zip(found, rows)), id: \.0.id) { source, row in
                VStack(spacing: 2) {
                    RemovableRow(row: row, source: source, progress: removing == source.id ? 1 : 0, cancel: { ask(nil) }) {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { removing = nil }
                        Self.remove(source, from: model, undo: undoManager, animation: reduceMotion ? nil : .easeOut(duration: 0.2))
                    }
                    line.opacity(drag?.isLast(source.id) ?? (source.id == found.last?.id) ? 0 : 1)
                }
                .reorders(source.id, .vertical) { drag }
            }

            // Only once an app has a second login (ADR 0020).
            if model.hasAnyAccounts {
                line
                row("Group accounts", detail: "One dial per app, with all its logins together", isOn: $preferences.groupsAccounts)
            }

            // Closed until it's wanted, as most people never need it: apps that weren't found, and another login (ADR 0020).
            let addable = found.filter { $0.account == nil && Account.supports($0.provider) }
            if !addable.isEmpty || !others.isEmpty {
                if !found.isEmpty { line }
                AddRow(choices: choices(addable, others), progress: isAdding ? 1 : 0) { showAdding(!isAdding) }
            }
        }
    }

    /// Opens at an even pace, as each button eases on its own. Run backwards those would stop dead, so closing slows down at the end.
    private func showAdding(_ shows: Bool) {
        withAnimation(reduceMotion ? nil : shows ? .linear(duration: 0.3) : .timingCurve(0.5, 1, 0.89, 1, duration: 0.3)) { isAdding = shows }
    }

    private func choices(_ addable: [LimitCache.Source], _ others: [LimitCache.Source]) -> [AddRow.Choice] {
        addable.map { source in
            AddRow.Choice(provider: source.provider, name: source.provider.displayName, label: "Add another \(source.provider.displayName) login") {
                showAdding(false)
                if source.provider == .gemini { model.signInGemini(nil) { problem = $0 } } else { addLogin(source.provider) }
            }
        } + others.map { source in
            AddRow.Choice(provider: source.provider, name: source.name, label: "Add \(source.name)") { showAdding(false); model.setProviderEnabled(source, true) }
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
        } else if source.provider == .gemini, source.account == nil, model.gemini == .off {
            detail = "Asks you to sign in to Google"
        } else if let problem = model.problem(source) {
            let usesBrowser = source.provider == .gemini && source.account == nil && model.gemini == .browser
            let hasSignIn = model.signInCommand(source) != nil
            detail = problem.settingsDetail(for: source.provider, usesBrowser: usesBrowser, hasSignIn: hasSignIn)
            if source.provider == .antigravity, problem.reason == .signedOut {
                actionTitle = "Sign in"
                action = { model.signInAntigravity() }
            } else if source.provider == .gemini, !usesBrowser, problem.reason == .signedOut {
                actionTitle = "Sign in"
                action = source.account == nil ? { model.signInGemini() } : { model.signInGemini(source.account) { self.problem = $0 } }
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
        } else if source.provider == .gemini, source.account == nil {
            switch model.gemini {
            case .off: detail = "Asks you to sign in to Google"
            case .signedOut:
                detail = "Signed out"
                actionTitle = "Sign in"
                action = model.signInGemini
            case let .signedIn(email): detail = email
            case .browser: detail = "Uses your browser's Google login"
            }
        } else if source.provider == .gemini {
            detail = model.email(source)
        } else if let account = source.account {
            detail = (account.folder as NSString).abbreviatingWithTildeInPath
        }
        return SwitchRow(
            title: source.name, logo: source.provider, isBeta: source.isBeta, detail: detail,
            actionTitle: actionTitle, actionEnabled: actionEnabled, action: action,
            secondaryTitle: secondaryTitle, secondaryAction: secondaryAction,
            reorder: found.count > 1 ? { drag(source, $0) } : nil, moves: moves(source, in: found),
            renaming: renaming == source.id ? $newName : nil, usualName: model.defaultName(source),
            rename: { startRenaming(source) }, finishRenaming: { finishRenaming(saves: $0) },
            remove: { ask(source.id) }, isOn: on)
    }

    /// Takes a row out, so that ⌘Z brings it back and ⇧⌘Z takes it out again.
    static func remove(_ source: LimitCache.Source, from model: UsageModel, undo: UndoManager?, animation: Animation? = nil) {
        withAnimation(animation) { model.remove(source) }
        undo?.registerUndo(withTarget: model) { model in
            guard withAnimation(animation, { model.undoRemove() }) else { return }
            // Registered while undoing, so it's the redo.
            undo?.registerUndo(withTarget: model) { model in
                guard model.foundSources.contains(where: { $0.id == source.id }) else { return }
                remove(source, from: model, undo: undo, animation: animation)
            }
        }
    }

    private func startRenaming(_ source: LimitCache.Source) {
        finishRenaming()
        removing = nil
        (newName, renaming) = (source.name, source.id)
    }

    /// Saves a name that changed. An empty one goes back to the usual name.
    private func finishRenaming(saves: Bool = true) {
        guard let id = renaming else { return }
        renaming = nil
        if saves, let source = model.orderedSources.first(where: { $0.id == id }), source.name != newName { model.rename(id, to: newName) }
    }

    /// Turns a row into the question whether to remove it, and back.
    private func ask(_ id: String?) {
        finishRenaming()
        withAnimation(reduceMotion ? nil : .timingCurve(0.35, 0.5, 0.3, 1, duration: 0.34)) { removing = id }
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
                finishRenaming()
                removing = nil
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
    private func moves(_ source: LimitCache.Source, in found: [LimitCache.Source]) -> [RowAction] {
        guard let index = found.firstIndex(where: { $0.id == source.id }) else { return [] }
        return [("Move up", index - 1), ("Move down", index + 1)].filter { found.indices.contains($0.1) }.map { name, to in
            RowAction(name: name) { model.moveProvider(source.id, to: found[to].id) }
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
        // Only beside the version you have. The other lines are about the next one.
        let isAboutThisOne = switch updates.state { case .idle, .current: true; default: false }
        return SwitchRow(
            title: "Update automatically", detail: detail, link: isAboutThisOne ? RowAction(name: "What's new") { showNews(updates) } : nil,
            actionTitle: action, actionEnabled: !updates.isBusy,
            action: { if let next { updates.install(next) } else { updates.checkNow() } },
            isOn: Binding { updates.isAutomatic } set: { updates.isAutomatic = $0 })
    }

    private func showNews(_ updates: Updates) {
        updates.sawNews()
        if let page = URL(string: "\(BugReport.repository)/releases/tag/v\(updates.version)") { NSWorkspace.shared.open(page) }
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

/// A switch with room for what it's about, a button or two, and a way to take it out. It's dragged by its name when it has a place among others.
private struct SwitchRow: View {
    var title: String
    var logo: ProviderID?
    var isBeta = false
    var detail: String?
    /// A few words to click, after the detail.
    var link: RowAction?
    var actionTitle: String?
    var actionEnabled = true
    var action: (() -> Void)?
    var secondaryTitle: String?
    var secondaryAction: (() -> Void)?
    var reorder: ((CGFloat?) -> Void)?
    var moves: [RowAction] = []
    /// The name being typed, while it's renamed.
    var renaming: Binding<String>?
    var usualName = ""
    var rename: (() -> Void)?
    /// Whether to keep what was typed.
    var finishRenaming: (Bool) -> Void = { _ in }
    var remove: (() -> Void)?
    @Binding var isOn: Bool

    var height: CGFloat { detail == nil ? 36 : 48 }

    private var menu: [RowAction] {
        [rename.map { RowAction(name: "Rename", run: $0) }, remove.map { RowAction(name: "Remove", run: $0) }].compactMap { $0 }
    }

    var body: some View {
        HStack(spacing: 10) {
            if let rename {
                // Only the switch switches it: here a click may be the first of two, or the start of a drag.
                about.overlay { if renaming == nil { DragArea(doubleClick: rename, menu: menu, drag: reorder) } }
            } else {
                Button { isOn.toggle() } label: { about }.buttonStyle(.plain)
                    // On top, as a button can't hold another one.
                    .overlay(alignment: .leading) { if let link { linkLine(link) } }
            }
            if secondaryTitle != nil || actionTitle != nil {
                HStack(spacing: 6) {
                    if let secondaryTitle, let secondaryAction { RowActionButton(title: secondaryTitle, isEnabled: true, action: secondaryAction) }
                    if let actionTitle, let action { RowActionButton(title: actionTitle, isEnabled: actionEnabled, action: action) }
                }
            }
            if let remove { RemoveButton(title: title, action: remove) }
            Toggle(isOn: $isOn) { EmptyView() }
                .toggleStyle(Switch())
                .accessibilityLabel(title)
                .accessibilityActions { ForEach(moves + menu) { Button($0.name, action: $0.run) } }
        }
        .frame(height: height)
        .contentShape(.rect)
        .contextMenu { ForEach(menu) { Button($0.name, action: $0.run) } }
    }

    /// The same two lines as `about`, with only the link showing.
    private func linkLine(_ link: RowAction) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).hidden()
            HStack(spacing: 0) {
                Text("\(detail ?? "") · ").font(.system(size: 11)).hidden()
                TextLink(title: link.name, action: link.run)
            }
        }
    }

    private var about: some View {
        HStack(spacing: 10) {
            // Drawn by `RemovableRow`, so it stays while the rest changes.
            if logo != nil { Color.clear.frame(width: 16, height: 16) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let renaming {
                        NameField(name: renaming, usual: usualName, finish: finishRenaming)
                    } else {
                        Text(title).lineLimit(1)
                    }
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
                if let detail { Text(link == nil ? detail : "\(detail) · ").font(.system(size: 11)).foregroundStyle(Surface.secondary) }
            }
        }
        // The whole height of the row, or what's above and below the name would move the window.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(.rect)
    }
}

/// A row's name while it's typed, where the name was. Return or a click elsewhere keeps it, Escape doesn't.
private struct NameField: View {
    @Binding var name: String
    var usual: String
    var finish: (Bool) -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        // As wide as what's in it, with room for the cursor after the last letter.
        Text(name.isEmpty ? usual : name).lineLimit(1).hidden()
            .overlay(alignment: .leading) {
                TextField("Name", text: $name, prompt: Text(usual).foregroundStyle(Surface.secondary))
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .focused($isFocused)
                    .padding(.trailing, -3)
            }
            // Around the letters, which stay where they were.
            .background { RoundedRectangle(cornerRadius: 4).fill(Surface.raised).strokeBorder(Surface.hairline).padding(.horizontal, -4).padding(.vertical, -1) }
            .background { ClickOutside { finish(true) }.padding(.horizontal, -4).padding(.vertical, -1) }
            .onSubmit { finish(true) }
            .onExitCommand { finish(false) }
            .onAppear { isFocused = true }
            .onChange(of: isFocused) { _, isFocused in if !isFocused { finish(true) } }
    }
}

/// A row that can turn into the question whether to remove it, and back.
private struct RemovableRow: View, Animatable {
    var row: SwitchRow
    var source: LimitCache.Source
    /// From the row to the question, 0 to 1.
    var progress: Double
    var cancel: () -> Void
    var remove: () -> Void

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        ZStack(alignment: .leading) {
            if progress < 1 { row.opacity(max(0, 1 - progress * 2)).transition(.identity) }
            if progress > 0 {
                RemovalRow(source: source, progress: progress, cancel: cancel, remove: remove)
                    .transition(.identity)
            }
            ProviderLogo(provider: source.provider, size: 16).allowsHitTesting(false)
        }
        .frame(height: row.height + (RemovalRow.height - row.height) * progress)
    }
}

/// A row while it asks whether to remove its login. Escape is no.
struct RemovalRow: View {
    static let height: CGFloat = 48
    var source: LimitCache.Source
    /// From 0, with its buttons in the trash button, to 1.
    var progress = 1.0
    var cancel: () -> Void
    var remove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Color.clear.frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text("Remove \(source.name)?").lineLimit(1)
                Text(Self.outcome(source)).font(.system(size: 11)).foregroundStyle(Surface.secondary)
            }
            // Once the name is gone, so the two are never read through each other.
            .opacity(max(0, progress * 2 - 1))
            Spacer(minLength: 0)
            FromTrash(progress: progress) {
                RowActionButton(title: "Cancel", isEnabled: true, action: cancel).keyboardShortcut(.cancelAction)
                    .scaleEffect(0.4 + progress * 0.6)
                RowActionButton(title: "Remove", isEnabled: true, isWarning: true, action: remove)
                    .scaleEffect(0.4 + progress * 0.6)
            }
            .opacity(min(1, progress * 1.5))
        }
        .frame(height: Self.height)
    }

    /// What goes with it, and what stays (ADR 0020).
    static func outcome(_ source: LimitCache.Source) -> String {
        switch (source.provider, source.account) {
        case (.gemini, _): "Signs Headroom out of this Google account"
        case (_, nil): "Your login and history stay"
        default: "Deletes its history in Headroom. Your login stays."
        }
    }
}

/// Cancel and Remove, side by side. Until they're out, both are where the trash button was, and they part from there.
private struct FromTrash: Layout {
    var progress: Double
    private static let gap: CGFloat = 6
    /// The middle of the trash button from the row's right edge: the switch, the space beside it and half the button.
    private static let trash: CGFloat = 34 + 10 + 12

    func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return CGSize(width: sizes.map(\.width).reduce(0, +) + Self.gap * CGFloat(max(sizes.count - 1, 0)), height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        var right = bounds.maxX
        let start = right - Self.trash
        for view in subviews.reversed() {
            let width = view.sizeThatFits(.unspecified).width
            view.place(at: CGPoint(x: start + (right - width / 2 - start) * progress, y: bounds.midY), anchor: .center, proposal: .unspecified)
            right -= width + Self.gap
        }
    }
}

private struct RemoveButton: View {
    var title: String
    var action: () -> Void
    @State private var isPointed = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "trash")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isPointed ? Surface.primary : Surface.secondary)
                .frame(width: 24, height: 26)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isPointed = $0 }
        .help("Remove \(title)")
        .accessibilityLabel("Remove \(title)")
    }
}

/// Small text that opens something, underlined while it's pointed at.
private struct TextLink: View {
    var title: String
    var action: () -> Void
    @State private var isPointed = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11))
                .underline(isPointed)
                .foregroundStyle(isPointed ? Surface.primary : Surface.secondary)
                .contentShape(.rect.inset(by: -4))
        }
        .buttonStyle(.plain)
        .onHover { isPointed = $0 }
    }
}

/// A small quiet button that sits inside a settings row alongside its switch.
struct RowActionButton: View {
    var title: String
    var isEnabled: Bool
    /// For what takes something away.
    var isWarning = false
    /// For something not seen yet.
    var hasDot = false
    var action: () -> Void
    @State private var isPointed = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if hasDot { NewsDot() }
                Text(title)
            }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isWarning ? Surface.warning : isEnabled ? (isPointed ? Surface.primary : Surface.secondary) : Surface.secondary.opacity(0.5))
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(isPointed && isEnabled ? Surface.chosen : Surface.raised, in: .rect(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Surface.hairline) }
                .contentShape(.rect)
                .animation(.easeOut(duration: 0.12), value: isPointed)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { isPointed = $0 }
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

/// "Add an account", whose button opens into a strip of providers. They slide out of it to the left, the nearest
/// first, while the words make room and the button turns into a cross. The row stays as tall as it was.
struct AddRow: View, Animatable {
    struct Choice: Identifiable {
        var provider: ProviderID
        var name: String
        var label: String
        var add: () -> Void
        var id: ProviderID { provider }
    }

    var choices: [Choice]
    /// From closed to open, 0 to 1.
    var progress: Double
    var toggle: () -> Void

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        ZStack {
            Text("Add an account")
                .opacity(max(0, 1 - progress * 3))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(progress > 0)
            // In its final place from the start, so it doesn't move as the button in front of it narrows.
            if progress > 0 {
                strip.padding(.trailing, AddToggle.narrow + 8).frame(maxWidth: .infinity, alignment: .trailing).transition(.identity)
            }
            AddToggle(progress: progress, action: toggle)
                .padding(.leading, 8)
                .background(.black)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(height: 36)
    }

    /// One outline around them all, with a line between each two. It opens like a drawer, at about the buttons' pace.
    private var strip: some View {
        let steps = choices.indices.map(step)
        return Drawer(open: 1 - pow(1 - progress, 2)) {
            Unfolding(steps: steps) {
                ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                    // Six only fit on one line when they're a little smaller.
                    AddButton(choice: choice, isSmall: choices.count > 5, isFirst: index == 0)
                        .opacity(min(1, steps[index] * 1.5))
                }
            }
        }
        .clipShape(.rect(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Surface.hairline).allowsHitTesting(false) }
        .opacity(min(1, progress * 2))
        .allowsHitTesting(progress == 1)
    }

    /// How far along one button is. The last, next to "Add", sets off first.
    private func step(_ index: Int) -> Double {
        let lag = 0.09, wait = Double(choices.count - 1 - index) * lag
        let along = min(1, max(0, (progress - wait) / (1 - Double(choices.count - 1) * lag)))
        return 1 - pow(1 - along, 3)
    }

    /// Part of a view's width, from its right edge.
    private struct Drawer: Layout {
        var open: Double

        func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
            let size = subviews[0].sizeThatFits(.unspecified)
            return CGSize(width: size.width * open, height: size.height)
        }

        func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
            subviews[0].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
        }
    }

    /// Buttons side by side against the right edge, each as far from that edge as its step says.
    private struct Unfolding: Layout {
        var steps: [Double]

        func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
            let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
            return CGSize(width: sizes.map(\.width).reduce(0, +), height: sizes.map(\.height).max() ?? 0)
        }

        func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
            var right = bounds.maxX
            for index in subviews.indices.reversed() {
                let x = right + (bounds.maxX - right) * (1 - steps[index])
                subviews[index].place(at: CGPoint(x: x, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
                right -= subviews[index].sizeThatFits(.unspecified).width
            }
        }
    }
}

/// "Add" that becomes a cross: one box, which narrows while the words give way.
private struct AddToggle: View {
    var progress: Double
    var action: () -> Void
    @State private var isPointed = false
    /// Its width as a cross.
    static let narrow: CGFloat = 26

    var body: some View {
        // Starts and stops gently, unlike the even pace it's given.
        let along = progress * progress * (3 - 2 * progress)
        Button(action: action) {
            Narrowing(along: along) {
                Text("Add")
                    .font(.system(size: 12, weight: .medium))
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .opacity(max(0, 1 - along * 2))
                    .scaleEffect(1 - along * 0.4)
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: Self.narrow)
                    .opacity(max(0, along * 2 - 1))
                    .rotationEffect(.degrees(90 * (along - 1)))
                    .scaleEffect(0.6 + along * 0.4)
            }
            .foregroundStyle(isPointed ? Surface.primary : Surface.secondary)
            .frame(height: 26)
            .background(isPointed ? Surface.chosen : Surface.raised, in: .rect(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Surface.hairline) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isPointed = $0 }
        .accessibilityLabel(progress > 0 ? "Cancel" : "Add an account")
    }

    /// Two views in the same middle, as wide as the first, then the second.
    private struct Narrowing: Layout {
        var along: Double

        func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
            let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
            return CGSize(width: sizes[0].width + (sizes[1].width - sizes[0].width) * along, height: 26)
        }

        func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
            for view in subviews { view.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: .unspecified) }
        }
    }
}

/// One provider in the strip. Pointed at, it lights up and its logo grows a little. The others stay as they are.
private struct AddButton: View {
    var choice: AddRow.Choice
    var isSmall: Bool
    var isFirst: Bool
    @State private var isPointed = false

    var body: some View {
        Button(action: choice.add) {
            HStack(spacing: isSmall ? 5 : 6) {
                ProviderLogo(provider: choice.provider, size: isSmall ? 12 : 14).scaleEffect(isPointed ? 1.2 : 1)
                Text(choice.name).font(.system(size: isSmall ? 11 : 12, weight: .medium))
            }
            .foregroundStyle(.white.opacity(isPointed ? 1 : 0.7))
            .fixedSize()
            .padding(.horizontal, isSmall ? 7 : 10)
            .frame(height: 26)
            // So those still sliding pass behind.
            .background(.black)
            .overlay(alignment: .leading) { if !isFirst { Surface.hairline.frame(width: 1) } }
            .contentShape(.rect)
            .animation(.easeOut(duration: 0.12), value: isPointed)
        }
        .buttonStyle(.plain)
        .onHover { isPointed = $0 }
        .help(choice.label)
        .accessibilityLabel(choice.label)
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
