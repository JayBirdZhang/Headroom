import AppKit
import CoreGraphics
import Testing
@testable import Headroom

// MARK: Made-up displays

private let builtinFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
private let rightFrame = CGRect(x: 1512, y: 0, width: 2560, height: 1440)

private func screen(_ id: String, _ frame: CGRect, notch: Bool = false, builtin: Bool = false, main: Bool = false) -> ScreenDescriptor {
    ScreenDescriptor(
        id: id, name: id, frame: frame, visibleFrame: frame.insetBy(dx: 0, dy: 12),
        notchSize: notch ? CGSize(width: 185, height: 32) : CGSize(width: 185, height: 6),
        hasNotch: notch, isBuiltin: builtin, isMainMenuBar: main)
}

private let laptop = screen("builtin", builtinFrame, notch: true, builtin: true, main: true)
private let monitor = screen("ext:1552:44:7", rightFrame)

private func display(
    _ displayID: CGDirectDisplayID, builtin: Bool = false, vendor: UInt32 = 1552, model: UInt32 = 44, serial: UInt32 = 0,
    name: String = "Studio Display", frame: CGRect
) -> DisplaySelection.Display {
    DisplaySelection.Display(
        displayID: displayID, isBuiltin: builtin, vendor: vendor, model: model, serial: serial, name: name, frame: frame,
        visibleFrame: frame, notchSize: CGSize(width: 185, height: 6), hasNotch: false, isMainMenuBar: false)
}

private func centre(_ frame: CGRect) -> CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

// MARK: Choosing

@Test func oneDisplayWithANotchIsTheOneWatched() {
    let screens = [laptop]
    #expect(DisplaySelection.watchedScreens(preference: DisplaySelection.followPointer, screens: screens) == [laptop])
    #expect(DisplaySelection.watchedScreens(preference: "builtin", screens: screens) == [laptop])
    #expect(DisplaySelection.initialScreen(preference: "", screens: screens, pointer: CGPoint(x: -5000, y: -5000)) == laptop)
    #expect(DisplaySelection.initialScreen(preference: "builtin", screens: screens, pointer: centre(builtinFrame)) == laptop)
}

@Test func oneDisplayWithoutANotchIsTheOneWatched() {
    let screens = [monitor]
    #expect(DisplaySelection.watchedScreens(preference: "", screens: screens) == [monitor])
    #expect(DisplaySelection.initialScreen(preference: "", screens: screens, pointer: .zero) == monitor)
    #expect(DisplaySelection.preferredFallback(in: screens) == monitor)
    #expect(DisplaySelection.watchedScreens(preference: "", screens: []).isEmpty)
    #expect(DisplaySelection.initialScreen(preference: "builtin", screens: [], pointer: .zero) == nil)
}

@Test func followingThePointerWatchesEveryDisplayAndGoesWhereThePointerIs() {
    let screens = [laptop, monitor]
    #expect(DisplaySelection.watchedScreens(preference: "", screens: screens) == screens)
    #expect(DisplaySelection.initialScreen(preference: "", screens: screens, pointer: centre(rightFrame)) == monitor)
    #expect(DisplaySelection.initialScreen(preference: "", screens: screens, pointer: centre(builtinFrame)) == laptop)
    // Pressed against the very top, as it is to open the glance.
    #expect(DisplaySelection.initialScreen(preference: "", screens: screens, pointer: CGPoint(x: rightFrame.midX, y: rightFrame.maxY)) == monitor)
    // Nowhere: the one with the notch.
    #expect(DisplaySelection.initialScreen(preference: "", screens: [monitor, laptop], pointer: CGPoint(x: -9000, y: 0)) == laptop)
}

@Test func aChosenBuiltInDisplayWithTheLidClosedFallsBackAndComesBack() {
    let preference = "builtin"
    // Lid closed: the monitor stands in, and the choice is still the built-in display.
    #expect(DisplaySelection.watchedScreens(preference: preference, screens: [monitor]) == [monitor])
    #expect(DisplaySelection.initialScreen(preference: preference, screens: [monitor], pointer: centre(rightFrame)) == monitor)
    #expect(DisplaySelection.initialScreen(preference: preference, screens: [monitor], pointer: .zero, windowScreenID: monitor.id) == monitor)
    #expect(preference == "builtin")
    // Lid open again.
    #expect(DisplaySelection.watchedScreens(preference: preference, screens: [laptop, monitor]) == [laptop])
    #expect(DisplaySelection.initialScreen(preference: preference, screens: [laptop, monitor], pointer: centre(rightFrame)) == laptop)
}

@Test func aChosenMonitorIgnoresTheBuiltInDisplay() {
    let screens = [laptop, monitor]
    #expect(DisplaySelection.watchedScreens(preference: monitor.id, screens: screens) == [monitor])
    #expect(DisplaySelection.initialScreen(preference: monitor.id, screens: screens, pointer: centre(builtinFrame)) == monitor)
    #expect(DisplaySelection.initialScreen(preference: monitor.id, screens: screens, pointer: centre(builtinFrame), windowScreenID: laptop.id) == monitor)
    // Unplugged: the notch stands in.
    #expect(DisplaySelection.watchedScreens(preference: monitor.id, screens: [laptop]) == [laptop])
}

@Test func aWindowsOwnDisplayComesBeforeThePointers() {
    let screens = [laptop, monitor]
    #expect(DisplaySelection.initialScreen(preference: "", screens: screens, pointer: centre(builtinFrame), windowScreenID: monitor.id) == monitor)
    #expect(DisplaySelection.initialScreen(preference: "", screens: screens, pointer: centre(rightFrame), windowScreenID: laptop.id) == laptop)
    #expect(DisplaySelection.initialScreen(preference: "", screens: screens, pointer: centre(rightFrame), windowScreenID: "gone") == monitor)
    #expect(DisplaySelection.initialScreen(preference: "", screens: screens, pointer: centre(rightFrame), windowScreenID: nil) == monitor)
}

// MARK: Naming

@Test func displaysGetLastingIDs() {
    let described = DisplaySelection.describe([
        display(1, builtin: true, vendor: 1552, model: 41270, serial: 0, name: "Built-in Retina Display", frame: builtinFrame),
        display(2, vendor: 7789, model: 30000, serial: 123456, name: "LG UltraFine", frame: rightFrame),
        display(3, vendor: 4268, model: 41180, serial: 0, name: "DELL U2720Q", frame: CGRect(x: -2560, y: 0, width: 2560, height: 1440)),
    ])
    #expect(described.map(\.id) == ["builtin", "ext:7789:30000:123456", "ext:4268:41180:DELL U2720Q"])
    #expect(described.map(\.name) == ["Built-in Retina Display", "LG UltraFine", "DELL U2720Q"])
    #expect(described[0].isBuiltin && !described[1].isBuiltin)
}

@Test func identicalMonitorsAreToldApartLeftToRight() {
    let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080), right = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
    let described = DisplaySelection.describe([
        display(9, name: "HP 24mh", frame: right),
        display(1, builtin: true, name: "Built-in Retina Display", frame: builtinFrame),
        display(4, name: "HP 24mh", frame: left),
    ])
    #expect(described.map(\.id) == ["ext:1552:44:HP 24mh:2", "builtin", "ext:1552:44:HP 24mh"])
    #expect(described.map(\.name) == ["HP 24mh (2)", "Built-in Retina Display", "HP 24mh (1)"])
    #expect(Set(described.map(\.id)).count == 3)

    // The same serial on both, as some monitors report, and one above the other: lower first, then by display ID.
    let stacked = DisplaySelection.describe([
        display(7, serial: 5, frame: CGRect(x: 0, y: 1080, width: 1920, height: 1080)),
        display(6, serial: 5, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080)),
        display(8, serial: 5, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080)),
    ])
    #expect(stacked.map(\.id) == ["ext:1552:44:5:3", "ext:1552:44:5", "ext:1552:44:5:2"])
    #expect(stacked.map(\.name) == ["Studio Display (3)", "Studio Display (1)", "Studio Display (2)"])
}

@Test func displaysWithNoSizeAreLeftOut() {
    let described = DisplaySelection.describe([
        display(1, builtin: true, name: "Built-in", frame: builtinFrame),
        display(2, name: "Mirror", frame: CGRect(x: 1512, y: 0, width: 0, height: 1080)),
        display(3, name: "Asleep", frame: CGRect(x: 1512, y: 0, width: 1920, height: 0)),
    ])
    #expect(described.map(\.id) == ["builtin"])
}

@Test func thePickerKeepsAChosenDisplayThatIsNotConnected() {
    let connected = DisplaySelection.menuOptions(preference: "", screens: [laptop, monitor])
    #expect(connected.map(\.id) == ["", "builtin", monitor.id])
    #expect(connected[0].name == "Follow pointer" && connected.allSatisfy(\.isConnected))
    #expect(DisplaySelection.menuOptions(preference: monitor.id, screens: [laptop, monitor]).map(\.id) == ["", "builtin", monitor.id])

    let lidClosed = DisplaySelection.menuOptions(preference: "builtin", screens: [monitor])
    #expect(lidClosed.map(\.id) == ["", monitor.id, "builtin"])
    #expect(lidClosed.last?.isConnected == false && lidClosed.last?.name.isEmpty == false)
    let unplugged = DisplaySelection.menuOptions(preference: "ext:1:2:3", screens: [laptop])
    #expect(unplugged.map(\.id) == ["", "builtin", "ext:1:2:3"] && unplugged.last?.isConnected == false)
}

// MARK: The real displays and the notch

@MainActor @Test func everyConnectedDisplayHasItsOwnID() {
    let live = DisplaySelection.live()
    #expect(live.count == NSScreen.screens.filter { $0.frame.width > 0 && $0.frame.height > 0 }.count)
    #expect(Set(live.map { $0.descriptor.id }).count == live.count)
    for (descriptor, screen) in live {
        #expect(descriptor.frame == screen.frame && descriptor.hasNotch == screen.hasNotch && descriptor.notchSize == screen.notchSize)
    }
    #expect(live.filter { $0.descriptor.isMainMenuBar }.count <= 1)
}

@MainActor @Test func choosingADisplayMovesTheSensorsAndClosesWhatWasLeftBehind() async throws {
    guard !NSScreen.screens.isEmpty else { return }
    try await withSettings {
        let preferences = Preferences.shared
        preferences.isTemporary = true
        let saved = preferences.display
        defer { preferences.display = saved }
        let model = UsageModel(showing: Snapshot.sampleGauges(Date()))
        let controller = NotchController(model: model, openDashboard: {}, openSettings: {}, quit: {}, menu: { NSMenu() }, present: false)

        // A display that isn't connected: the one with the notch stands in, like before there was a choice.
        preferences.display = "ext:0:0:not connected"
        try await Task.sleep(for: .milliseconds(30))
        let live = DisplaySelection.live()
        let fallback = try #require(DisplaySelection.preferredFallback(in: live.map { $0.descriptor }))
        let fallbackScreen = try #require(live.first { $0.descriptor.id == fallback.id }?.screen)
        #expect(NotchController.screen == fallbackScreen)
        #expect(controller.activeScreen == fallbackScreen)
        let closed = fallbackScreen.hasNotch ? fallbackScreen.notchSize : CGSize(width: 200, height: 3)
        let expectedClosed = fallbackScreen.topCentre(closed)
        let actualClosed = try #require(controller.window?.frame)
        #expect(abs(actualClosed.minX - expectedClosed.minX) <= 1 && actualClosed.minY == expectedClosed.minY && actualClosed.size == expectedClosed.size)
        #expect(NotchController.greetingFrame == NotchController.greetingFrame(on: fallbackScreen))
        for (_, screen) in live {
            #expect(controller.greetingFrame(for: screen) == NotchController.greetingFrame(on: fallbackScreen))
        }

        // Following the pointer, a window's own display wins.
        preferences.display = DisplaySelection.followPointer
        try await Task.sleep(for: .milliseconds(30))
        for (_, screen) in live {
            #expect(controller.greetingFrame(for: screen) == NotchController.greetingFrame(on: screen))
        }

        // Open, then choose the display it's already on: it stays open where it is.
        preferences.display = fallback.id
        try await Task.sleep(for: .milliseconds(30))
        controller.open()
        try await until { controller.isOpen }
        #expect(controller.activeScreen == fallbackScreen)
        let open = try #require(controller.window).frame
        #expect(open.maxY == fallbackScreen.frame.maxY && open.midX == fallbackScreen.frame.midX)
        preferences.display = "ext:0:0:still not connected"
        try await Task.sleep(for: .milliseconds(30))
        #expect(controller.isShowingPanel && controller.window?.frame == open)

        // Choosing another display while it's open there closes it at once, instead of leaving it behind.
        if let other = live.first(where: { $0.descriptor.id != fallback.id }) {
            preferences.display = other.descriptor.id
            try await Task.sleep(for: .milliseconds(30))
            #expect(!controller.isShowingPanel && !controller.isOpen && !controller.isHostingSwiftUI)
            #expect(controller.activeScreen == other.screen)
            let closedThere = other.screen.hasNotch ? other.screen.notchSize : CGSize(width: 200, height: 3)
            let expectedThere = other.screen.topCentre(closedThere)
            let actualThere = try #require(controller.window?.frame)
            #expect(abs(actualThere.minX - expectedThere.minX) <= 1 && actualThere.minY == expectedThere.minY && actualThere.size == expectedThere.size)
        } else {
            controller.close()
            try await until { !controller.isShowingPanel }
        }
        #expect(!controller.isShowingPanel)
    }
}
