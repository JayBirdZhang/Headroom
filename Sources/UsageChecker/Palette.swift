import AppKit
import SwiftUI

/// Colour has one job each: the hue says whose model it is (violets for Claude, blues for Gemini),
/// the shade says which model, and red only ever means "this runs out early".
/// Both sets pass the colour-blind and contrast checks in their own appearance.
enum Palette {
    static let opus = adaptive(light: 0x7C4FE0, dark: 0x9166F2)
    static let sonnet = adaptive(light: 0xCF5FAE, dark: 0xD66FB6)
    static let otherClaude = adaptive(light: 0x5040C4, dark: 0x5F50D2)
    static let neon = adaptive(light: 0x1F7FD6, dark: 0x2493EA)
    static let otherGemini = adaptive(light: 0x0F9488, dark: 0x12A99A)
    static let unknown = adaptive(light: 0x8A8A90, dark: 0x85858C)

    /// The glance is always on the notch's black, so it has fixed colours.
    static let claudeOnBlack = Color(hex: 0x9B74F5)
    static let geminiOnBlack = Color(hex: 0x2F9BF0)
    static let alert = Color(hex: 0xFF6259)

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            NSColor(Color(hex: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light))
        })
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// The groups the dashboard tells apart, in the order they stack.
enum ModelFamily: Int, CaseIterable, Identifiable {
    case opus, sonnet, otherClaude, neon, otherGemini, unknown

    var id: Int { rawValue }

    init(model: String) {
        let name = model.lowercased()
        self = if name.contains("opus") { .opus }
            else if name.contains("sonnet") { .sonnet }
            else if name.contains("claude") { .otherClaude }
            else if name.contains("gemini"), name.contains("neon") { .neon }
            else if name.contains("gemini") { .otherGemini }
            else { .unknown }
    }

    var name: String {
        switch self {
        case .opus: "Opus"
        case .sonnet: "Sonnet"
        case .otherClaude: "Other Claude"
        case .neon: "Gemini Neon"
        case .otherGemini: "Other Gemini"
        case .unknown: "Other"
        }
    }

    var color: Color {
        switch self {
        case .opus: Palette.opus
        case .sonnet: Palette.sonnet
        case .otherClaude: Palette.otherClaude
        case .neon: Palette.neon
        case .otherGemini: Palette.otherGemini
        case .unknown: Palette.unknown
        }
    }
}
