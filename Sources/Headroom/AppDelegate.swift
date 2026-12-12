import AppKit
import Darwin
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = UsageModel(isDemo: CommandLine.arguments.contains("--demo"))
    private lazy var alerts = Alerts(model: model)
    private var notch: NotchController?
    private var dashboard: NSWindow?
    private var settings: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()
        // Dark, like the notch it belongs to.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        _ = alerts
        notch = NotchController(
            model: model,
            openDashboard: { [weak self] in self?.openDashboard() },
            openSettings: { [weak self] in self?.openSettings() },
            quit: {
                // Once the glance is back in the notch.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
            },
            menu: { [weak self] in self?.makeMenu() ?? NSMenu() })
        followBackground()
        notch?.greet()
        if CommandLine.arguments.contains("--dashboard") { openDashboard() }
        if CommandLine.arguments.contains("--settings") { openSettings() }
    }

    /// Opening the app again (Spotlight, Finder) shows the dashboard: there's no Dock or menu bar icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openDashboard()
        return false
    }

    // MARK: Windows

    @objc private func openDashboard() {
        if dashboard == nil {
            dashboard = makeWindow(DashboardRoot(model: model, openSettings: { [weak self] in self?.openSettings() }), title: "Headroom")
            dashboard?.styleMask.insert(.miniaturizable)
        }
        model.isDashboardOpen = true
        model.openDashboard()
        show(dashboard)
    }

    @objc private func openSettings() {
        if settings == nil { settings = makeWindow(SettingsView(model: model, alerts: alerts), title: "Headroom Settings") }
        show(settings)
    }

    private func makeWindow(_ view: some View, title: String) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = title
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        // The page runs up behind the title bar, and any empty spot on it moves the window.
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = .black
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    /// Glass needs a window that lets the desktop through, now and whenever the choice changes.
    private func fitWindowsToBackground() {
        let isGlass = Preferences.shared.texture.isGlass
        for window in [dashboard, settings].compactMap({ $0 }) where window.isOpaque == isGlass {
            window.isOpaque = !isGlass
            // Not quite clear, as Ghostty does it, to look like any other window at the edges.
            window.backgroundColor = isGlass ? .white.withAlphaComponent(0.001) : .black
        }
    }

    private func followBackground() {
        withObservationTracking { _ = Preferences.shared.texture } onChange: { [weak self] in
            Task { @MainActor in
                self?.fitWindowsToBackground()
                self?.followBackground()
            }
        }
    }

    private func show(_ window: NSWindow?) {
        fitWindowsToBackground()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// A window is thrown away when closed, so its memory is too.
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === settings {
            settings = nil
        } else {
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
        let background = NSMenu()
        for texture in Texture.available {
            let item = background.addItem(withTitle: texture.name, action: #selector(chooseBackground), keyEquivalent: "")
            item.target = self
            item.representedObject = texture.rawValue
            item.state = texture == Preferences.shared.texture ? .on : .off
        }
        menu.addItem(withTitle: "Background", action: nil, keyEquivalent: "").submenu = background
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Headroom", action: #selector(NSApplication.terminate), keyEquivalent: "")
        return menu
    }

    @objc private func chooseBackground(_ item: NSMenuItem) {
        if let texture = (item.representedObject as? String).flatMap(Texture.init) { Preferences.shared.texture = texture }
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
            ("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a"),
        ] { edit.addItem(withTitle: title, action: Selector((action)), keyEquivalent: key) }
        let menu = NSMenu()
        menu.addItem(withTitle: "Headroom", action: nil, keyEquivalent: "").submenu = app
        menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        return menu
    }
}

struct DashboardRoot: View {
    @Bindable var model: UsageModel
    var openSettings: () -> Void

    var body: some View {
        DashboardView(data: model.dashboard, progress: model.importProgress, range: $model.range, openSettings: openSettings)
    }
}
