import SwiftUI

/// What the black is made of.
enum Texture: String, CaseIterable, Identifiable {
    case solid, glass, glow
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
}

/// The app's black, with light in it. The light is dithered: drawn as a fine grid of dots that are
/// either on or off, like everything else here. Glass only lights the margin, so nothing to read ever
/// sits on it. One still picture, drawn once and kept.
struct Backdrop: View {
    /// Points at the top that stay pure black, so the panel and the notch are one piece.
    var quiet: CGFloat = 0
    /// The corners it has to follow.
    var radius: CGFloat = 20

    var body: some View {
        let preferences = Preferences.shared
        GeometryReader { geo in
            Color.black.overlay {
                if let image = Dither.image(preferences.texture, preferences.palette, size: geo.size, quiet: quiet, radius: radius) {
                    Image(decorative: image, scale: 1 / Dither.dot).interpolation(.none).resizable()
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor
enum Dither {
    /// The size of a dot, in points.
    static let dot: CGFloat = 1

    private struct Key: Hashable {
        var texture: Texture, palette: Palette, width: Int, height: Int, quiet: Int, radius: Int
    }
    private static var kept: [Key: CGImage] = [:]

    static func image(_ texture: Texture, _ palette: Palette, size: CGSize, quiet: CGFloat, radius: CGFloat) -> CGImage? {
        guard texture != .solid, size.width > 1, size.height > 1 else { return nil }
        let key = Key(texture: texture, palette: palette, width: Int(size.width / dot), height: Int(size.height / dot), quiet: Int(quiet / dot), radius: Int(radius / dot))
        if let image = kept[key] { return image }
        let image = draw(key)
        if kept.count > 6 { kept = [:] }
        kept[key] = image
        return image
    }

    /// Bayer's 8 by 8 order, which spreads the dots as evenly as a grid allows.
    private static let order: [Float] = (0..<64).map { i in
        let x = i % 8, y = i / 8
        var v = 0
        for bit in 0..<3 { v = v << 2 | ((x >> bit & 1) ^ (y >> bit & 1)) << 1 | (y >> bit & 1) }
        return (Float(v) + 0.5) / 64
    }

    private static func draw(_ key: Key) -> CGImage? {
        let wide = key.width, high = key.height
        var pixels = [UInt8](repeating: 0, count: wide * high * 4)
        let hues = [ModelFamily.opus, .neon, .sonnet].map { family -> SIMD3<Float> in
            let hex = key.palette.hex(family)
            return SIMD3(Float(hex >> 16 & 0xFF), Float(hex >> 8 & 0xFF), Float(hex & 0xFF)) / 255
        }
        let half = SIMD2(Float(wide), Float(high)) / 2, round = Float(key.radius), isPanel = key.quiet > 0
        for y in 0..<high {
            // Under a notch the light comes in slowly, so the top is still the notch's own black.
            let fade = isPanel ? min(max(Float(y - key.quiet) / (Float(high - key.quiet) * 0.7), 0), 1) : 1
            guard fade > 0 else { continue }
            for x in 0..<wide {
                // How far inside the edge this dot is.
                let p = SIMD2(Float(x), Float(y)) + 0.5 - half
                let q = SIMD2(abs(p.x), isPanel ? p.y : abs(p.y)) - half + round
                let corner = SIMD2(max(q.x, 0), max(q.y, 0)), length = (corner * corner).sum().squareRoot()
                let depth = key.texture == .glow ? half.y - p.y : round - length - min(max(q.x, q.y), 0)
                let reach: Float = key.texture == .glow ? (isPanel ? 46 : 64) : isPanel ? 20 : 26
                guard depth < reach else { continue }
                let side = p / half, near = 1 - max(depth, 0) / reach
                let light: Float, color: SIMD3<Float>, alpha: Float
                switch key.texture {
                case .solid: return nil
                case .glass:
                    // Light enters thick glass at one corner and leaves at the opposite one.
                    let across = isPanel ? abs(side.x) : abs(side.x * 0.55 + side.y * 0.45)
                    light = pow(near, 2.2) * (0.12 + 0.88 * across * across)
                    (color, alpha) = (SIMD3(0.9, 0.93, 1), isPanel ? 0.5 : 0.36)
                case .glow:
                    // The palette, shining up from under the bottom edge.
                    let along = (side.x + 1) / 2
                    light = pow(near, 1.8) * 0.8
                    color = along < 0.5 ? hues[0] + (hues[1] - hues[0]) * along * 2 : hues[1] + (hues[2] - hues[1]) * (along * 2 - 1)
                    alpha = 0.5
                }
                guard light * fade > order[(y % 8) * 8 + x % 8] else { continue }
                let i = (y * wide + x) * 4
                for c in 0..<3 { pixels[i + c] = UInt8(min(max(color[c], 0), 1) * alpha * 255) }
                pixels[i + 3] = UInt8(alpha * 255)
            }
        }
        return pixels.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: wide * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }
}
