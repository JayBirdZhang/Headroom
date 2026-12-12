import SwiftUI

/// What the app is made of.
enum Texture: String, CaseIterable, Identifiable {
    case solid, fade
    var id: String { rawValue }
    var name: String { self == .fade ? "Glass fade" : "Solid" }

    /// Liquid Glass came with macOS 26.
    static let available: [Texture] = if #available(macOS 26, *) { allCases } else { [.solid] }
    /// The desktop shows through, so fills have to be see-through too.
    var isGlass: Bool { self == .fade }

    /// What was saved, or the nearest one to a background that's gone.
    init(saved: String?) {
        let texture: Texture = saved == "glass" ? .fade : saved.flatMap(Texture.init) ?? .solid
        self = Self.available.contains(texture) ? texture : .solid
    }
}

/// What's behind everything, in the shape it's given: black, or the notch's black letting go into glass
/// towards the bottom.
struct Backdrop<Outline: Shape>: View {
    var shape: Outline
    /// Points at the top that stay pure black, so the panel and the notch are one piece.
    var quiet: CGFloat = 0
    /// The size to draw the fade for, when the shape is still growing.
    var full: CGSize?

    var body: some View {
        let texture = Preferences.shared.texture
        Group {
            if #available(macOS 26, *), texture.isGlass {
                // Apple dims clear glass by 35% over bright content. Small grey text needs more.
                shape.fill(fade)
                    .background { Color.clear.glassEffect(.regular, in: shape) }
            } else {
                shape.fill(.black)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Eased, so there's no line where the black ends.
    private var fade: LinearGradient {
        let top = full.map { quiet / max($0.height, 1) } ?? 0
        guard top > 0 else { return defaultFade }
        let stops = fadeCurve.map { Gradient.Stop(color: .black.opacity($0.opacity), location: top + (1 - top) * $0.t) }
        return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
    }
}

/// Eased fade curve for `Texture.fade`, precomputed once.
private let fadeCurve: [(t: Double, opacity: Double)] = (0...8).map { i in
    let t = Double(i) / 8, eased = t * t * (3 - 2 * t)
    return (t, 1 - 0.62 * eased)
}

private let defaultFade = LinearGradient(
    stops: fadeCurve.map { Gradient.Stop(color: .black.opacity($0.opacity), location: $0.t) },
    startPoint: .top, endPoint: .bottom)

extension View {
    /// The background of a whole window.
    @ViewBuilder func windowBackdrop() -> some View {
        if #available(macOS 26, *), Preferences.shared.texture.isGlass {
            // Glass catches light along its edge, so it has to know the window's corners.
            background { Backdrop(shape: .rect(corners: .concentric, isUniform: true)) }
        } else {
            background { Backdrop(shape: Rectangle()) }
        }
    }
}
