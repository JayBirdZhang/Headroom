import AppKit
import CoreGraphics
import UsageCore

/// A display as the notch sees it, with a hardware ID when serial numbers exist (identical serial-less monitors disambiguate left-to-right).
struct ScreenDescriptor: Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    var frame: CGRect
    var visibleFrame: CGRect
    var notchSize: CGSize
    var hasNotch: Bool
    var isBuiltin: Bool
    var isMainMenuBar: Bool

    /// Like `CGRect.contains`, but the pointer pressed against the top of a display counts as on it.
    func contains(_ point: CGPoint) -> Bool {
        point.x >= frame.minX && point.x < frame.maxX && point.y >= frame.minY && point.y <= frame.maxY
    }
}

/// One entry in the Settings picker.
struct DisplayOption: Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    var isConnected: Bool
}

/// Which displays the notch watches, and where the glance and windows go.
enum DisplaySelection {
    /// The saved choice that watches every display and goes where the pointer is.
    static let followPointer = ""

    /// What the system says about one display, before it gets its ID.
    struct Display: Equatable, Sendable {
        var displayID: CGDirectDisplayID
        var isBuiltin: Bool
        var vendor: UInt32
        var model: UInt32
        var serial: UInt32
        var name: String
        var frame: CGRect
        var visibleFrame: CGRect
        var notchSize: CGSize
        var hasNotch: Bool
        var isMainMenuBar: Bool
    }

    /// Gives every display a lasting ID. Identical monitors are told apart by where they are, left to right.
    static func describe(_ displays: [Display]) -> [ScreenDescriptor] {
        let shown = displays.filter { $0.frame.width > 0 && $0.frame.height > 0 }
        func base(_ display: Display) -> String {
            if display.isBuiltin { return "builtin" }
            return display.serial != 0
                ? "ext:\(display.vendor):\(display.model):\(display.serial)"
                : "ext:\(display.vendor):\(display.model):\(display.name)"
        }
        let bases = shown.map(base)
        var ids = bases, names = shown.map(\.name)
        for key in Set(bases) {
            let same = bases.indices.filter { bases[$0] == key }
            guard same.count > 1 else { continue }
            let ordered = same.inOrder {
                let a = shown[$0], b = shown[$1]
                return (a.frame.minX, a.frame.minY, a.displayID) < (b.frame.minX, b.frame.minY, b.displayID)
            }
            for (place, index) in ordered.enumerated() {
                if place > 0 { ids[index] = "\(key):\(place + 1)" }
                names[index] = "\(shown[index].name) (\(place + 1))"
            }
        }
        return shown.indices.map { index in
            let display = shown[index]
            return ScreenDescriptor(
                id: ids[index], name: names[index], frame: display.frame, visibleFrame: display.visibleFrame,
                notchSize: display.notchSize, hasNotch: display.hasNotch, isBuiltin: display.isBuiltin, isMainMenuBar: display.isMainMenuBar)
        }
    }

    /// The connected displays, each with the `NSScreen` it came from.
    @MainActor static func live() -> [(descriptor: ScreenDescriptor, screen: NSScreen)] {
        let screens = NSScreen.screens
        let shown = screens.filter { $0.frame.width > 0 && $0.frame.height > 0 }
        let main = screens.first
        let displays = shown.map { screen in
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
            return Display(
                displayID: id, isBuiltin: CGDisplayIsBuiltin(id) != 0, vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id),
                serial: CGDisplaySerialNumber(id), name: screen.localizedName, frame: screen.frame, visibleFrame: screen.visibleFrame,
                notchSize: screen.notchSize, hasNotch: screen.hasNotch, isMainMenuBar: screen == main)
        }
        return Array(zip(describe(displays), shown)).map { (descriptor: $0.0, screen: $0.1) }
    }

    /// The display with the notch, or else the first.
    static func preferredFallback(in screens: [ScreenDescriptor]) -> ScreenDescriptor? {
        screens.first(where: \.hasNotch) ?? screens.first
    }

    /// Every display when following the pointer, otherwise the chosen one. If that one's gone (the lid is
    /// closed, or the monitor unplugged), the best of the rest stands in, and the choice is kept for its return.
    static func watchedScreens(preference: String, screens: [ScreenDescriptor]) -> [ScreenDescriptor] {
        if preference == followPointer { return screens }
        if let chosen = screens.first(where: { $0.id == preference }) { return [chosen] }
        return preferredFallback(in: screens).map { [$0] } ?? []
    }

    /// Where to show something: the chosen display, then a window's own display, then the pointer's.
    static func initialScreen(preference: String, screens: [ScreenDescriptor], pointer: CGPoint, windowScreenID: String? = nil) -> ScreenDescriptor? {
        if preference != followPointer, let chosen = screens.first(where: { $0.id == preference }) { return chosen }
        let watched = watchedScreens(preference: preference, screens: screens)
        if let windowScreenID, let screen = watched.first(where: { $0.id == windowScreenID }) { return screen }
        if let screen = watched.first(where: { $0.contains(pointer) }) { return screen }
        return preferredFallback(in: watched)
    }

    /// The Settings picker: follow the pointer, each display, and a saved one that isn't connected now.
    static func menuOptions(preference: String, screens: [ScreenDescriptor]) -> [DisplayOption] {
        var options = [DisplayOption(id: followPointer, name: "Follow pointer", isConnected: true)]
        options += screens.map { DisplayOption(id: $0.id, name: $0.name, isConnected: true) }
        if preference != followPointer, !screens.contains(where: { $0.id == preference }) {
            let name = preference == "builtin" ? "Built-in display (not connected)" : "Display not connected"
            options.append(DisplayOption(id: preference, name: name, isConnected: false))
        }
        return options
    }
}
