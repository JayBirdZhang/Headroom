import AppKit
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
    private var pending: Task<Void, Never>?
    private var isShown = false

    /// Long enough that a pointer crossing to a menu doesn't open it.
    private static let dwell = Duration.milliseconds(70)
    private static let linger = Duration.milliseconds(160)
    private static let closing = Duration.milliseconds(180)

    init(model: UsageModel, openDashboard: @escaping () -> Void, openSettings: @escaping () -> Void, menu: @escaping () -> NSMenu) {
        self.model = model
        panel.sensor.onEnter = { [weak self] in self?.pointerEntered() }
        panel.sensor.onExit = { [weak self] in self?.pointerLeft() }
        panel.sensor.onMove = { [weak self] point in
            guard let self, isShown, !state.isGreeting else { return }
            let hover = target(at: point)
            if state.hover != hover { state.hover = hover }
            let gauge = gauge(at: point)
            if state.pointed != gauge { state.pointed = gauge }
        }
        panel.sensor.onClick = { [weak self] point in
            guard let self, isShown else { return }
            let isGear = !state.isGreeting && target(at: point) == .settings
            close()
            isGear ? openSettings() : openDashboard()
        }
        panel.sensor.makeMenu = menu
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.placeClosed() } }
        placeClosed()
        panel.orderFrontRegardless()
    }

    /// The views never get the mouse, so this decides what a point in the panel means. The gear is the
    /// one exception; a click anywhere else opens the dashboard.
    private func target(at point: CGPoint) -> GlanceHover {
        var gear = GlanceView.gear
        gear.origin.x = panel.frame.width - GlanceShell.flare - gear.maxX
        return gear.insetBy(dx: -4, dy: -6).contains(point) ? .settings : .dashboard
    }

    private func gauge(at point: CGPoint) -> Gauge.ID? {
        let gauges = model.visibleGauges
        return GlanceShell.gauge(atPanel: point, count: gauges.count).map { gauges[$0].id }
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

    private func pointerLeft() {
        pending?.cancel()
        guard isShown else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.linger)
            guard !Task.isCancelled else { return }
            self?.close()
        }
    }

    private func open() {
        guard let screen = Self.screen else { return }
        let notch = screen.notchSize
        // Arriving during the greeting grows it into the glance.
        if !isShown || state.isGreeting {
            state.isGreeting = false
            show(GlanceView.size, notch: notch, on: screen)
        }
        model.refreshLimits()
        model.collectHistoryIfStale()
        // One turn of the run loop, so the first frame is the closed shape and the opening animates.
        DispatchQueue.main.async { self.state.isOpen = true }
        if Preferences.shared.movesPointer, screen.hasNotch { revealPointer(on: screen) }
    }

    private func show(_ content: CGSize, notch: CGSize, on screen: NSScreen) {
        state.notch = notch
        state.content = content
        panel.setFrame(screen.topCentre(CGSize(width: content.width + 2 * GlanceShell.flare, height: content.height + notch.height)), display: false)
        if !isShown { panel.sensor.show(NSHostingView(rootView: GlanceShell(model: model, state: state))) }
        isShown = true
    }

    /// Drops out of the notch for a moment, so it's clear that the app is running and where it lives.
    func greet() {
        guard !isShown, let screen = Self.screen else { return }
        state.isGreeting = true
        show(Greeting.size, notch: screen.notchSize, on: screen)
        DispatchQueue.main.async { self.state.isOpen = true }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2200))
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

    private func close() {
        pending?.cancel()
        state.isOpen = false
        state.hover = .none
        state.pointed = nil
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.closing)
            guard !Task.isCancelled, let self else { return }
            isShown = false
            state.isGreeting = false
            panel.sensor.show(nil)
            placeClosed()
        }
    }

    private func placeClosed() {
        guard !isShown, let screen = Self.screen else { return }
        // Without a notch, a thin strip at the very top does the same job and covers nothing.
        let size = screen.hasNotch ? screen.notchSize : CGSize(width: 200, height: 3)
        panel.setFrame(screen.topCentre(size), display: true)
    }

    /// The built-in display if it has a notch, otherwise the one with the menu bar.
    private static var screen: NSScreen? { NSScreen.screens.first(where: \.hasNotch) ?? NSScreen.screens.first }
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
    var pointed: Gauge.ID?
}

/// The black shape that grows out of the notch, with the glance inside.
struct GlanceShell: View {
    /// How far the top corners curve outwards to meet the screen edge.
    static let flare: CGFloat = 8

    /// Which gauge is at a point measured from the open panel's bottom left.
    static func gauge(atPanel point: CGPoint, count: Int) -> Int? {
        GlanceView.gauge(at: CGPoint(x: point.x - flare, y: GlanceView.size.height - point.y), count: count)
    }

    var model: UsageModel
    var state: GlanceState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let open = CGSize(width: state.content.width, height: state.content.height + state.notch.height)
        let size = state.isOpen ? open : state.notch
        let shape = NotchShape(flare: Self.flare, radius: !state.isOpen ? 10 : state.isGreeting ? 22 : 30)
        Group {
            if state.isGreeting {
                Greeting(gauges: model.visibleGauges, notchHeight: state.notch.height, isOpen: state.isOpen)
                    // Gone at once when the glance takes over, so the two never overlap.
                    .transition(.identity)
            } else {
                GlanceView(
                    gauges: model.visibleGauges, layout: Preferences.shared.layout, notchHeight: state.notch.height,
                    isOpen: state.isOpen, hover: state.hover, pointed: state.pointed)
            }
        }
            .opacity(state.isOpen ? 1 : 0)
            .frame(width: size.width + 2 * Self.flare, height: size.height, alignment: .top)
            .clearOfDots()
            .clipShape(shape)
            .background { Backdrop(shape: shape, quiet: state.notch.height, full: CGSize(width: open.width + 2 * Self.flare, height: open.height)) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(reduceMotion ? .easeOut(duration: 0.1) : .timingCurve(0.2, 0.9, 0.25, 1, duration: state.isOpen ? 0.2 : 0.15), value: state.isOpen)
            .animation(reduceMotion ? nil : .timingCurve(0.2, 0.9, 0.25, 1, duration: 0.2), value: state.isGreeting)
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
        let left = rect.minX + flare, right = rect.maxX - flare
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: left, y: rect.minY + flare), control: CGPoint(x: left, y: rect.minY))
        p.addArc(tangent1End: CGPoint(x: left, y: rect.maxY), tangent2End: CGPoint(x: right, y: rect.maxY), radius: radius)
        p.addArc(tangent1End: CGPoint(x: right, y: rect.maxY), tangent2End: CGPoint(x: right, y: rect.minY), radius: radius)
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

/// Reports the pointer arriving, leaving and clicking.
private final class SensorView: NSView {
    var onEnter: () -> Void = {}
    var onExit: () -> Void = {}
    /// Points are measured from the bottom left.
    var onMove: (CGPoint) -> Void = { _ in }
    var onClick: (CGPoint) -> Void = { _ in }
    var makeMenu: () -> NSMenu = { NSMenu() }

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
    override func mouseUp(with event: NSEvent) {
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
