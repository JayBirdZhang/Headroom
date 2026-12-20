import AppKit
import ServiceManagement
import SwiftUI

/// When the first-run window shows: once, to people who have never used the app.
enum FirstRun {
    static let shown = "firstRunShown"
    /// Anything the app saves once it's used. What an update or a move to a new app ID leaves behind isn't here.
    static let traces = [
        "layout", "chart", "palette", "measure", "range", "hiddenGauges", "removedGauges", "removedHistory", "shownGauges", "gaugeOrder",
        "movesPointer", "sendsAlerts", "display", "accounts", "gaugeNames", "groupsAccounts", "alertsSent", "historyReadAt",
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
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var problem: String?

    var body: some View {
        WindowPage {
            VStack(alignment: .leading, spacing: 6) {
                Text("Headroom").font(.figure(22)).accessibilityAddTraits(.isHeader)
                Text(Self.place(hasNotch: hasNotch))
            }
            LookCards(model: model)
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
            return ("Nothing found yet", "Works with Claude Code, Codex, Antigravity, Grok Build and Copilot. Sign in to one and Headroom finds it.")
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

    // MARK: Parts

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
