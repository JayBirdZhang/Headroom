import AppKit

/// A picture of a window that shrinks into the notch, to show where the app lives.
@MainActor
final class NotchFlight {
    private let stage: NSWindow
    private let picture = CALayer()
    private let end: CGRect

    /// Nothing for people who ask macOS for less motion.
    init?(of window: NSWindow, to notch: CGRect) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let view = window.contentView?.superview ?? window.contentView,
              let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: image)
        let area = window.frame.union(notch)
        stage = NSPanel(contentRect: area, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        stage.isReleasedWhenClosed = false
        stage.level = .statusBar
        stage.isOpaque = false
        stage.backgroundColor = .clear
        stage.ignoresMouseEvents = true
        stage.animationBehavior = .none
        end = notch.offsetBy(dx: -area.minX, dy: -area.minY)
        let root = NSView(frame: CGRect(origin: .zero, size: area.size))
        root.wantsLayer = true
        stage.contentView = root
        picture.contents = image.cgImage
        picture.backgroundColor = .black
        picture.cornerRadius = 10
        picture.masksToBounds = true
        picture.frame = window.frame.offsetBy(dx: -area.minX, dy: -area.minY)
        root.layer?.addSublayer(picture)
        stage.orderFrontRegardless()
    }

    func start(closing window: NSWindow, _ done: @escaping @MainActor () -> Void) {
        // A turn of the run loop, so the picture is there before the window goes.
        DispatchQueue.main.async { [self] in
            window.close()
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.42)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.6, 0, 0.3, 1))
            CATransaction.setCompletionBlock { MainActor.assumeIsolated { self.stage.close(); done() } }
            picture.frame = end
            CATransaction.commit()
        }
    }
}
