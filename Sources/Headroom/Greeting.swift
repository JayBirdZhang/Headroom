import AppKit
import QuartzCore
import SwiftUI

/// One line under the notch, for two seconds after launch: the app is on, and here's what it knows.
struct Greeting: View {
    var gauges: [Gauge]
    var notchHeight: CGFloat
    var isOpen: Bool

    static let size = CGSize(width: 264, height: 46)
    static let rows = 6

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Headroom is on").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Text("Point at the notch").font(.system(size: 11)).foregroundStyle(Surface.secondary)
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                ForEach(gauges) { gauge in
                    Levels(level: isOpen ? Double(gauge.fiveHour.lit(of: Self.rows)) : 0, color: gauge.colors(week: false)[0].0)
                        .frame(width: 14)
                }
            }
            .frame(height: 28)
            // A beat after the panel, so the eye is there when they light.
            .animation(.linear(duration: 0.35).delay(0.25), value: isOpen)
        }
        .lineLimit(1)
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .frame(width: Self.size.width, height: Self.size.height)
        .padding(.top, notchHeight)
        .accessibilityElement(children: .combine)
    }

    private struct Levels: View, Animatable {
        var level: Double
        var color: Color
        nonisolated var animatableData: Double {
            get { level }
            set { level = newValue }
        }

        var body: some View {
            let unlit = Surface.unlit
            Canvas { context, size in
                let step = (size.height + 1.5) / CGFloat(Greeting.rows)
                for i in 0..<Greeting.rows {
                    let row = CGRect(x: 0, y: size.height + 1.5 - CGFloat(i + 1) * step, width: size.width, height: step - 1.5)
                    context.fill(Path(tile: row), with: .color(level >= Double(i) + 0.5 ? color : unlit))
                }
            }
        }
    }
}

/// Pure AppKit + CoreAnimation launch greeting. Renders the exact same visual as `GlanceShell`
/// in greeting mode without instantiating SwiftUI at launch.
@MainActor
final class GreetingPanelView: NSView {
    private static let titleText = "Headroom is on"
    private static let subtitleText = "Point at the notch"
    private static let horizontalPadding: CGFloat = 20
    private static let bottomPadding: CGFloat = 8
    private static let columnWidth: CGFloat = 14
    private static let columnSpacing: CGFloat = 4
    private static let levelsHeight: CGFloat = 28
    private static let rowGap: CGFloat = 1.5
    private static let closedRadius: CGFloat = 10
    private static let openRadius: CGFloat = 22
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let blackColor = CGColor(colorSpace: sRGB, components: [0, 0, 0, 1])!
    private static let unlitColor = cgColor(hex: 0x262628)

    private struct GaugeSpec {
        var lit: Int
        var color: CGColor
    }

    private let panelSize: CGSize
    private let notch: CGSize
    private let texture: Texture
    private let specs: [GaugeSpec]

    private let maskedContainer = CALayer()
    private let shapeMaskLayer = CAShapeLayer()
    private let backgroundLayer = CALayer()
    private let contentLayer = CALayer()
    private let foregroundLayer = CALayer()
    private var tileColumns: [[CAShapeLayer]] = []

    private var renderedScale: CGFloat
    private(set) var isOpen = false

    init(gauges: [Gauge], notch: CGSize, texture: Texture, backingScale: CGFloat = 2) {
        self.notch = notch
        self.texture = texture
        self.panelSize = CGSize(width: Greeting.size.width + 2 * GlanceShell.flare, height: Greeting.size.height + notch.height)
        self.renderedScale = max(backingScale, 1)
        let palette = Preferences.shared.palette
        self.specs = gauges.map { gauge in
            GaugeSpec(
                lit: gauge.fiveHour.lit(of: Greeting.rows),
                color: Self.cgColor(hex: Self.primaryHex(for: gauge, palette: palette)))
        }
        super.init(frame: CGRect(origin: .zero, size: panelSize))
        wantsLayer = true
        setupLayers()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { "\(Self.titleText), \(Self.subtitleText)" }

    // MARK: Setup & Backing Scale

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingScaleIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScaleIfNeeded()
    }

    private func updateBackingScaleIfNeeded() {
        guard let scale = window?.backingScaleFactor, scale >= 1, scale != renderedScale else { return }
        renderedScale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeMaskLayer.contentsScale = scale
        foregroundLayer.contentsScale = scale
        for column in tileColumns {
            for tile in column { tile.contentsScale = scale }
        }
        foregroundLayer.contents = renderForegroundImage(scale: scale)
        CATransaction.commit()
    }

    private func setupLayers() {
        guard let root = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let bounds = CGRect(origin: .zero, size: panelSize)
        root.frame = bounds
        root.backgroundColor = nil

        maskedContainer.frame = bounds
        maskedContainer.mask = shapeMaskLayer
        root.addSublayer(maskedContainer)

        shapeMaskLayer.frame = bounds
        shapeMaskLayer.fillColor = Self.blackColor
        shapeMaskLayer.contentsScale = renderedScale
        shapeMaskLayer.path = notchPath(width: notch.width + 2 * GlanceShell.flare, height: notch.height, radius: Self.closedRadius)

        backgroundLayer.frame = bounds
        backgroundLayer.backgroundColor = Self.blackColor
        maskedContainer.addSublayer(backgroundLayer)

        if texture == .dither, let dither = Dither.image(panelSize, quiet: notch.height) {
            let layer = CALayer()
            let targetWidth = Int((panelSize.width / Dither.dot).rounded(.up))
            let tiledImage: CGImage
            if dither.width < targetWidth, let ctx = Self.makeContext(width: targetWidth, height: dither.height) {
                ctx.interpolationQuality = .none
                ctx.draw(dither, in: CGRect(x: 0, y: 0, width: dither.width, height: dither.height), byTiling: true)
                tiledImage = ctx.makeImage() ?? dither
            } else {
                tiledImage = dither
            }
            let h = CGFloat(tiledImage.height) * Dither.dot
            layer.frame = CGRect(x: 0, y: panelSize.height - h, width: CGFloat(tiledImage.width) * Dither.dot, height: h)
            layer.contents = tiledImage
            layer.contentsScale = 1 / Dither.dot
            layer.magnificationFilter = .nearest
            layer.minificationFilter = .nearest
            maskedContainer.addSublayer(layer)
        }

        contentLayer.frame = bounds
        contentLayer.opacity = 0
        maskedContainer.addSublayer(contentLayer)

        foregroundLayer.frame = bounds
        foregroundLayer.contentsScale = renderedScale
        foregroundLayer.contents = renderForegroundImage(scale: renderedScale)
        contentLayer.addSublayer(foregroundLayer)

        let allTileRects = tileRectsBottomUp()
        tileColumns = allTileRects.map { columnRects in
            columnRects.map { rect in
                let tile = CAShapeLayer()
                tile.frame = bounds
                tile.contentsScale = renderedScale
                tile.path = Self.tilePath(in: rect)
                tile.fillColor = Self.unlitColor
                contentLayer.addSublayer(tile)
                return tile
            }
        }

        CATransaction.commit()
    }

    // MARK: Animation

    func setOpen(_ open: Bool, animated: Bool) {
        isOpen = open
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let targetWidth = open ? panelSize.width : notch.width + 2 * GlanceShell.flare
        let targetHeight = open ? panelSize.height : notch.height
        let targetRadius = open ? Self.openRadius : Self.closedRadius
        let targetPath = notchPath(width: targetWidth, height: targetHeight, radius: targetRadius)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let fromPath = shapeMaskLayer.presentation()?.path ?? shapeMaskLayer.path
        let fromOpacity = contentLayer.presentation()?.opacity ?? contentLayer.opacity
        shapeMaskLayer.removeAnimation(forKey: "path")
        contentLayer.removeAnimation(forKey: "opacity")

        if animated {
            let duration: CFTimeInterval = reduceMotion ? 0.1 : (open ? 0.2 : 0.15)
            let timing = reduceMotion
                ? CAMediaTimingFunction(name: .easeOut)
                : CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1.0)

            let pathAnim = CABasicAnimation(keyPath: "path")
            pathAnim.fromValue = fromPath
            pathAnim.toValue = targetPath
            pathAnim.duration = duration
            pathAnim.timingFunction = timing
            shapeMaskLayer.path = targetPath
            shapeMaskLayer.add(pathAnim, forKey: "path")

            let opacityAnim = CABasicAnimation(keyPath: "opacity")
            opacityAnim.fromValue = fromOpacity
            opacityAnim.toValue = Float(open ? 1 : 0)
            opacityAnim.duration = duration
            opacityAnim.timingFunction = timing
            contentLayer.opacity = open ? 1 : 0
            contentLayer.add(opacityAnim, forKey: "opacity")
        } else {
            shapeMaskLayer.path = targetPath
            contentLayer.opacity = open ? 1 : 0
        }

        if open {
            let start = CACurrentMediaTime() + 0.25
            for (index, spec) in specs.enumerated() {
                let column = tileColumns[index]
                for row in 0..<Greeting.rows {
                    let tile = column[row]
                    tile.removeAnimation(forKey: "fillColor")
                    if row < spec.lit {
                        tile.fillColor = spec.color
                        if animated && !reduceMotion {
                            let anim = CAKeyframeAnimation(keyPath: "fillColor")
                            anim.calculationMode = .discrete
                            anim.values = [Self.unlitColor, spec.color]
                            anim.keyTimes = [0, NSNumber(value: (Double(row) + 0.5) / Double(spec.lit)), 1]
                            anim.beginTime = start
                            anim.duration = 0.35
                            anim.fillMode = .backwards
                            tile.add(anim, forKey: "fillColor")
                        }
                    } else {
                        tile.fillColor = Self.unlitColor
                    }
                }
            }
        } else if !animated {
            for column in tileColumns {
                for tile in column {
                    tile.removeAnimation(forKey: "fillColor")
                    tile.fillColor = Self.unlitColor
                }
            }
        }

        CATransaction.commit()
    }

    // MARK: Rendering

    /// Renders this view's current CoreAnimation layer tree into an sRGB `CGImage` at `scale`.
    func renderCGImage(scale: CGFloat = 2) -> CGImage? {
        if scale != renderedScale {
            renderedScale = scale
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shapeMaskLayer.contentsScale = scale
            foregroundLayer.contentsScale = scale
            for column in tileColumns {
                for tile in column { tile.contentsScale = scale }
            }
            foregroundLayer.contents = renderForegroundImage(scale: scale)
            CATransaction.commit()
        }
        guard let layer else { return nil }
        let width = Int((panelSize.width * scale).rounded())
        let height = Int((panelSize.height * scale).rounded())
        guard let ctx = Self.makeContext(width: width, height: height) else { return nil }
        ctx.interpolationQuality = .none
        ctx.scaleBy(x: scale, y: scale)
        layer.render(in: ctx)
        return ctx.makeImage()
    }

    private func renderForegroundImage(scale: CGFloat) -> CGImage? {
        let pixelWidth = Int((panelSize.width * scale).rounded())
        let pixelHeight = Int((panelSize.height * scale).rounded())
        guard let textImage = renderTextOnly(pixelWidth: pixelWidth, pixelHeight: pixelHeight, scale: scale) else { return nil }
        guard texture == .dither else { return textImage }

        // Match `clearOfDots()`: `.compositingGroup().shadow(color: .black, radius: 2).shadow(color: .black, radius: 3)`.
        // Bake the text + opaque tile silhouettes once so animations incur zero offscreen shadow passes.
        guard let combinedCtx = Self.makeContext(width: pixelWidth, height: pixelHeight) else { return textImage }
        let fullRect = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        combinedCtx.draw(textImage, in: fullRect)
        combinedCtx.saveGState()
        combinedCtx.scaleBy(x: scale, y: scale)
        combinedCtx.setFillColor(Self.blackColor)
        for column in tileRectsBottomUp() {
            for rect in column {
                combinedCtx.addPath(Self.tilePath(in: rect))
                combinedCtx.fillPath()
            }
        }
        combinedCtx.restoreGState()
        guard let combined = combinedCtx.makeImage() else { return textImage }

        guard let pass1 = Self.applyBlackShadow(to: combined, blur: 4 * scale) else { return textImage }
        guard let pass2 = Self.applyBlackShadow(to: pass1, blur: 6 * scale) else { return pass1 }
        return pass2
    }

    private static func applyBlackShadow(to image: CGImage, blur: CGFloat) -> CGImage? {
        guard let ctx = makeContext(width: image.width, height: image.height) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setShadow(offset: .zero, blur: blur, color: blackColor)
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    private func renderTextOnly(pixelWidth: Int, pixelHeight: Int, scale: CGFloat) -> CGImage? {
        guard let ctx = Self.makeContext(width: pixelWidth, height: pixelHeight) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)

        let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let subtitleFont = NSFont.systemFont(ofSize: 11, weight: .regular)
        let secondaryAlpha: CGFloat = texture == .solid ? 0.65 : 0.78

        let titleLine = CTLineCreateWithAttributedString(NSAttributedString(string: Self.titleText, attributes: [
            .font: titleFont,
            .foregroundColor: NSColor(cgColor: Self.whiteColor(alpha: 1))!,
        ]))
        let subtitleLine = CTLineCreateWithAttributedString(NSAttributedString(string: Self.subtitleText, attributes: [
            .font: subtitleFont,
            .foregroundColor: NSColor(cgColor: Self.whiteColor(alpha: secondaryAlpha))!,
        ]))

        var a1: CGFloat = 0, d1: CGFloat = 0, l1: CGFloat = 0
        var a2: CGFloat = 0, d2: CGFloat = 0, l2: CGFloat = 0
        _ = CTLineGetTypographicBounds(titleLine, &a1, &d1, &l1)
        _ = CTLineGetTypographicBounds(subtitleLine, &a2, &d2, &l2)

        let h1 = ceil(a1) + ceil(d1) + ceil(l1)
        let h2 = ceil(a2) + ceil(d2) + ceil(l2)
        let stackHeight = h1 + 1 + h2
        let availableHeight = Greeting.size.height - Self.bottomPadding
        let stackTopFromTop = notch.height + (availableHeight - stackHeight) / 2
        let textX = GlanceShell.flare + Self.horizontalPadding

        let baseline1FromTop = stackTopFromTop + a1
        let baseline2FromTop = stackTopFromTop + h1 + 1 + a2

        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: textX, y: panelSize.height - baseline1FromTop)
        CTLineDraw(titleLine, ctx)

        ctx.textPosition = CGPoint(x: textX, y: panelSize.height - baseline2FromTop)
        CTLineDraw(subtitleLine, ctx)

        return ctx.makeImage()
    }

    // MARK: Geometry & Colors

    private func notchPath(width: CGFloat, height: CGFloat, radius: CGFloat) -> CGPath {
        let rect = CGRect(x: (panelSize.width - width) / 2, y: 0, width: width, height: height)
        let topDown = NotchShape.cgPath(in: rect, flare: GlanceShell.flare, radius: radius)
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: panelSize.height)
        return topDown.copy(using: &flip) ?? topDown
    }

    private func tileRectsBottomUp() -> [[CGRect]] {
        let count = specs.count
        guard count > 0 else { return [] }
        let totalWidth = CGFloat(count) * Self.columnWidth + CGFloat(count - 1) * Self.columnSpacing
        let rightEdge = GlanceShell.flare + Greeting.size.width - Self.horizontalPadding
        let startX = rightEdge - totalWidth
        let availableHeight = Greeting.size.height - Self.bottomPadding
        let topFromTop = notch.height + (availableHeight - Self.levelsHeight) / 2
        let step = (Self.levelsHeight + Self.rowGap) / CGFloat(Greeting.rows)
        let tileHeight = step - Self.rowGap

        return (0..<count).map { g in
            let x = startX + CGFloat(g) * (Self.columnWidth + Self.columnSpacing)
            return (0..<Greeting.rows).map { i in
                let yFromTop = topFromTop + Self.levelsHeight + Self.rowGap - CGFloat(i + 1) * step
                return CGRect(x: x, y: panelSize.height - (yFromTop + tileHeight), width: Self.columnWidth, height: tileHeight)
            }
        }
    }

    private static func tilePath(in rect: CGRect) -> CGPath {
        let radius = min(min(rect.width, rect.height) * 0.2, Tile.most)
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    private static func primaryHex(for gauge: Gauge, palette: Palette) -> UInt32 {
        let total = gauge.parts.map(\.share).reduce(0, +)
        guard total > 0, let first = gauge.parts.first else {
            return palette == .makers && gauge.id == "gemini" ? palette.hex(.neon) : 0xD4D4D8
        }
        return palette.hex(first.family)
    }

    private static func cgColor(hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: sRGB, components: [
            CGFloat(hex >> 16 & 0xFF) / 255,
            CGFloat(hex >> 8 & 0xFF) / 255,
            CGFloat(hex & 0xFF) / 255,
            alpha,
        ])!
    }

    private static func whiteColor(alpha: CGFloat) -> CGColor {
        CGColor(colorSpace: sRGB, components: [1, 1, 1, alpha])!
    }

    private static func makeContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}
