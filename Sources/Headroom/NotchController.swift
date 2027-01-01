import AppKit
import Darwin
import SwiftUI

/// Watches the notch and opens the glance under it.
///
/// Closed, this is one empty window per watched display, the size of its notch, with a tracking area, so macOS
/// tells us when the pointer arrives and nothing runs in between. The SwiftUI views exist only while open.
@MainActor
final class NotchController {
    /// One closed sensor per watched display, by display ID.
    private var panels: [String: NotchPanel] = [:]
    /// The display the glance or greeting is on, while either shows.
    private var activeScreenID: String?
    /// The display the pointer is waiting on to open the glance.
    private var pendingScreenID: String?
    /// What the shown panel holds below the notch, so it can follow its display when that moves.
    private var shownSize = CGSize.zero
    private let model: UsageModel
    private let state = GlanceState()
    private let presentsPanel: Bool
    private let openDashboard: () -> Void
    private let openSettings: () -> Void
    private let quit: () -> Void
    private let menu: () -> NSMenu
    private var pending: Task<Void, Never>?
    private var isShown = false
    private var hasSwiftUIHost = false
    private var greetingView: GreetingPanelView?
    private var session = 0
    /// On its way back into the notch, so only the notch itself can open it again.
    private var isClosing = false
    private var drops = 0
    nonisolated(unsafe) private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    /// For the dot on the Settings button.
    var updates: Updates? {
        get { state.updates }
        set { state.updates = newValue }
    }
    /// Called once the notch is back to its own size.
    var onClosed: () -> Void = {}

    /// Long enough that a pointer crossing to a menu doesn't open it.
    private static let dwell = Duration.milliseconds(70)
    /// Sideways in one dwell. A pointer that fast is on its way along the menu bar.
    nonisolated private static let crossing: CGFloat = 24
    private static let linger = Duration.milliseconds(160)
    private static let closing = Duration.milliseconds(180)

    init(
        model: UsageModel,
        openDashboard: @escaping () -> Void,
        openSettings: @escaping () -> Void,
        quit: @escaping () -> Void,
        menu: @escaping () -> NSMenu,
        present: Bool = true
    ) {
        self.model = model
        self.presentsPanel = present
        self.openDashboard = openDashboard
        self.openSettings = openSettings
        self.quit = quit
        self.menu = menu
        let screens = NotificationCenter.default, spaces = NSWorkspace.shared.notificationCenter
        observers = [
            (screens, screens.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncScreens() }
            }),
            (spaces, spaces.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.spaceChanged() }
            }),
        ]
        syncScreens()
        watchDisplayChoice()
    }

    deinit {
        for (centre, observer) in observers { centre.removeObserver(observer) }
    }

    private func makePanel(for id: String) -> NotchPanel {
        let panel = NotchPanel()
        panel.sensor.onEnter = { [weak self] in self?.pointerEntered(on: id) }
        panel.sensor.onExit = { [weak self] in self?.pointerLeft(from: id) }
        panel.sensor.onMove = { [weak self] point in
            guard let self, isShown, activeScreenID == id, !state.isGreeting else { return }
            let hover = target(at: point)
            if state.hover != hover {
                state.hover = hover
                activePanel?.sensor.toolTip = tooltip(for: hover)
            }
            let pointed = GlanceShell.pointed(atPanel: point, gauges: model.visibleGauges, width: state.content.width)
            if state.pointed != pointed { state.pointed = pointed }
        }
        panel.sensor.onClick = { [weak self] point in
            guard let self, isShown, activeScreenID == id else { return }
            let target = state.isGreeting ? .dashboard : target(at: point)
            close()
            switch target {
            case .settings: openSettings()
            case .quit: quit()
            case .dashboard, .none: openDashboard()
            }
        }
        panel.sensor.onGrab = { [weak self] point in
            guard let self, activeScreenID == id else { return false }
            return grab(at: point)
        }
        panel.sensor.onDrag = { [weak self] in self?.state.drag?.move(by: $0) }
        panel.sensor.onDrop = { [weak self] in self?.drop() }
        panel.sensor.makeMenu = menu
        return panel
    }

    private var activePanel: NotchPanel? { activeScreenID.flatMap { panels[$0] } }

    /// The watched display's panel, made now if the display arrived before macOS said so.
    private func panel(for id: String, on screen: NSScreen) -> NotchPanel {
        if let panel = panels[id] { return panel }
        let panel = makePanel(for: id)
        panels[id] = panel
        placeClosed(panel, on: screen)
        if presentsPanel { panel.orderFrontRegardless() }
        return panel
    }

    // MARK: Displays

    /// Puts a sensor on each watched display and takes it off the rest. What's open on a display that's gone
    /// (the lid closed, a monitor unplugged) or no longer watched closes at once, so it's never left behind.
    private func syncScreens() {
        let live = DisplaySelection.live()
        let watched = Set(DisplaySelection.watchedScreens(preference: Preferences.shared.display, screens: live.map { $0.descriptor }).map(\.id))
        if isShown, let id = activeScreenID {
            if watched.contains(id), let screen = live.first(where: { $0.descriptor.id == id })?.screen, screen.notchSize == state.notch {
                place(shownSize, notch: state.notch, on: screen)
            } else {
                finishCloseImmediately()
            }
        }
        for (id, panel) in panels where !watched.contains(id) {
            if pendingScreenID == id { cancelPending() }
            panel.orderOut(nil)
            panels[id] = nil
        }
        for (descriptor, screen) in live where watched.contains(descriptor.id) {
            if let panel = panels[descriptor.id] {
                if !(isShown && descriptor.id == activeScreenID) { placeClosed(panel, on: screen) }
            } else {
                _ = panel(for: descriptor.id, on: screen)
            }
        }
    }

    /// Choosing another display in Settings moves the sensors, without a timer.
    private func watchDisplayChoice() {
        withObservationTracking { _ = Preferences.shared.display } onChange: { [weak self] in
            Task { @MainActor in
                self?.syncScreens()
                self?.watchDisplayChoice()
            }
        }
    }

    /// Going to another Space, a full-screen app's among them, leaves the glance behind unless the pointer's on it,
    /// and brings the sensors along.
    private func spaceChanged() {
        if isShown, state.isOpen, !state.isGreeting, let panel = activePanel, !panel.frame.contains(NSEvent.mouseLocation) { close() }
        guard presentsPanel else { return }
        for panel in panels.values { panel.orderFrontRegardless() }
    }

    /// A connected display by ID.
    private static func live(_ id: String) -> NSScreen? {
        DisplaySelection.live().first { $0.descriptor.id == id }?.screen
    }

    /// The chosen display, then a window's own, then the pointer's.
    private static func pick(preferring windowScreen: NSScreen? = nil) -> (id: String, screen: NSScreen)? {
        let live = DisplaySelection.live()
        let windowScreenID = windowScreen.flatMap { window in live.first { $0.screen == window }?.descriptor.id }
        guard let chosen = DisplaySelection.initialScreen(
            preference: Preferences.shared.display, screens: live.map { $0.descriptor }, pointer: NSEvent.mouseLocation, windowScreenID: windowScreenID),
            let screen = live.first(where: { $0.descriptor.id == chosen.id })?.screen else { return nil }
        return (chosen.id, screen)
    }

    // MARK: Pointer

    /// The views never get the mouse, so this decides what a point in the panel means.
    private func target(at point: CGPoint) -> GlanceHover {
        let gauges = model.visibleGauges
        let frame = activePanel?.frame ?? .zero
        let target = GlanceView.target(
            at: CGPoint(x: frame.width - GlanceShell.flare - point.x, y: frame.height - point.y),
            width: state.content.width, notchHeight: state.notch.height, isNarrow: GlanceView.isNarrow(gauges))
        // Choosing, signing in or setting up happens in Settings, so that's where an empty glance or a gauge asking for it leads.
        if gauges.isEmpty, target == .none { return .settings }
        if GlanceShell.gauge(atPanel: point, gauges: gauges, width: state.content.width)?.opensSettings == true { return .settings }
        return target
    }

    private func tooltip(for hover: GlanceHover) -> String? {
        switch hover {
        case .dashboard: GlanceView.isNarrow(model.visibleGauges) ? "Dashboard" : nil
        case .settings: "Settings"
        case .quit: "Quit Headroom"
        case .none: nil
        }
    }

    private func cancelPending() {
        pending?.cancel()
        pendingScreenID = nil
    }

    private func pointerEntered(on id: String) {
        if isShown, id == activeScreenID, let screen = Self.live(id) {
            guard Self.comesBack(
                NSEvent.mouseLocation, closed: Self.closedFrame(on: screen),
                bar: GlanceView.bar(screen.notchSize.height), isClosing: isClosing) else { return }
        }
        cancelPending()
        if isShown, let active = activeScreenID, active != id {
            // Open on another display: that one goes at once, and this one opens.
            finishCloseImmediately()
        } else {
            guard !state.isOpen || state.isGreeting else { return }
        }
        pendingScreenID = id
        pending = Task { [weak self] in
            var last = NSEvent.mouseLocation, isCrossing = true
            while isCrossing {
                try? await Task.sleep(for: Self.dwell)
                guard !Task.isCancelled else { return }
                let now = NSEvent.mouseLocation
                isCrossing = Self.isCrossing(from: last, to: now)
                last = now
            }
            self?.open(on: id)
        }
    }

    /// Leaving the notch stops the wait, so this only puts off opening until the pointer slows down on it.
    nonisolated static func isCrossing(from: CGPoint, to: CGPoint) -> Bool { abs(to.x - from.x) > crossing }

    /// Where a closed display's sensor is. `NSRect.contains` leaves out the top edge, where the pointer stops.
    static func isOnNotch(_ point: CGPoint, closed: CGRect) -> Bool {
        point.x >= closed.minX && point.x <= closed.maxX && point.y >= closed.minY && point.y <= closed.maxY
    }

    /// Whether a pointer that left the panel and is over it again wants it back. From below it slipped off the edge.
    /// Beside the notch it's on its way to the menu bar, and while the panel closes only the notch itself counts.
    static func comesBack(_ point: CGPoint, closed: CGRect, bar: CGFloat, isClosing: Bool) -> Bool {
        isOnNotch(point, closed: closed) || (!isClosing && point.y < closed.maxY - bar)
    }

    private func isOnNotch(_ id: String) -> Bool {
        Self.live(id).map { Self.isOnNotch(NSEvent.mouseLocation, closed: Self.closedFrame(on: $0)) } ?? false
    }

    private func pointerLeft(from id: String) {
        // Already on its way, and nothing is waiting to open it again.
        if isClosing, pendingScreenID == nil { return }
        if isShown, id == activeScreenID {
            cancelPending()
            pending = Task { [weak self] in
                try? await Task.sleep(for: Self.linger)
                guard !Task.isCancelled else { return }
                self?.close(leaving: true)
            }
        } else if pendingScreenID == id {
            cancelPending()
        }
    }

    // MARK: Reordering

    /// Holding Command picks up a gauge. One app's two limits keep their places.
    func grab(at point: CGPoint) -> Bool {
        settle()
        let gauges = model.visibleGauges, width = state.content.width
        // Dials in two rows are reordered in Settings.
        guard isShown, !state.isGreeting, gauges.count > 1, DialGrid(count: Dial.make(gauges).count).rows.count == 1, let gauge = GlanceShell.gauge(atPanel: point, gauges: gauges, width: width),
              let from = gauges.firstIndex(where: { $0.id == gauge.id }) else { return false }
        let column = (width - 2 * GlanceView.padding) / CGFloat(gauges.count)
        state.drag = Reorder(gauges.map(\.id), lengths: gauges.map { _ in column }, from: from)
        return true
    }

    func drop() {
        guard let drag = state.drag else { return }
        drops &+= 1
        let token = drops
        guard presentsPanel, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return settle() }
        withAnimation(.reorder) { state.drag?.move(by: drag.rest) } completion: { [weak self] in
            if self?.drops == token { self?.settle() }
        }
    }

    /// Saves the new order, with every gauge already in its new place.
    private func settle() {
        guard let drag = state.drag else { return }
        drops &+= 1
        state.drag = nil
        model.moveProvider(drag.ids[drag.from], to: drag.ids[drag.target], grouped: Preferences.shared.groupsAccounts)
    }

    // MARK: Showing

    /// The panel that's open, or else the one on the display the glance would open on.
    var window: NSWindow? { activePanel ?? Self.pick().flatMap { panels[$0.id] } ?? panels.values.first }
    /// The display the glance is on, or else where it would open.
    var activeScreen: NSScreen? { activeScreenID.flatMap(Self.live) ?? Self.screen }
    var isShowingPanel: Bool { isShown }
    var isShowingGreeting: Bool { state.isGreeting }
    var isShowingAppKitGreeting: Bool { greetingView != nil }
    var isHostingSwiftUI: Bool { hasSwiftUIHost }
    var isOpen: Bool { state.isOpen }
    /// The panel and what's drawn in it, which have to agree.
    var heights: (panel: CGFloat, content: CGFloat) { (window?.frame.height ?? 0, state.content.height + state.notch.height) }

    func open() { open(on: nil) }

    /// On a display by ID, or with none where it already shows, or else where `screen` says.
    private func open(on requested: String?) {
        let found: (id: String, screen: NSScreen)?
        if let requested {
            found = panels[requested] == nil ? nil : Self.live(requested).map { (id: requested, screen: $0) }
        } else if isShown, let active = activeScreenID, let screen = Self.live(active) {
            found = (active, screen)
        } else {
            found = Self.pick()
        }
        guard let chosen = found else { return }
        let (id, screen) = chosen
        if isShown, activeScreenID != id { finishCloseImmediately() }
        let notch = screen.notchSize
        cancelPending()
        session &+= 1
        let token = session
        activeScreenID = id
        let panel = self.panel(for: id, on: screen)
        takeMouse(panel)
        // First, because it also brings the saved readings up to date, and they decide the size.
        model.refreshLimits()
        model.collectHistoryIfStale()
        let size = GlanceView.size(for: model.visibleGauges, notch: notch)
        let handoffFromOpenGreeting = greetingView != nil && state.isOpen
        if handoffFromOpenGreeting {
            // Keep the greeting frame for one run-loop turn so SwiftUI morphs out of it with no jump.
            state.notch = notch
            state.content = Greeting.size
            state.isGreeting = true
            state.isOpen = true
            place(size, notch: notch, on: screen)
            greetingView = nil
            panel.sensor.show(NSHostingView(rootView: GlanceShell(model: model, state: state)))
            hasSwiftUIHost = true
            isShown = true
        } else {
            state.isGreeting = false
            showSwiftUI(size, notch: notch, on: screen, in: panel)
        }
        // One turn of the run loop, so the first frame is the closed shape (or greeting) and the opening animates.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session == token else { return }
            if handoffFromOpenGreeting {
                self.state.isGreeting = false
                self.state.content = size
            }
            self.state.isOpen = true
            self.makeRoomForSentence(token)
        }
        if presentsPanel, Preferences.shared.movesPointer, screen.hasNotch { revealPointer(on: screen) }
    }

    private func place(_ content: CGSize, notch: CGSize, on screen: NSScreen) {
        shownSize = content
        activePanel?.setFrame(
            screen.topCentre(CGSize(width: content.width + 2 * GlanceShell.flare, height: content.height + notch.height)), display: false)
    }

    /// A reading that arrives while the glance is open can bring the first warning. The panel grows for
    /// it, but never shrinks under the pointer.
    private func makeRoomForSentence(_ token: Int) {
        guard session == token, state.isOpen, let id = activeScreenID, let screen = Self.live(id) else { return }
        let size = withObservationTracking { GlanceView.size(for: model.visibleGauges, notch: state.notch) } onChange: { [weak self] in
            Task { @MainActor in self?.makeRoomForSentence(token) }
        }
        guard size.width > state.content.width || size.height > state.content.height else { return }
        let grown = CGSize(width: max(size.width, state.content.width), height: max(size.height, state.content.height))
        place(grown, notch: state.notch, on: screen)
        state.content = grown
    }

    private func showSwiftUI(_ content: CGSize, notch: CGSize, on screen: NSScreen, in panel: NotchPanel) {
        state.notch = notch
        state.content = content
        place(content, notch: notch, on: screen)
        if !hasSwiftUIHost {
            greetingView = nil
            panel.sensor.show(NSHostingView(rootView: GlanceShell(model: model, state: state)))
            hasSwiftUIHost = true
        }
        isShown = true
    }

    /// Drops out of the notch for a moment, so it's clear that the app is running and where it lives.
    /// With a time, a window is on its way to become the greeting, and lands then, on its own display if it's watched.
    func greet(on preferredScreen: NSScreen? = nil, landing: CFTimeInterval? = nil, duration: Duration = .milliseconds(2200)) {
        guard !isShown, let found = Self.pick(preferring: preferredScreen) else { return }
        let (id, screen) = found
        let notch = screen.notchSize
        cancelPending()
        session &+= 1
        let token = session
        activeScreenID = id
        let panel = self.panel(for: id, on: screen)
        takeMouse(panel)
        state.isGreeting = true
        state.notch = notch
        state.content = Greeting.size
        let room = landing == nil ? 0 : GreetingPanelView.room
        place(CGSize(width: Greeting.size.width + 2 * room, height: Greeting.size.height + room), notch: notch, on: screen)
        let view = GreetingPanelView(gauges: model.visibleGauges, notch: notch, backingScale: screen.backingScaleFactor)
        greetingView = view
        panel.sensor.show(view)
        isShown = true
        if let landing {
            state.isOpen = true
            view.layoutSubtreeIfNeeded()
            view.land(at: landing)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session == token else { return }
                self.state.isOpen = true
                self.greetingView?.setOpen(true, animated: true)
            }
        }
        let wait = landing.map { .seconds(max($0 - CACurrentMediaTime(), 0)) + duration } ?? duration
        pending = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.close()
        }
    }

    /// The pointer is invisible behind the notch, so it slides down just far enough to be seen.
    /// Each step starts from where the pointer is, so moving it yourself still works.
    private func revealPointer(on screen: NSScreen) {
        let notch = screen.topCentre(screen.notchSize)
        guard let top = NSScreen.screens.first?.frame.maxY else { return }
        Task { [weak self] in
            // Let the glance start opening first.
            try? await Task.sleep(for: .milliseconds(40))
            for _ in 0..<40 {
                let at = NSEvent.mouseLocation
                let left = at.y - (notch.minY - 4)
                guard self?.state.isOpen == true, left > 0, at.x >= notch.minX, at.x <= notch.maxX else { break }
                // Quartz measures from the top of the main display.
                CGWarpMouseCursorPosition(CGPoint(x: at.x, y: top - at.y + max(left * 0.28, 1)))
                // Without this macOS ignores the mouse for a quarter of a second after a warp.
                CGAssociateMouseAndMouseCursorPosition(1)
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }

    /// The sensor gets the mouse again after a close that let it through.
    private func takeMouse(_ panel: NotchPanel) {
        isClosing = false
        panel.ignoresMouseEvents = false
    }

    /// `leaving` when the pointer has gone. What's under the panel gets the mouse at once then, the menu bar's icons among it.
    func close(leaving: Bool = false) {
        cancelPending()
        isClosing = isShown
        if leaving { activePanel?.ignoresMouseEvents = true }
        settle()
        session &+= 1
        state.isOpen = false
        state.hover = .none
        state.pointed = nil
        activePanel?.sensor.toolTip = nil
        greetingView?.setOpen(false, animated: true)
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.closing)
            guard !Task.isCancelled else { return }
            self?.tearDown()
        }
    }

    /// Back in the notch at once, without the animation: its display went, or the pointer went to another one.
    private func finishCloseImmediately() {
        guard isShown else { return }
        cancelPending()
        settle()
        session &+= 1
        state.isOpen = false
        state.hover = .none
        state.pointed = nil
        tearDown()
    }

    private func tearDown() {
        isShown = false
        hasSwiftUIHost = false
        greetingView = nil
        state.isGreeting = false
        // While it let the mouse through, nothing said whether the pointer came back.
        let returned = activePanel?.ignoresMouseEvents == true ? activeScreenID.flatMap { isOnNotch($0) ? $0 : nil } : nil
        if let id = activeScreenID, let panel = panels[id] {
            panel.sensor.toolTip = nil
            panel.sensor.show(nil)
            if let screen = Self.live(id) { placeClosed(panel, on: screen) }
            takeMouse(panel)
        }
        isClosing = false
        activeScreenID = nil
        malloc_zone_pressure_relief(nil, 0)
        onClosed()
        if let returned { pointerEntered(on: returned) }
    }

    private func placeClosed(_ panel: NotchPanel, on screen: NSScreen) { panel.setFrame(Self.closedFrame(on: screen), display: true) }

    /// Without a notch, a thin strip at the very top does the same job and covers nothing.
    private static func closedFrame(on screen: NSScreen) -> CGRect {
        screen.topCentre(screen.hasNotch ? screen.notchSize : CGSize(width: 200, height: 3))
    }

    /// Where the greeting is once it's open on a display, without the curves at its top corners.
    static func greetingFrame(on screen: NSScreen) -> CGRect {
        screen.topCentre(CGSize(width: Greeting.size.width, height: Greeting.size.height + screen.notchSize.height))
    }

    /// Where the greeting opens when nothing says where.
    static var greetingFrame: CGRect? { screen.map(greetingFrame(on:)) }

    /// Where the greeting opens for a window on its way there.
    func greetingFrame(for preferredScreen: NSScreen?) -> CGRect? { Self.screen(preferring: preferredScreen).map(Self.greetingFrame(on:)) }

    /// The chosen display, or with every display watched the pointer's, or else the one with the notch.
    static var screen: NSScreen? { screen(preferring: nil) }

    /// Like `screen`, but a window's own display comes before the pointer's.
    static func screen(preferring windowScreen: NSScreen? = nil) -> NSScreen? { pick(preferring: windowScreen)?.screen }
}

@MainActor @Observable
final class GlanceState {
    var updates: Updates?
    var isOpen = false
    var notch = CGSize.zero
    /// The size of what's inside, below the notch.
    var content = CGSize.zero
    /// Saying hello after launch instead of showing the glance.
    var isGreeting = false
    var hover = GlanceHover.none
    var pointed: Dial.ID?
    /// The gauge being dragged to another place.
    var drag: Reorder?
}

/// The black shape that grows out of the notch, with the glance inside.
struct GlanceShell: View {
    /// How far the top corners curve outwards to meet the screen edge.
    static let flare: CGFloat = 8

    /// What it grows from: the notch, or the top edge of a display without one, where a closed shape would show.
    static func closed(_ notch: CGSize) -> CGSize { CGSize(width: notch.width, height: notch.height > 12 ? notch.height : 0) }

    /// Which gauge is at a point measured from the open panel's bottom left.
    static func gauge(atPanel point: CGPoint, count: Int, width: CGFloat = GlanceView.width) -> Int? {
        GlanceView.gauge(at: CGPoint(x: point.x - flare, y: point.y), count: count, width: width)
    }

    static func gauge(atPanel point: CGPoint, gauges: [Gauge], width: CGFloat? = nil) -> Gauge? {
        GlanceView.gauge(at: CGPoint(x: point.x - flare, y: point.y), gauges: gauges, width: width)
    }

    static func pointed(atPanel point: CGPoint, gauges: [Gauge], width: CGFloat? = nil) -> Dial.ID? {
        GlanceView.pointed(at: CGPoint(x: point.x - flare, y: point.y), gauges: gauges, width: width)
    }

    var model: UsageModel
    var state: GlanceState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let open = CGSize(width: state.content.width, height: state.content.height + state.notch.height)
        let size = state.isOpen ? open : Self.closed(state.notch)
        let corner: CGFloat = !state.isOpen ? 10 : state.isGreeting ? 22 : state.content.width < GlanceView.width ? 24 : 26
        let shape = NotchShape(flare: Self.flare, radius: corner)
        Group {
            if state.isGreeting {
                Greeting(gauges: model.visibleGauges, notchHeight: state.notch.height, isOpen: state.isOpen)
                    // Gone at once when the glance takes over, so the two never overlap.
                    .transition(.identity)
            } else {
                GlanceView(
                    gauges: model.visibleGauges, layout: Preferences.shared.layout, notchHeight: state.notch.height,
                    isOpen: state.isOpen, travel: (open.width - Self.closed(state.notch).width) / 2, hover: state.hover, pointed: state.pointed, drag: { state.drag }, width: state.content.width, height: state.content.height,
                    hasNews: state.updates?.hasNews ?? false)
            }
        }
            .opacity(state.isOpen ? 1 : 0)
            .frame(width: size.width + 2 * Self.flare, height: size.height, alignment: .top)
            .clipShape(shape)
            .background { shape.fill(.black) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(reduceMotion ? .easeOut(duration: 0.1) : .timingCurve(0.2, 0.9, 0.25, 1, duration: state.isOpen ? 0.2 : 0.15), value: state.isOpen)
            .animation(reduceMotion ? nil : .timingCurve(0.2, 0.9, 0.25, 1, duration: 0.2), value: state.isGreeting)
            .animation(reduceMotion ? nil : .timingCurve(0.2, 0.9, 0.25, 1, duration: 0.2), value: state.content)
            .ignoresSafeArea()
    }
}

struct NotchShape: Shape {
    var flare: CGFloat
    var radius: CGFloat
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        Path(Self.cgPath(in: rect, flare: flare, radius: radius))
    }

    /// The same notch silhouette in top-left-origin coordinates (`CGPath` directly, without SwiftUI).
    static func cgPath(in rect: CGRect, flare: CGFloat, radius: CGFloat) -> CGPath {
        let left = rect.minX + flare, right = rect.maxX - flare
        // Coming out of a display's top edge it's shorter than its own corners, which then shrink to fit. They never
        // quite vanish, so every size has the same parts and Core Animation can go from one to another.
        let height = max(rect.height, 0.01), bottom = rect.minY + height
        let flare = min(flare, height / 2), radius = min(radius, height - flare)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: left, y: rect.minY + flare), control: CGPoint(x: left, y: rect.minY))
        p.addArc(tangent1End: CGPoint(x: left, y: bottom), tangent2End: CGPoint(x: right, y: bottom), radius: radius)
        p.addArc(tangent1End: CGPoint(x: right, y: bottom), tangent2End: CGPoint(x: right, y: rect.minY), radius: radius)
        p.addLine(to: CGPoint(x: right, y: rect.minY + flare))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: right, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

/// A window that floats over the menu bar on every space and never takes focus.
private final class NotchPanel: NSPanel {
    let sensor = SensorView()

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 8)
        collectionBehavior = [.fullScreenAuxiliary, .stationary, .canJoinAllSpaces, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        contentView = sensor
    }

    override var canBecomeKey: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Reports the pointer arriving, leaving, clicking, and dragging while Command is held.
private final class SensorView: NSView {
    var onEnter: () -> Void = {}
    var onExit: () -> Void = {}
    /// Points are measured from the bottom left.
    var onMove: (CGPoint) -> Void = { _ in }
    var onClick: (CGPoint) -> Void = { _ in }
    /// Whether there's something to drag at a point.
    var onGrab: (CGPoint) -> Bool = { _ in false }
    var onDrag: (CGFloat) -> Void = { _ in }
    var onDrop: () -> Void = {}
    var makeMenu: () -> NSMenu = { NSMenu() }
    private var held: CGPoint?
    private var isDragging = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Barely there, so the window server counts the window as something the pointer can be over.
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.01).cgColor
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ view: NSView?) {
        subviews.forEach { $0.removeFromSuperview() }
        guard let view else { return }
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { onEnter() }
    override func mouseExited(with event: NSEvent) { onExit() }
    override func mouseMoved(with event: NSEvent) { onMove(event.locationInWindow) }
    override func mouseDown(with event: NSEvent) {
        (held, isDragging) = (event.modifierFlags.contains(.command) ? event.locationInWindow : nil, false)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let held else { return }
        let distance = event.locationInWindow.x - held.x
        if isDragging { return onDrag(distance) }
        guard abs(distance) > 3, onGrab(held) else { return }
        // From here on, so it doesn't jump by what it took to notice.
        (self.held, isDragging) = (event.locationInWindow, true)
    }
    override func mouseUp(with event: NSEvent) {
        if isDragging {
            isDragging = false
            onDrop()
            // macOS doesn't say that the pointer left during a drag.
            if !bounds.contains(event.locationInWindow) { onExit() }
            return
        }
        // Letting go outside takes the click back, like any button.
        if bounds.contains(event.locationInWindow) { onClick(event.locationInWindow) }
    }
    override func menu(for event: NSEvent) -> NSMenu? { makeMenu() }
}

extension NSScreen {
    var hasNotch: Bool { safeAreaInsets.top > 0 && auxiliaryTopLeftArea != nil }

    /// The notch, or a size like it on displays without one.
    var notchSize: CGSize {
        guard hasNotch, let left = auxiliaryTopLeftArea, let right = auxiliaryTopRightArea else {
            return CGSize(width: 185, height: 6)
        }
        return CGSize(width: frame.width - left.width - right.width, height: safeAreaInsets.top)
    }

    func topCentre(_ size: CGSize) -> NSRect {
        NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height, width: size.width, height: size.height)
    }
}
