import SwiftUI

/// What the app is made of.
enum Texture: String, CaseIterable, Identifiable {
    case solid, dither, glass, fade
    var id: String { rawValue }
    var name: String { self == .fade ? "Glass fade" : rawValue.capitalized }

    /// Liquid Glass came with macOS 26.
    static let available: [Texture] = if #available(macOS 26, *) { allCases } else { [.solid, .dither] }
    /// The desktop shows through, so fills have to be see-through too.
    var isGlass: Bool { self == .glass || self == .fade }
}

/// What's behind everything, in the shape it's given. Dither and Glass fade are the same idea in two
/// materials: the notch's black, letting go towards the bottom.
struct Backdrop<Outline: Shape>: View {
    var shape: Outline
    /// Points at the top that stay pure black, so the panel and the notch are one piece.
    var quiet: CGFloat = 0
    /// The size to draw the dots for, when the shape is still growing.
    var full: CGSize?

    var body: some View {
        let texture = Preferences.shared.texture
        Group {
            if #available(macOS 26, *), texture.isGlass {
                // Apple dims clear glass by 35% over bright content. Small grey text needs more.
                shape.fill(texture == .glass ? AnyShapeStyle(.black.opacity(0.5)) : AnyShapeStyle(fade))
                    .background { Color.clear.glassEffect(.regular, in: shape) }
            } else {
                shape.fill(.black).overlay(alignment: .top) { if texture == .dither { dots } }.clipShape(shape)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var dots: some View {
        GeometryReader { geo in
            let size = full ?? geo.size
            if let image = Dither.image(size, quiet: quiet) {
                Image(decorative: image, scale: 1 / Dither.dot).interpolation(.none).resizable()
                    .frame(width: size.width, height: size.height)
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
            }
        }
    }

    /// Eased, so there's no line where the black ends.
    private var fade: LinearGradient {
        let top = full.map { quiet / max($0.height, 1) } ?? 0
        let stops = (0...8).map { i -> Gradient.Stop in
            let t = Double(i) / 8, eased = t * t * (3 - 2 * t)
            return .init(color: .black.opacity(1 - 0.62 * eased), location: top + (1 - top) * t)
        }
        return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
    }
}

/// Light drawn as a grid of dots that are either on or off, like everything else here. One still
/// picture for each size, drawn once and kept.
@MainActor
enum Dither {
    /// The size of a dot, in points.
    static let dot: CGFloat = 1

    private struct Key: Hashable { var width, height, quiet: Int }
    private static var kept: [Key: CGImage] = [:]

    static func image(_ size: CGSize, quiet: CGFloat) -> CGImage? {
        guard size.width >= 1, size.height >= 1 else { return nil }
        let key = Key(width: Int(size.width / dot), height: Int(size.height / dot), quiet: Int(quiet / dot))
        if let image = kept[key] { return image }
        if kept.count > 4 { kept = [:] }
        kept[key] = draw(key)
        return kept[key]
    }

    /// Bayer's 8 by 8 order, which spreads the dots as evenly as a grid allows.
    private static let order: [Float] = (0..<64).map { i in
        let x = i % 8, y = i / 8
        var v = 0
        for bit in 0..<3 { v = v << 2 | ((x >> bit & 1) ^ (y >> bit & 1)) << 1 | (y >> bit & 1) }
        return (Float(v) + 0.5) / 64
    }

    private static func draw(_ key: Key) -> CGImage? {
        // Grey and alpha. The dots are white and only their alpha changes.
        var pixels = [UInt8](repeating: 0, count: key.width * key.height * 2)
        for y in key.quiet..<max(key.height, key.quiet) {
            let t = Float(y - key.quiet) / Float(max(key.height - key.quiet, 1)), eased = t * t * (3 - 2 * t)
            // More dots and brighter ones, so the first few don't look like dust.
            let light = pow(eased, 1.3) * 0.62, alpha = UInt8((0.07 + 0.09 * eased) * 255)
            for x in 0..<key.width where light > order[(y % 8) * 8 + x % 8] {
                let i = (y * key.width + x) * 2
                pixels[i] = alpha
                pixels[i + 1] = alpha
            }
        }
        return pixels.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: key.width, height: key.height, bitsPerComponent: 8, bytesPerRow: key.width * 2,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }
}

extension View {
    /// The background of a whole window.
    @ViewBuilder func windowBackdrop() -> some View {
        if #available(macOS 26, *), Preferences.shared.texture.isGlass {
            // Glass catches light along its edge, so it has to know the window's corners.
            background { Backdrop(shape: .rect(corners: .concentric, isUniform: true)) }
        } else {
            clearOfDots().background { Backdrop(shape: Rectangle()) }
        }
    }

    /// Dots keep their distance from text and graphics.
    @ViewBuilder func clearOfDots() -> some View {
        if Preferences.shared.texture == .dither {
            compositingGroup().shadow(color: .black, radius: 2).shadow(color: .black, radius: 3)
        } else {
            self
        }
    }
}
