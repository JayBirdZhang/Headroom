import AppKit
import Darwin
import SwiftUI

/// Watches the notch and opens the glance under it.
///
/// Closed, this is one empty window the size of the notch with a tracking area, so macOS tells us
/// when the pointer arrives and nothing runs in between. The SwiftUI views exist only while open.
@MainActor
final class NotchController {
    private let panel = NotchPanel()
    private let model: UsageModel
    private let state = GlanceState()
    private let presentsPanel: Bool
    private var pending: Task<Void, Never>?
    private var isShown = false
    private var hasSwiftUIHost = false
    private var greetingView: GreetingPanelView?
    private var session = 0
    private var drops = 0
    /// Called once the notch is back to its own size.
    var onClosed: () -> Void = {}

    /// Long enough that a pointer crossing to a menu doesn't open it.
    private static let dwell = Duration.milliseconds(70)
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
        panel.sensor.onEnter = { [weak self] in self?.pointerEntered() }
        panel.sensor.onExit = { [weak self] in self?.pointerLeft() }
        panel.sensor.onMove = { [weak self] point in
            guard let self, isShown, !state.isGreeting else { return }
            let hover = target(at: point)
            if state.hover != hover {
                state.hover = hover
                panel.sensor.toolTip = tooltip(for: hover)
            }
            let pointed = GlanceShell.pointed(atPanel: point, gauges: model.visibleGauges, width: state.content.width)
            if state.pointed != pointed { state.pointed = pointed }
        }
        panel.sensor.onClick = { [weak self] point in
            guard let self, isShown else { return }
            let target = state.isGreeting ? .dashboard : target(at: point)
            close()
            switch target {
            case .settings: openSettings()
            case .quit: quit()
            case .dashboard, .none: openDashboard()
            }
        }
        panel.sensor.onGrab = { [weak self] in self?.grab(at: $0) == true }
        panel.sensor.onDrag = { [weak self] in self?.state.drag?.move(by: $0) }
        panel.sensor.onDrop = { [weak self] in self?.drop() }
        panel.sensor.makeMenu = menu
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.placeClosed() } }
        placeClosed()
        if present { panel.orderFrontRegardless() }
    }

    /// The views never get the mouse, so this decides what a point in the panel means.
    private func target(at point: CGPoint) -> GlanceHover {
        let gauges = model.visibleGauges
        let target = GlanceView.target(
            at: CGPoint(x: panel.frame.width - GlanceShell.flare - point.x, y: panel.frame.height - point.y),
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

    private func pointerEntered() {
        pending?.cancel()
        guard !state.isOpen || state.isGreeting else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.dwell)
            guard !Task.isCancelled else { return }
            self?.open()
        }
    }

    // MARK: Reordering

    /// Holding Command picks up a gauge. One app's two limits keep their places.
    func grab(at point: CGPoint) -> Bool {
        settle()
        let gauges = model.visibleGauges, width = state.content.width
        // Small dials in two rows are reordered in Settings.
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
        model.moveProvider(drag.ids[drag.from], to: drag.ids[drag.target])
    }

    private func pointerLeft() {
        pending?.cancel()
        guard isShown else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.linger)
            guard !Task.isCancelled else { return }
            self?.close()
        }
    }

    var window: NSWindow? { panel }
    var isShowingPanel: Bool { isShown }
    var isShowingGreeting: Bool { state.isGreeting }
    var isShowingAppKitGreeting: Bool { greetingView != nil }
    var isHostingSwiftUI: Bool { hasSwiftUIHost }
    var isOpen: Bool { state.isOpen }
    /// The panel and what's drawn in it, which have to agree.
    var heights: (panel: CGFloat, content: CGFloat) { (panel.frame.height, state.content.height + state.notch.height) }

    func open() {
        guard let screen = Self.screen else { return }
        let notch = screen.notchSize
        pending?.cancel()
        session &+= 1
        let token = session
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
            showSwiftUI(size, notch: notch, on: screen)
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
        panel.setFrame(screen.topCentre(CGSize(width: content.width + 2 * GlanceShell.flare, height: content.height + notch.height)), display: false)
    }

    /// A reading that arrives while the glance is open can bring the first warning. The panel grows for
    /// it, but never shrinks under the pointer.
    private func makeRoomForSentence(_ token: Int) {
        guard session == token, state.isOpen, let screen = Self.screen else { return }
        let size = withObservationTracking { GlanceView.size(for: model.visibleGauges, notch: state.notch) } onChange: { [weak self] in
            Task { @MainActor in self?.makeRoomForSentence(token) }
        }
        guard size.height > state.content.height else { return }
        place(size, notch: state.notch, on: screen)
        state.content = size
    }

    private func showSwiftUI(_ content: CGSize, notch: CGSize, on screen: NSScreen) {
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
    /// With a time, a window is on its way to become the greeting, and lands then.
    func greet(landing: CFTimeInterval? = nil, duration: Duration = .milliseconds(2200)) {
        guard !isShown, let screen = Self.screen else { return }
        let notch = screen.notchSize
        pending?.cancel()
        session &+= 1
        let token = session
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

    func close() {
        pending?.cancel()
        settle()
        session &+= 1
        state.isOpen = false
        state.hover = .none
        state.pointed = nil
        panel.sensor.toolTip = nil
        greetingView?.setOpen(false, animated: true)
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.closing)
            guard !Task.isCancelled, let self else { return }
            isShown = false
            hasSwiftUIHost = false
            greetingView = nil
            state.isGreeting = false
            panel.sensor.show(nil)
            placeClosed()
            malloc_zone_pressure_relief(nil, 0)
            onClosed()
        }
    }

    private func placeClosed() {
        guard !isShown, let screen = Self.screen else { return }
        // Without a notch, a thin strip at the very top does the same job and covers nothing.
        let size = screen.hasNotch ? screen.notchSize : CGSize(width: 200, height: 3)
        panel.setFrame(screen.topCentre(size), display: true)
    }

    /// Where the greeting is once it's open, without the curves at its top corners.
    static var greetingFrame: CGRect? {
        screen.map { $0.topCentre(CGSize(width: Greeting.size.width, height: Greeting.size.height + $0.notchSize.height)) }
    }

    /// The built-in display if it has a notch, otherwise the one with the menu bar.
    static var screen: NSScreen? { NSScreen.screens.first(where: \.hasNotch) ?? NSScreen.screens.first }
}

@MainActor @Observable
final class GlanceState {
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
                    isOpen: state.isOpen, hover: state.hover, pointed: state.pointed, drag: { state.drag }, width: state.content.width, height: state.content.height)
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
