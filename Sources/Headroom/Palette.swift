import AppKit
import SwiftUI

/// A colour for each model, and a quiet green and red for lines added and removed.
///
/// Catppuccin and Tokyo Night are published palettes (credits in the README) and Apple is the system's
/// own colours. In the first two some pairs look alike to colour-blind eyes, so the dashboard always
/// names the models too.
enum Palette: String, CaseIterable, Identifiable {
    case catppuccin, tokyoNight, lagoon, orchid, apple, makers

    var id: String { rawValue }
    var name: String {
        switch self {
        case .catppuccin: "Catppuccin"
        case .tokyoNight: "Tokyo Night"
        case .lagoon: "Lagoon"
        case .orchid: "Orchid"
        case .apple: "Apple"
        case .makers: "Makers"
        }
    }

    /// In `ModelFamily` order: Opus, Sonnet, Fable, Neon, Carbon.
    private var dark: [UInt32] {
        switch self {
        // Frappé, the softer of Catppuccin's dark flavours.
        case .catppuccin: [0xCA9EE6, 0x81C8BE, 0xEA999C, 0x8CAAEE, 0xE5C890]
        case .tokyoNight: [0x7AA2F7, 0x73DACA, 0xF7768E, 0xBB9AF7, 0xE0AF68]
        case .lagoon: [0x09C9B2, 0x8D65D4, 0xD63190, 0x4FA8FB, 0xC8AF3D]
        case .orchid: [0x8560E4, 0xD95198, 0x9AB3F7, 0x3694C2, 0x58D5C4]
        // System blue, mint, orange, purple and yellow.
        case .apple: [0x0091FF, 0x00DAC3, 0xFF9230, 0xDB34F2, 0xFFD600]
        // Warm for Claude, blue for Google.
        case .makers: [0xD97757, 0xE8C07D, 0xB3536A, 0x5B8DEF, 0x86C5DA]
        }
    }

    private var light: [UInt32] {
        switch self {
        // Latte, with about a quarter less colour.
        case .catppuccin: [0x895DD7, 0x51979B, 0xDA696C, 0x4578DC, 0xD99F5E]
        case .tokyoNight: [0x2E7DE9, 0x118C74, 0xF52A65, 0x9854F1, 0x8C6C3E]
        case .lagoon: [0x129489, 0x6230C6, 0xAA0D54, 0x0B7CDA, 0x9F7723]
        case .orchid: [0x8551D9, 0xD06F98, 0x2141A8, 0x259BCA, 0x007E65]
        case .apple: [0x0088FF, 0x00C8B3, 0xFF8D28, 0xCB30E0, 0xFFCC00]
        case .makers: [0xC4623F, 0xC9922F, 0x8E3B50, 0x2F6BD0, 0x4A9BB5]
        }
    }

    var added: Color {
        switch self {
        case .catppuccin: Color(light: 0x4A8A3C, dark: 0xA6D189)
        case .tokyoNight: Color(light: 0x587539, dark: 0x9ECE6A)
        case .lagoon, .orchid: Color(light: 0x2F7D5B, dark: 0x7CC4A0)
        case .apple: Color(light: 0x248A3D, dark: 0x30D158)
        case .makers: Color(light: 0x55793F, dark: 0xA3BE8C)
        }
    }

    var removed: Color {
        switch self {
        case .catppuccin: Color(light: 0xC0495A, dark: 0xE78284)
        case .tokyoNight: Color(light: 0xC64343, dark: 0xF7768E)
        case .lagoon, .orchid: Color(light: 0xB04560, dark: 0xE08299)
        case .apple: Color(light: 0xD70015, dark: 0xFF6961)
        case .makers: Color(light: 0xB0483C, dark: 0xDB7F72)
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
    /// The chosen part of a switch, one step above `raised`.
    static let chosen = Color(light: 0xFFFFFF, dark: 0x3A3A3D)
    /// A switch that's off.
    static let off = Color(light: 0xCFCFD4, dark: 0x48484C)
    static let hairline = Color(light: 0xE4E4E7, dark: 0x29292B)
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
    static func figure(_ size: CGFloat) -> Font { .system(size: size, weight: .semibold).width(.expanded) }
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
