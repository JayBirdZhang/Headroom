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
    /// Displays without a notch get a strip a few points tall.
    static func hint(notchHeight: CGFloat) -> String { notchHeight > 12 ? "Point at the notch" : "Point here to open" }

    /// One mini meter in the greeting: white for five hours, supplier color for a week shown directly.
    struct Column: Equatable {
        var id: String
        var lit: Int
        var hex: UInt32?
    }

    @MainActor
    static func columns(for gauges: [Gauge]) -> [Column] {
        Dial.make(gauges).map { dial in
            let isWeek = dial.window == .week
            let limit = isWeek ? dial.gauge.week : dial.gauge.fiveHour
            return Column(id: dial.id, lit: limit.lit(of: Self.rows), hex: isWeek ? dial.gauge.accent : nil)
        }
    }

    var body: some View {
        let columns = Self.columns(for: gauges)
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Headroom is on").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Text(Self.hint(notchHeight: notchHeight)).font(.system(size: 11)).foregroundStyle(Surface.secondary)
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                ForEach(columns, id: \.id) { column in
                    Levels(level: isOpen ? Double(column.lit) : 0, color: column.hex.map { Color(hex: $0) } ?? Surface.lit)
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
    private var subtitleText: String { Greeting.hint(notchHeight: notch.height) }
    private static let horizontalPadding: CGFloat = 20
    private static let bottomPadding: CGFloat = 8
    private static let columnWidth: CGFloat = 14
    private static let columnSpacing: CGFloat = 4
    private static let levelsHeight: CGFloat = 28
    private static let rowGap: CGFloat = 1.5
    private static let closedRadius: CGFloat = 10
    static let openRadius: CGFloat = 22
    /// Space around the panel to bounce in.
    static let room: CGFloat = 10
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let blackColor = CGColor(colorSpace: sRGB, components: [0, 0, 0, 1])!
    private static let unlitColor = cgColor(hex: 0x262628), litColor = cgColor(hex: 0xE4E4E7)

    private let panelSize: CGSize
    private let notch: CGSize
    /// How many tiles each column lights, and its color.
    private let columns: [Greeting.Column]

    private let maskedContainer = CALayer()
    private let shapeMaskLayer = CAShapeLayer()
    private let backgroundLayer = CALayer()
    private let contentLayer = CALayer()
    private let foregroundLayer = CALayer()
    private var tileColumns: [[CAShapeLayer]] = []

    private var renderedScale: CGFloat
    private(set) var isOpen = false

    init(gauges: [Gauge], notch: CGSize, backingScale: CGFloat = 2) {
        self.notch = notch
        self.panelSize = CGSize(width: Greeting.size.width + 2 * GlanceShell.flare, height: Greeting.size.height + notch.height)
        self.renderedScale = max(backingScale, 1)
        self.columns = Greeting.columns(for: gauges)
        super.init(frame: CGRect(origin: .zero, size: panelSize))
        wantsLayer = true
        setupLayers()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { "\(Self.titleText), \(subtitleText)" }

    // MARK: Setup & Backing Scale

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingScaleIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScaleIfNeeded()
    }

    /// At the top and in the middle, however much room there is.
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskedContainer.frame.origin = CGPoint(x: (bounds.width - panelSize.width) / 2, y: bounds.height - panelSize.height)
        CATransaction.commit()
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

        backgroundLayer.frame = bounds.insetBy(dx: -Self.room, dy: -Self.room)
        backgroundLayer.backgroundColor = Self.blackColor
        maskedContainer.addSublayer(backgroundLayer)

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

    /// How far it's squashed, from 1 to -1, a time after something landed in it.
    static func bounce(_ time: Double) -> CGFloat { CGFloat(sin(2 * .pi * 3.4 * time) * exp(-5.5 * time)) }

    /// Takes over from a window that turns into it at a given time: unseen until then, then squashed by it and back.
    func land(at time: CFTimeInterval) {
        setOpen(true, animated: true, at: time)
        let wait = CABasicAnimation(keyPath: "opacity")
        (wait.fromValue, wait.toValue) = (0, 0)
        wait.duration = max(time - CACurrentMediaTime(), 0.001)
        wait.beginTime = time - wait.duration
        maskedContainer.add(wait, forKey: "wait")

        let bounce = CAKeyframeAnimation(keyPath: "path"), steps = 48
        bounce.duration = 0.8
        bounce.values = (0...steps).map { step in
            let squash = step == steps ? 0 : Self.bounce(bounce.duration * Double(step) / Double(steps))
            return notchPath(width: panelSize.width + 12 * squash, height: panelSize.height - 9 * squash, radius: Self.openRadius)
        }
        bounce.beginTime = time
        shapeMaskLayer.add(bounce, forKey: "path")
    }

    func setOpen(_ open: Bool, animated: Bool, at time: CFTimeInterval? = nil) {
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
            if let time { (opacityAnim.beginTime, opacityAnim.fillMode) = (time, .backwards) }
            contentLayer.opacity = open ? 1 : 0
            contentLayer.add(opacityAnim, forKey: "opacity")
        } else {
            shapeMaskLayer.path = targetPath
            contentLayer.opacity = open ? 1 : 0
        }

        if open {
            let start = (time ?? CACurrentMediaTime()) + 0.25
            for (index, col) in columns.enumerated() {
                let column = tileColumns[index]
                let litColor = col.hex.map { Self.cgColor(hex: $0) } ?? Self.litColor
                for row in 0..<Greeting.rows {
                    let tile = column[row]
                    tile.removeAnimation(forKey: "fillColor")
                    if row < col.lit {
                        tile.fillColor = litColor
                        if animated && !reduceMotion {
                            let anim = CAKeyframeAnimation(keyPath: "fillColor")
                            anim.calculationMode = .discrete
                            anim.values = [Self.unlitColor, litColor]
                            anim.keyTimes = [0, NSNumber(value: (Double(row) + 0.5) / Double(col.lit)), 1]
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
        renderTextOnly(pixelWidth: Int((panelSize.width * scale).rounded()), pixelHeight: Int((panelSize.height * scale).rounded()), scale: scale)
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

        let titleLine = CTLineCreateWithAttributedString(NSAttributedString(string: Self.titleText, attributes: [
            .font: titleFont,
            .foregroundColor: NSColor(cgColor: Self.whiteColor(alpha: 1))!,
        ]))
        let subtitleLine = CTLineCreateWithAttributedString(NSAttributedString(string: subtitleText, attributes: [
            .font: subtitleFont,
            .foregroundColor: NSColor(cgColor: Self.whiteColor(alpha: 0.65))!,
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
        let count = columns.count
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
