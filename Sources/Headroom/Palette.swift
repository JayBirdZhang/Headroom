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
    private var hues: [UInt32] {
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

    var added: Color {
        switch self {
        case .catppuccin: Color(hex: 0xA6D189)
        case .tokyoNight: Color(hex: 0x9ECE6A)
        case .lagoon, .orchid: Color(hex: 0x7CC4A0)
        case .apple: Color(hex: 0x30D158)
        case .makers: Color(hex: 0xA3BE8C)
        }
    }

    var removed: Color {
        switch self {
        case .catppuccin: Color(hex: 0xE78284)
        case .tokyoNight: Color(hex: 0xF7768E)
        case .lagoon, .orchid: Color(hex: 0xE08299)
        case .apple: Color(hex: 0xFF6961)
        case .makers: Color(hex: 0xDB7F72)
        }
    }

    func color(_ family: ModelFamily) -> Color { Color(hex: hex(family)) }
    func hex(_ family: ModelFamily) -> UInt32 { family == .other ? 0x8E8E94 : hues[family.rawValue] }
}

/// The colours that aren't about a model. There's no light version: the app is a piece of the notch,
/// and the notch is black.
enum Surface {
    static let page = Color.black
    /// Buttons, switches and whatever is pointed at.
    static let raised = Color(hex: 0x1F1F22)
    /// The chosen part of a switch, one step above `raised`.
    static let chosen = Color(hex: 0x3D3D41)
    static let hairline = Color.white.opacity(0.11)
    /// A segment that isn't lit.
    static let unlit = Color(hex: 0x262628)
    static let primary = Color.white
    static let secondary = Color.white.opacity(0.65)
    /// Only ever means "this runs out early".
    static let warning = Color(hex: 0xFF6B5E)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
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
