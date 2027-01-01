import AppKit
import Darwin
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = UsageModel(isDemo: CommandLine.arguments.contains("--demo"))
    private lazy var alerts = Alerts(model: model)
    private let updates = Updates()
    private var notch: NotchController?
    private var firstRun: NSWindow?
    private var dashboard: NSWindow?
    private var settings: NSWindow?
    private let hasOldSettings: Bool

    init(hasOldSettings: Bool = false) { self.hasOldSettings = hasOldSettings }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Dark, like the notch it belongs to.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        if Preferences.shared.sendsAlerts {
            _ = alerts
            if hasOldSettings {
                // Permission to notify belonged to the old app ID.
                Task { if await !alerts.turnOn() { Preferences.shared.sendsAlerts = false } }
            }
        }
        notch = NotchController(
            model: model,
            openDashboard: { [weak self] in self?.openDashboard() },
            openSettings: { [weak self] in self?.openSettings() },
            quit: {
                // Once the glance is back in the notch.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
            },
            menu: { [weak self] in self?.makeMenu() ?? NSMenu() })
        updates?.isGlanceOpen = { [weak self] in self?.notch?.isShowingPanel ?? false }
        notch?.updates = updates
        notch?.onClosed = { [weak self] in self?.updates?.installIfClosed() }
        let isUpdate = Updates.isFirstLaunchAfterUpdate()
        // The hello waits for that window to go into the notch, so it's clear that this is where the app went.
        let isNewcomer = FirstRun.isDue
        updates?.lookForNews(isNewcomer: isNewcomer)
        if isNewcomer { openFirstRun() } else if !isUpdate { notch?.greet() }
        if CommandLine.arguments.contains("--dashboard") { openDashboard() }
        if CommandLine.arguments.contains("--settings") { openSettings() }
        if CommandLine.arguments.contains("--check-updates") { updates?.checkNow() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.cancelSignIn()
        model.forgetRemoved()
    }

    /// Opening the app again (Spotlight, Finder) shows the dashboard: there's no Dock or menu bar icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openDashboard()
        return false
    }

    // MARK: Windows

    @objc private func openDashboard() {
        if dashboard == nil {
            dashboard = makeWindow(DashboardRoot(model: model, updates: updates, openSettings: { [weak self] in self?.openSettings() }), title: "Headroom")
            dashboard?.styleMask.insert(.miniaturizable)
        }
        model.isDashboardOpen = true
        model.openDashboard()
        show(dashboard)
    }

    @objc private func openSettings() {
        model.detectProviders()
        if settings == nil {
            var view = SettingsView(model: model, alerts: alerts, updates: updates)
            view.height = 600
            settings = makeWindow(view, title: "Headroom Settings")
        }
        show(settings)
    }

    private func openFirstRun() {
        if model.isDemo { Preferences.shared.isTemporary = true } else { UserDefaults.standard.set(true, forKey: FirstRun.shown) }
        model.detectProviders()
        let hasNotch = NotchController.screen(preferring: nil)?.hasNotch ?? false
        firstRun = makeWindow(FirstRunView(model: model, hasNotch: hasNotch) { [weak self] in self?.finishFirstRun() }, title: "Headroom")
        show(firstRun)
    }

    private func finishFirstRun() {
        guard let window = firstRun else { return }
        // Into the notch of the display it's on, unless another one is chosen.
        let targetScreen = window.screen
        guard let greeting = notch?.greetingFrame(for: targetScreen), let flight = NotchFlight(of: window, to: greeting) else { return window.close() }
        firstRun = nil
        flight.start(closing: window) { [weak self] in self?.notch?.greet(on: targetScreen, landing: $0) }
    }

    private func makeWindow(_ view: some View, title: String) -> NSWindow {
        makeWindow(controller: NSHostingController(rootView: view), title: title)
    }

    @inline(never)
    private func makeWindow(controller: NSViewController, title: String) -> NSWindow {
        let window = NSWindow(contentViewController: controller)
        window.title = title
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        // The page runs up behind the title bar, and any empty spot on it moves the window.
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = .black
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        centre(window, on: notch?.activeScreen ?? NotchController.screen)
        return window
    }

    /// A new window opens on the display the glance was on, or where the pointer is, a little above the middle like `center()`.
    private func centre(_ window: NSWindow, on screen: NSScreen?) {
        guard let area = screen?.visibleFrame else { return window.center() }
        let size = window.frame.size
        window.setFrameOrigin(CGPoint(
            x: (area.midX - size.width / 2).rounded(), y: (area.minY + max(area.height - size.height, 0) * 2 / 3).rounded()))
    }

    private func show(_ window: NSWindow?) {
        ensureMainMenu()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// Built once the first window opens: setting an Edit menu at launch pulls in Writing Tools,
    /// SFSymbols and LaunchServices before any window or menu shortcut can be used.
    func ensureMainMenu() {
        if NSApp.mainMenu == nil { NSApp.mainMenu = makeMainMenu() }
    }

    /// The red button and Command-W go the same way as Done.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === firstRun else { return true }
        finishFirstRun()
        return false
    }

    /// A window is thrown away when closed, so its memory is too.
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === settings {
            settings = nil
            updates?.sawNews()
            model.forgetRemoved()
        } else if notification.object as? NSWindow === firstRun {
            firstRun = nil
            notch?.greet()
        } else if notification.object as? NSWindow === dashboard {
            dashboard = nil
            model.isDashboardOpen = false
        }
        DispatchQueue.main.async { malloc_zone_pressure_relief(nil, 0) }
    }

    // MARK: Menus

    /// On a right click in the notch.
    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Dashboard", action: #selector(openDashboard), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Headroom", action: #selector(NSApplication.terminate), keyEquivalent: "")
        return menu
    }

    /// Never on show, as the app has no menu bar, but it's what makes the usual shortcuts work in its windows.
    private func makeMainMenu() -> NSMenu {
        let app = NSMenu()
        app.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",").target = self
        app.addItem(withTitle: "Close", action: #selector(NSWindow.performClose), keyEquivalent: "w")
        app.addItem(withTitle: "Quit Headroom", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        // For the Google sign-in page.
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [
            ("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a"),
        ] { edit.addItem(withTitle: title, action: Selector((action)), keyEquivalent: key) }
        let menu = NSMenu()
        menu.addItem(withTitle: "Headroom", action: nil, keyEquivalent: "").submenu = app
        menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        return menu
    }
}

struct DashboardRoot: View {
    @Bindable var model: UsageModel
    var updates: Updates?
    var openSettings: () -> Void

    var body: some View {
        DashboardView(
            data: model.dashboard, progress: model.importProgress, isReading: model.isReadingHistory, range: $model.range, openSettings: openSettings,
            hasNews: updates?.hasNews ?? false,
            accounts: model.visibleGauges.filter { $0.count > 0 }.flatMap(\.members))
    }
}
