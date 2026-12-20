import AppKit
import SwiftUI
import Testing
@testable import Headroom

/// What one app's dials, or rows of different heights, do while one of them is dragged.
@Test func draggedThingsTakeAPlaceHalfwayAndTheRestMakeRoom() {
    var drag = Reorder(["a", "b", "c"], lengths: [40, 50, 60], from: 0)
    #expect(drag.target == 0 && drag.rest == 0 && drag.isLast("c"))
    drag.move(by: 25)
    #expect(drag.target == 0 && drag.shift(of: "a") == 25 && drag.shift(of: "b") == 0)
    drag.move(by: 26)
    #expect(drag.target == 1 && drag.rest == 50 && drag.shift(of: "b") == -40 && drag.shift(of: "c") == 0 && drag.isLast("c"))
    drag.move(by: 500)
    #expect(drag.offset == 110 && drag.target == 2 && drag.rest == 110 && drag.isLast("a"))
    drag.move(by: -500)
    #expect(drag.offset == 0 && drag.target == 0)

    drag = Reorder(["a", "b", "c"], lengths: [40, 50, 60], from: 2)
    drag.move(by: -30)
    #expect(drag.target == 1 && drag.rest == -50 && drag.shift(of: "b") == 60 && drag.shift(of: "a") == 0 && drag.isLast("b"))
    drag.move(by: -71)
    #expect(drag.target == 0 && drag.rest == -90 && drag.shift(of: "a") == 60)
    #expect(drag.shift(of: "gone") == 0)
}

private struct UndoProbe: View {
    var tell: (UndoManager?) -> Void
    @Environment(\.undoManager) private var undoManager
    var body: some View { Color.clear.onAppear { tell(undoManager) }.onChange(of: undoManager) { tell($1) } }
}

@MainActor struct Dragging {
    private func event(_ type: NSEvent.EventType, _ point: CGPoint, _ flags: NSEvent.ModifierFlags = [], clicks: Int = 1, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    /// Three apps in their usual order.
    private func withThree(_ body: (UsageModel) async throws -> Void) async throws {
        try await withSettings {
            let preferences = Preferences.shared
            preferences.isTemporary = true
            let saved = (preferences.gaugeOrder, preferences.hiddenGauges)
            (preferences.gaugeOrder, preferences.hiddenGauges) = ([], [])
            defer { (preferences.gaugeOrder, preferences.hiddenGauges) = saved }
            try await body(UsageModel(showing: Snapshot.sampleGauges(Date()), gemini: .signedIn("you@example.com")))
        }
    }

    @Test func aProviderTakesAnothersPlaceAndSkipsHiddenOnes() async throws {
        try await withThree { model in
            #expect(model.foundSources.map(\.id) == ["claude", "gemini", "antigravity"])
            Preferences.shared.hiddenGauges = ["gemini"]
            model.moveProvider("claude", to: "antigravity")
            #expect(model.visibleGauges.map(\.id) == ["antigravity", "claude"])
            #expect(model.foundSources.map(\.id) == ["gemini", "antigravity", "claude"])
            model.moveProvider("claude", to: "gemini")
            #expect(model.foundSources.map(\.id) == ["claude", "gemini", "antigravity"])
            model.moveProvider("claude", to: "nothing")
            #expect(model.foundSources.map(\.id) == ["claude", "gemini", "antigravity"])
        }
    }

    @Test func commandDragReordersTheGlanceAndAClickStillOpensTheDashboard() async throws {
        try await withThree { model in
            var opened = 0
            let controller = NotchController(model: model, openDashboard: { opened += 1 }, openSettings: {}, quit: {}, menu: { NSMenu() }, present: false)
            controller.open()
            try await until { controller.isOpen }
            let window = try #require(controller.window), view = try #require(window.contentView)
            let start = CGPoint(x: GlanceShell.flare + GlanceView.padding + 62, y: 80)
            @MainActor func drag(_ flags: NSEvent.ModifierFlags, by distance: CGFloat) throws {
                view.mouseDown(with: try event(.leftMouseDown, start, flags, in: window))
                for step in 1...10 {
                    view.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: start.x + distance * CGFloat(step) / 10, y: 80), flags, in: window))
                }
                view.mouseUp(with: try event(.leftMouseUp, CGPoint(x: start.x + distance, y: 80), flags, in: window))
            }
            try drag(.command, by: 130)
            #expect(model.visibleGauges.map(\.id) == ["gemini", "claude", "antigravity"])
            #expect(opened == 0 && controller.isOpen)
            // Not far enough to change anything, and still not a click.
            try drag(.command, by: 20)
            #expect(model.visibleGauges.map(\.id) == ["gemini", "claude", "antigravity"])
            #expect(opened == 0 && controller.isOpen)
            // Without Command it's a click, and so is Command without a drag.
            try drag([], by: 130)
            #expect(model.visibleGauges.map(\.id) == ["gemini", "claude", "antigravity"])
            #expect(opened == 1)
            controller.open()
            try await until { controller.isOpen }
            try drag(.command, by: 0)
            #expect(opened == 2)
            controller.close()
        }
    }

    @Test func oneAppsTwoLimitsStayPut() async throws {
        let controller = NotchController(model: UsageModel(showing: [Snapshot.sampleGauges(Date())[0]]), openDashboard: {}, openSettings: {}, quit: {}, menu: { NSMenu() }, present: false)
        controller.open()
        try await until { controller.isOpen }
        #expect(!controller.grab(at: CGPoint(x: 120, y: 80)))
        controller.close()
    }

    @Test func commandZInSettingsBringsARemovedRowBackAndAClickElsewhereKeepsAName() async throws {
        try await withThree { model in
            let preferences = Preferences.shared, saved = (preferences.removedGauges, preferences.gaugeNames, preferences.shownGauges)
            defer { (preferences.removedGauges, preferences.gaugeNames, preferences.shownGauges) = saved }
            var given: UndoManager?
            let host = NSHostingView(rootView: SettingsView(model: model).background { UndoProbe { given = $0 } })
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            @MainActor func all<V: NSView>(_ type: V.Type, _ view: NSView) -> [V] { (view as? V).map { [$0] } ?? view.subviews.flatMap { all(type, $0) } }
            // Views are given the window's own, which is the one ⌘Z reaches.
            try await until { given != nil }
            #expect(given != nil && given === window.undoManager)
            SettingsView.remove(try #require(model.foundSources.first { $0.id == "gemini" }), from: model, undo: given)
            #expect(model.foundSources.map(\.id) == ["claude", "antigravity"])
            // What the menu's ⌘Z sends.
            #expect(window.tryToPerform(Selector(("undo:")), with: nil))
            try await until { model.foundSources.count == 3 }
            #expect(model.foundSources.map(\.id) == ["claude", "gemini", "antigravity"])
            // Again, and back once more.
            #expect(window.tryToPerform(Selector(("redo:")), with: nil))
            #expect(model.foundSources.map(\.id) == ["claude", "antigravity"] && given?.canRedo == false)
            #expect(window.tryToPerform(Selector(("undo:")), with: nil))
            #expect(model.foundSources.map(\.id) == ["claude", "gemini", "antigravity"] && given?.canRedo == true)

            try await until { all(DragArea.Area.self, host).count == 3 }
            try #require(all(DragArea.Area.self, host).first).doubleClick()
            try await until { !all(ClickOutside.Area.self, host).isEmpty }
            let field = try #require(all(ClickOutside.Area.self, host).first)
            field.clicked(try event(.leftMouseDown, field.convert(CGPoint(x: 4, y: 4), to: nil), in: window))
            try await Task.sleep(for: .milliseconds(50))
            #expect(!all(ClickOutside.Area.self, host).isEmpty)
            field.clicked(try event(.leftMouseDown, CGPoint(x: 2, y: 2), in: window))
            try await until { all(ClickOutside.Area.self, host).isEmpty }
            #expect(all(ClickOutside.Area.self, host).isEmpty)
            window.close()
        }
    }

    @Test func draggingARowInSettingsReordersItWithoutMovingTheWindow() async throws {
        try await withThree { model in
            let host = NSHostingView(rootView: SettingsView(model: model))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            @MainActor func areas(_ view: NSView) -> [DragArea.Area] { (view as? DragArea.Area).map { [$0] } ?? view.subviews.flatMap(areas) }
            let found = areas(host).map { (area: $0, frame: $0.convert($0.bounds, to: nil)) }.sorted { ($0.frame.midY, -$0.frame.minX) > ($1.frame.midY, -$1.frame.minX) }
            // The name on each of three rows.
            try #require(found.count == 3)
            #expect(found.allSatisfy { $0.frame.height >= 36 })
            let start = CGPoint(x: found[0].frame.midX, y: found[0].frame.midY)
            let row = try #require(host.hitTest(start))
            #expect(row === found[0].area && !row.mouseDownCanMoveWindow)
            row.mouseDown(with: try event(.leftMouseDown, start, in: window))
            for step in 1...10 {
                row.mouseDragged(with: try event(.leftMouseDragged, CGPoint(x: start.x, y: start.y - 6 * CGFloat(step)), in: window))
                try await Task.sleep(for: .milliseconds(5))
            }
            row.mouseUp(with: try event(.leftMouseUp, CGPoint(x: start.x, y: start.y - 60), in: window))
            try await until { model.foundSources.map(\.id) == ["gemini", "claude", "antigravity"] }
            #expect(model.foundSources.map(\.id) == ["gemini", "claude", "antigravity"])
            // Neither a drag nor a click on a name switches anything. Two clicks rename it, and so does its menu.
            let other = found[2].area
            let point = other.convert(CGPoint(x: other.bounds.midX, y: other.bounds.midY), to: nil)
            other.mouseDown(with: try event(.leftMouseDown, point, in: window))
            other.mouseUp(with: try event(.leftMouseUp, point, in: window))
            #expect(model.visibleGauges.count == 3 && areas(host).count == 3)
            let menu = try #require(other.menu(for: try event(.rightMouseDown, point, in: window)))
            #expect(menu.items.map(\.title) == ["Rename", "Remove"])
            other.mouseUp(with: try event(.leftMouseUp, point, clicks: 2, in: window))
            // The name is a field now, so nothing covers it.
            try await until { areas(host).count == 2 }
            #expect(areas(host).count == 2 && model.visibleGauges.count == 3)
            window.close()
        }
    }
}

/// The top leads, the strips never come apart, and all of it ends in the greeting's outline.
@MainActor @Test func aWindowPoursIntoTheGreetingFromItsTop() throws {
    let window = CGRect(x: 100, y: 50, width: 560, height: 660), greeting = CGRect(x: 248, y: 854, width: 264, height: 78)
    func frames(_ time: Double) -> [CGRect] { NotchFlight.frames(220, from: window, to: greeting, at: time, scale: 2) }
    #expect(frames(0).reduce(CGRect.null) { $0.union($1) } == window)
    let ended = frames(1)
    #expect(ended[0].maxY == greeting.maxY && ended[219].minY == greeting.minY)
    // As wide as the greeting between its corners, and curved at them.
    #expect(abs(ended[110].minX - greeting.minX) < 0.01 && abs(ended[110].width - greeting.width) < 0.01)
    #expect(ended[219].width < greeting.width - 24)
    let middle = frames(0.5)
    #expect(middle[0].width < middle[150].width - 20)
    for time in [0.3, 0.5, 0.8, 1] {
        for (above, below) in zip(frames(time), frames(time).dropFirst()) {
            #expect(abs(above.minY - below.maxY) < 0.01 && below.height >= 0 && below.width > 0)
        }
    }
}

/// The notch grows without a jump from its own size to the greeting's, then gives a little within its room.
@MainActor @Test func theNotchOpensForTheWindowAndGives() {
    let notch = CGSize(width: 185, height: 32)
    let view = GreetingPanelView(gauges: [], notch: notch)
    let sizes = (0...100).map { view.receiving(Double($0) / 100).size }
    #expect(sizes[0] == notch && sizes[100] == view.frame.size)
    for (now, next) in zip(sizes, sizes.dropFirst()) {
        #expect(next.width >= now.width && next.width - now.width < 3 && next.height >= now.height && next.height - now.height < 2)
    }
    let gives = (0...800).map { GreetingPanelView.give(Double($0) / 1000) }
    #expect(gives[0] == .zero && abs(gives[800].height) < 0.1)
    #expect(gives.allSatisfy { $0.width / 2 < GreetingPanelView.room && $0.height < GreetingPanelView.room })
}

/// Red above blue stays that way.
@MainActor @Test func thePictureGoesInUpright() throws {
    final class Flag: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.red.setFill(); NSRect(x: 0, y: 30, width: 60, height: 30).fill()
            NSColor.blue.setFill(); NSRect(x: 0, y: 0, width: 60, height: 30).fill()
        }
    }
    let picture = try #require(NotchFlight.picture(of: Flag(frame: CGRect(x: 0, y: 0, width: 60, height: 60))))
    let root = CALayer()
    root.frame = CGRect(x: 0, y: 0, width: 60, height: 60)
    NotchFlight.strips(of: picture, in: root.frame).forEach(root.addSublayer)
    let context = try #require(CGContext(
        data: nil, width: 60, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    root.render(in: context)
    let drawn = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
    let top = try #require(drawn.colorAt(x: 30, y: 15)), bottom = try #require(drawn.colorAt(x: 30, y: 45))
    #expect(top.redComponent > top.blueComponent && bottom.blueComponent > bottom.redComponent)
}
