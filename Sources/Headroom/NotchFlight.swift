import AppKit

/// A picture of a window that pours into the notch, to show where the app lives. Its top narrows and rises first and
/// the rest follows, like a window going into the Dock.
@MainActor
final class NotchFlight {
    private let stage: NSWindow
    private let strips: [CALayer]
    private let start: CGRect, end: CGRect
    static let duration = 0.5

    /// Nothing for people who ask macOS for less motion.
    init?(of window: NSWindow, to notch: CGRect) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let view = window.contentView?.superview ?? window.contentView,
              let picture = Self.picture(of: view) else { return nil }
        let area = window.frame.union(notch)
        start = window.frame.offsetBy(dx: -area.minX, dy: -area.minY)
        end = notch.offsetBy(dx: -area.minX, dy: -area.minY)
        strips = Self.strips(of: picture, in: start)
        stage = NSPanel(contentRect: area, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        stage.isReleasedWhenClosed = false
        stage.level = .statusBar
        stage.isOpaque = false
        stage.backgroundColor = .clear
        stage.ignoresMouseEvents = true
        stage.animationBehavior = .none
        let root = NSView(frame: CGRect(origin: .zero, size: area.size))
        root.wantsLayer = true
        stage.contentView = root
        strips.forEach { root.layer?.addSublayer($0) }
        stage.orderFrontRegardless()
    }

    func start(closing window: NSWindow, _ done: @escaping @MainActor () -> Void) {
        // A turn of the run loop, so the picture is there before the window goes.
        DispatchQueue.main.async { [self] in
            window.close()
            // One for each frame of a 120 Hz display, and none in between: those would fall between pixels.
            let steps = 60
            let frames = (0...steps).map { Self.frames(strips.count, from: start, to: end, at: Double($0) / Double(steps)) }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { MainActor.assumeIsolated { self.stage.close(); done() } }
            for (index, strip) in strips.enumerated() {
                let place = CAKeyframeAnimation(keyPath: "position"), size = CAKeyframeAnimation(keyPath: "bounds")
                place.values = frames.map { CGPoint(x: $0[index].midX, y: $0[index].midY) }
                size.values = frames.map { CGRect(origin: .zero, size: $0[index].size) }
                for animation in [place, size] {
                    animation.duration = Self.duration
                    animation.calculationMode = .discrete
                    strip.add(animation, forKey: animation.keyPath)
                }
                strip.frame = frames[steps][index]
            }
            CATransaction.commit()
        }
    }

    /// Where each strip is, from the top one down, at a time from 0 to 1. Neighbours share an edge on a whole pixel, or
    /// what's behind would show between them.
    static func frames(_ count: Int, from start: CGRect, to end: CGRect, at time: Double) -> [CGRect] {
        // How long after the top the bottom sets off.
        let lag = 0.35
        func edge(_ place: Double) -> (y: CGFloat, left: CGFloat, right: CGFloat) {
            let t = min(max((time - lag * place) / (1 - lag), 0), 1), eased = t * t * (3 - 2 * t)
            func between(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * eased }
            return ((between(start.maxY - start.height * place, end.maxY - end.height * place) * 2).rounded() / 2, between(start.minX, end.minX), between(start.maxX, end.maxX))
        }
        return (0..<count).map { index in
            let top = edge(Double(index) / Double(count)), bottom = edge(Double(index + 1) / Double(count))
            let left = (top.left + bottom.left) / 2, right = (top.right + bottom.right) / 2
            return CGRect(x: left, y: bottom.y, width: right - left, height: top.y - bottom.y)
        }
    }

    /// Three points each, so its sides look like curves.
    static func strips(of picture: CGImage, in frame: CGRect) -> [CALayer] {
        let count = max(Int(frame.height / 3), 1)
        return frames(count, from: frame, to: frame, at: 0).enumerated().map { index, frame in
            let strip = CALayer()
            let top = index * picture.height / count, bottom = (index + 1) * picture.height / count
            strip.contents = picture.cropping(to: CGRect(x: 0, y: top, width: picture.width, height: bottom - top))
            // A soft edge between two strips would show as a line.
            strip.edgeAntialiasingMask = [.layerLeftEdge, .layerRightEdge]
            strip.frame = frame
            return strip
        }
    }

    /// With the window's round corners.
    static func picture(of view: NSView) -> CGImage? {
        guard let drawn = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: drawn)
        guard let image = drawn.cgImage, let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let area = CGRect(x: 0, y: 0, width: image.width, height: image.height), radius = 10 * CGFloat(image.width) / max(view.bounds.width, 1)
        context.addPath(CGPath(roundedRect: area, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        context.setFillColor(.black)
        context.fill(area)
        context.draw(image, in: area)
        return context.makeImage()
    }
}
