import AppKit
import SwiftUI

/// A colour for each model. In every set any two colours stay apart for colour-blind eyes too
/// (OKLab distance of at least 15 in normal vision, 8 in simulated red and green blindness),
/// because any two models can end up side by side on a given day.
enum Palette: String, CaseIterable, Identifiable {
    case lagoon, orchid

    var id: String { rawValue }
    var name: String { rawValue.capitalized }

    /// In `ModelFamily` order: Opus, Sonnet, Fable, Neon, Carbon.
    private var dark: [UInt32] {
        switch self {
        case .lagoon: [0x09C9B2, 0x8D65D4, 0xD63190, 0x4FA8FB, 0xC8AF3D]
        case .orchid: [0x8560E4, 0xD95198, 0x9AB3F7, 0x3694C2, 0x58D5C4]
        }
    }

    private var light: [UInt32] {
        switch self {
        case .lagoon: [0x129489, 0x6230C6, 0xAA0D54, 0x0B7CDA, 0x9F7723]
        case .orchid: [0x8551D9, 0xD06F98, 0x2141A8, 0x259BCA, 0x007E65]
        }
    }

    func color(_ family: ModelFamily) -> Color {
        guard family != .other else { return Color(light: 0x8A8A90, dark: 0x85858C) }
        return Color(light: light[family.rawValue], dark: dark[family.rawValue])
    }

    /// The glance is always on the notch's black.
    func onBlack(_ family: ModelFamily) -> Color {
        Color(hex: family == .other ? 0xA3A3A8 : dark[family.rawValue])
    }
}

/// The colours that aren't about a model.
enum Surface {
    static let page = Color(light: 0xFAFAFA, dark: 0x141415)
    static let raised = Color(light: 0xEFEFF0, dark: 0x232325)
    /// A block that isn't lit.
    static let unlit = Color(light: 0xEAEAEC, dark: 0x222224)
    static let primary = Color(light: 0x171717, dark: 0xEDEDED)
    static let secondary = Color(light: 0x5C5C60, dark: 0xA1A1A6)
    /// Only ever means "this runs out early".
    static let warningOnBlack = Color(hex: 0xFF6B5E)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            NSColor(Color(hex: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light))
        })
    }
}

extension Font {
    /// Figures are set wide, like the lettering on audio gear.
    static func figure(_ size: CGFloat) -> Font { .system(size: size, weight: .semibold).width(.expanded).monospacedDigit() }
}

/// The models the app tells apart, in the order they stack.
enum ModelFamily: Int, CaseIterable, Identifiable, Codable {
    case opus, sonnet, fable, neon, carbon, other

    var id: Int { rawValue }

    init(model: String) {
        let name = model.lowercased()
        self = switch true {
        case name.contains("opus"): .opus
        case name.contains("sonnet"): .sonnet
        case name.contains("fable"): .fable
        case name.contains("neon"): .neon
        case name.contains("carbon"): .carbon
        default: .other
        }
    }

    var name: String {
        switch self {
        case .opus: "Opus"
        case .sonnet: "Sonnet"
        case .fable: "Fable"
        case .neon: "Neon"
        case .carbon: "Carbon"
        case .other: "Other"
        }
    }
}
