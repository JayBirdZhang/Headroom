import AppKit
import ServiceManagement
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = UsageModel(isDemo: CommandLine.arguments.contains("--demo"))
    private var notch: NotchController?
    private var dashboard: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        notch = NotchController(
            model: model,
            openDashboard: { [weak self] in self?.openDashboard() },
            menu: { [weak self] in self?.makeMenu() ?? NSMenu() })
        if CommandLine.arguments.contains("--dashboard") { openDashboard() }
    }

    /// Opening the app again (Spotlight, Finder) shows the dashboard: there's no Dock or menu bar icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openDashboard()
        return false
    }

    @objc private func openDashboard() {
        if dashboard == nil {
            let host = NSHostingController(rootView: DashboardRoot(model: model))
            let window = NSWindow(contentViewController: host)
            window.title = "Usage Checker"
            window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.backgroundColor = .textBackgroundColor
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            dashboard = window
        }
        model.isDashboardOpen = true
        model.openDashboard()
        NSApp.activate()
        dashboard?.makeKeyAndOrderFront(nil)
    }

    /// The window is thrown away when closed, so its memory is too.
    func windowWillClose(_ notification: Notification) {
        dashboard = nil
        model.isDashboardOpen = false
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Dashboard", action: #selector(openDashboard), keyEquivalent: "").target = self
        let login = menu.addItem(withTitle: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Usage Checker", action: #selector(NSApplication.terminate), keyEquivalent: "")
        return menu
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { NSAlert(error: error).runModal() }
    }
}

struct DashboardRoot: View {
    @Bindable var model: UsageModel
    var body: some View { DashboardView(data: model.dashboard, progress: model.importProgress, range: $model.range) }
}
