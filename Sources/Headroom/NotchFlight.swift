import AppKit

/// A picture of a window that shrinks into the notch, to show where the app lives. Its top goes a moment ahead of the
/// rest, like a window going into the Dock, and what's on it blurs so there's nothing to read on the way.
@MainActor
final class NotchFlight {
    private let stage: NSWindow
    private let strips: [CALayer]
    private let blurred: [CGImage?]
    private let start: CGRect, end: CGRect
    static let duration = 0.4
    /// How long after the top the bottom sets off, as a share of all of it.
    static let lag = 0.12

    /// Nothing for people who ask macOS for less motion.
    init?(of window: NSWindow, to notch: CGRect) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let view = window.contentView?.superview ?? window.contentView,
              let picture = Self.picture(of: view) else { return nil }
        let area = window.frame.union(notch)
        start = window.frame.offsetBy(dx: -area.minX, dy: -area.minY)
        end = notch.offsetBy(dx: -area.minX, dy: -area.minY)
        let strips = Self.strips(of: picture, in: start)
        self.strips = strips
        blurred = Self.blurred(picture).map { Self.slices(of: $0, strips.count) } ?? []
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
            let frames = (0...steps).map { Self.frames(strips.count, from: start, to: end, at: Double($0) / Double(steps), scale: stage.backingScaleFactor) }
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
                guard let blur = blurred.indices.contains(index) ? blurred[index] : nil else { continue }
                let fade = CABasicAnimation(keyPath: "contents")
                fade.fromValue = strip.contents
                fade.toValue = blur
                fade.duration = Self.duration * 0.3
                strip.add(fade, forKey: "contents")
                strip.contents = blur
            }
            CATransaction.commit()
        }
    }

    /// Where each strip is, from the top one down, at a time from 0 to 1. Neighbours share an edge on a whole pixel, or
    /// what's behind would show between them.
    static func frames(_ count: Int, from start: CGRect, to end: CGRect, at time: Double, scale: CGFloat) -> [CGRect] {
        func edge(_ place: Double) -> (y: CGFloat, left: CGFloat, right: CGFloat) {
            let eased = ease(min(max((time - lag * place) / (1 - lag), 0), 1))
            func between(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * eased }
            return ((between(start.maxY - start.height * place, end.maxY - end.height * place) * scale).rounded() / scale, between(start.minX, end.minX), between(start.maxX, end.maxX))
        }
        return (0..<count).map { index in
            let top = edge(Double(index) / Double(count)), bottom = edge(Double(index + 1) / Double(count))
            let left = (top.left + bottom.left) / 2, right = (top.right + bottom.right) / 2
            return CGRect(x: left, y: bottom.y, width: right - left, height: top.y - bottom.y)
        }
    }

    /// Slow to start and slower to arrive: a curve from (0, 0) to (1, 1) pulled towards (0.6, 0) and (0.3, 1).
    static func ease(_ time: Double) -> CGFloat {
        guard time > 0, time < 1 else { return time <= 0 ? 0 : 1 }
        var low = 0.0, high = 1.0
        for _ in 0..<24 {
            let s = (low + high) / 2, rest = 1 - s
            if 3 * rest * rest * s * 0.6 + 3 * rest * s * s * 0.3 + s * s * s < time { low = s } else { high = s }
        }
        return CGFloat(3 * (1 - low) * low * low + low * low * low)
    }

    /// Three points each, so its sides look like curves.
    static func strips(of picture: CGImage, in frame: CGRect) -> [CALayer] {
        let count = max(Int(frame.height / 3), 1)
        return zip(frames(count, from: frame, to: frame, at: 0, scale: 1), slices(of: picture, count)).map { frame, slice in
            let strip = CALayer()
            strip.contents = slice
            // A soft edge between two strips would show as a line.
            strip.edgeAntialiasingMask = [.layerLeftEdge, .layerRightEdge]
            strip.frame = frame
            return strip
        }
    }

    static func slices(of picture: CGImage, _ count: Int) -> [CGImage?] {
        (0..<count).map { index in
            let top = index * picture.height / count, bottom = (index + 1) * picture.height / count
            return picture.cropping(to: CGRect(x: 0, y: top, width: picture.width, height: bottom - top))
        }
    }

    /// Made tiny, stretched back a step at a time so it's smooth, and dimmed. It's only seen moving, so that's blur enough.
    static func blurred(_ picture: CGImage) -> CGImage? {
        var soft = picture
        for width in [36, 54, 80, 120, 240] {
            let size = CGSize(width: width, height: max(width * picture.height / picture.width, 1))
            guard let context = canvas(size) else { return nil }
            context.draw(soft, in: CGRect(origin: .zero, size: size))
            guard let next = context.makeImage() else { return nil }
            soft = next
        }
        let area = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
        guard let context = canvas(area.size) else { return nil }
        // On top of the sharp one, to keep its shape.
        context.draw(picture, in: area)
        context.setBlendMode(.sourceAtop)
        context.draw(soft, in: area)
        context.setFillColor(CGColor(gray: 0, alpha: 0.4))
        context.fill(area)
        return context.makeImage()
    }

    private static func canvas(_ size: CGSize) -> CGContext? {
        let context = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.interpolationQuality = .high
        return context
    }

    /// With the window's round corners.
    static func picture(of view: NSView) -> CGImage? {
        guard let drawn = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: drawn)
        guard let image = drawn.cgImage, let context = canvas(CGSize(width: image.width, height: image.height)) else { return nil }
        let area = CGRect(x: 0, y: 0, width: image.width, height: image.height), radius = 10 * CGFloat(image.width) / max(view.bounds.width, 1)
        context.addPath(CGPath(roundedRect: area, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        context.setFillColor(.black)
        context.fill(area)
        context.draw(image, in: area)
        return context.makeImage()
    }
}
