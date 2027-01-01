import SwiftUI

/// The dashboard's colors: one for each model, and a green and red for lines added and removed.
///
/// Tokyo Night is a published palette (credits in the README). Some pairs in it look alike to
/// colour-blind eyes, so the dashboard always names the models too.
enum Palette: String, CaseIterable, Identifiable {
    case makers, tokyoNight, lagoon, orchid

    /// The one saved in Settings. Catppuccin and Apple went in 1.2.0, as Tokyo Night is close to both.
    init?(saved: String) {
        self.init(rawValue: ["catppuccin", "apple"].contains(saved) ? "tokyoNight" : saved)
    }

    var id: String { rawValue }
    var name: String {
        switch self {
        case .tokyoNight: "Tokyo Night"
        case .lagoon: "Lagoon"
        case .orchid: "Orchid"
        case .makers: "Makers"
        }
    }

    /// In `ModelFamily` order, a maker to a line: Claude, Google, OpenAI, SpaceXSI.
    private var hues: [UInt32] {
        switch self {
        case .tokyoNight: [
            0x7AA2F7, 0x73DACA, 0xF7768E, 0xFCA7EA,
            0xBB9AF7, 0xE0AF68, 0xC0CAF5, 0x3D59A1, 0x7DCFFF, 0x2AC3DE,
            0x1ABC9C, 0xFFC777, 0x41A6B5, 0xC3E88D, 0x9ECE6A,
            0xFF9E64]
        // Lagoon & Orchid keep every pair of the main models (`swatches`) separated across protanopia, deuteranopia and
        // tritanopia. There are too many models for all of them to be, so the dashboard always names them.
        case .lagoon: [
            0x44CBB4, 0x866BBE, 0xAD5582, 0xE7A6C4,
            0x5DA5EA, 0xC4AF52, 0xB9D3F5, 0x3F6FB5, 0x8FD8F0, 0x7C8FA8,
            0x2E9E86, 0xD6D98A, 0x8A7A3C, 0xA6E8D8, 0x558F61,
            0xD38A94]
        case .orchid: [
            0x8560E4, 0xD95198, 0x9AB3F7, 0xF2A7D2,
            0x3694C2, 0x58D5C4, 0xA9DCF5, 0x2B5F8C, 0x4FB8E8, 0x7F8BB8,
            0x8FA65A, 0xF29E6D, 0x4F6B3A, 0xCBE08F, 0xE6C255,
            0x6C8448]
        // Warm for Claude, blue for Google, green for OpenAI, violet for SpaceXSI.
        case .makers: [
            0xD97757, 0xE8C07D, 0xB3536A, 0xE99BA6,
            0x5B8DEF, 0x86C5DA, 0xB4C7F5, 0x3F63B8, 0x2FA6C9, 0x7C8AA8,
            0x34C7A0, 0xB5D96A, 0x3F8F6B, 0xA8E0CE, 0x5CB88A,
            0x9E86E8]
        }
    }

    var added: Color {
        switch self {
        case .tokyoNight: Color(hex: 0x95DB4F)
        case .lagoon, .orchid: Color(hex: 0x4FD98F)
        case .makers: Color(hex: 0x7FD45F)
        }
    }

    var removed: Color {
        switch self {
        case .tokyoNight: Color(hex: 0xFF5F7C)
        case .lagoon, .orchid: Color(hex: 0xFA6A8A)
        case .makers: Color(hex: 0xF5655A)
        }
    }

    func color(_ family: ModelFamily) -> Color { Color(hex: hex(family)) }
    func hex(_ family: ModelFamily) -> UInt32 { family == .other ? 0x8E8E94 : hues[family.rawValue] }
}

/// The colours that aren't about a model. Dark, to match the notch.
@MainActor
enum Surface {
    /// Behind something that has to stand out from the background.
    static let page = Color.black
    /// Buttons, switches and whatever is pointed at.
    static let raised = Color(hex: 0x1F1F22)
    /// The chosen part of a switch, one step above `raised`.
    static let chosen = Color(hex: 0x3D3D41)
    /// A button that has to look like one by itself, and while it's pointed at.
    static let button = Color(hex: 0x2C2C30), pressed = Color(hex: 0x4A4A50)
    static let hairline = Color.white.opacity(0.11)
    /// A segment that isn't lit.
    static let unlit = Color(hex: 0x262628)
    /// A segment that is: white for the five hours, and the supplier's color for the week.
    static let lit = Color(hex: 0xE4E4E7)
    static func lit(week: Double, accent: UInt32) -> Color {
        func blend(_ from: UInt32, _ to: UInt32, _ shift: UInt32) -> Double {
            let a = Double(from >> shift & 0xFF), b = Double(to >> shift & 0xFF)
            return (a + (b - a) * min(max(week, 0), 1)) / 255
        }
        let a: UInt32 = 0xE4E4E7, b = accent
        return Color(.sRGB, red: blend(a, b, 16), green: blend(a, b, 8), blue: blend(a, b, 0))
    }
    static let primary = Color.white
    static let secondary = Color.white.opacity(0.65)
    /// This runs out early.
    static let warning = Color(hex: 0xFF6B5E)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// Everything measured is built from tiles, with the corners of a square in GitHub's contribution
/// graph: about a fifth of the short side, and never more than two points.
struct Tile: InsettableShape {
    nonisolated static let most: CGFloat = 2
    var inset: CGFloat = 0
    func path(in rect: CGRect) -> Path { Path(tile: rect.insetBy(dx: inset, dy: inset)) }
    func inset(by amount: CGFloat) -> Tile { Tile(inset: inset + amount) }
}

extension Path {
    init(tile rect: CGRect) {
        self.init()
        addTile(rect)
    }

    mutating func addTile(_ rect: CGRect) {
        let radius = min(min(rect.width, rect.height) * 0.2, Tile.most)
        addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius))
    }
}

extension Font {
    /// Figures are set wide, like the lettering on audio gear.
    static func figure(_ size: CGFloat) -> Font { .system(size: size, weight: .semibold).width(.expanded) }
}

extension NSFont {
    static func figure(_ size: CGFloat) -> NSFont { .systemFont(ofSize: size, weight: .semibold, width: .expanded) }
}

/// The models the app tells apart, in the order they stack.
enum ModelFamily: Int, CaseIterable, Identifiable, Codable {
    case opus, sonnet, fable, haiku, neon, carbon, helium, argon, hydrogen, flash, astra, sol, terra, luna, gpt, grok, other

    var id: Int { rawValue }

    init(model: String) {
        let name = model.lowercased()
        self = switch true {
        case name.contains("opus"): .opus
        case name.contains("sonnet"): .sonnet
        case name.contains("fable"): .fable
        case name.contains("haiku"): .haiku
        case name.contains("neon"): .neon
        case name.contains("carbon"): .carbon
        case name.contains("helium"): .helium
        case name.contains("argon"): .argon
        case name.contains("hydrogen"): .hydrogen
        case name.contains("flash"): .flash
        case name.contains("gpt") || name.contains("codex") || Self.isOpenAIReasoning(name): Self.openAI(name)
        case name.contains("grok"): .grok
        default: .other
        }
    }

    /// OpenAI's named models. The rest, older ones among them, are "GPT".
    private static func openAI(_ lowered: String) -> ModelFamily {
        let words = lowered.split { !$0.isLetter }
        return [astra, sol, terra, luna].first { words.contains(Substring($0.name.lowercased())) } ?? .gpt
    }

    private static func isOpenAIReasoning(_ lowered: String) -> Bool {
        for prefix in ["o1", "o3", "o4"] {
            if lowered == prefix || lowered.hasPrefix("\(prefix)-") || lowered.hasPrefix("\(prefix).") || lowered.hasPrefix("\(prefix)_") {
                return true
            }
        }
        return false
    }

    /// One for each maker's main models, for the palette previews in Settings, where they all wouldn't fit.
    static let swatches: [ModelFamily] = [.opus, .sonnet, .fable, .neon, .carbon, .gpt, .grok]

    var name: String {
        switch self {
        case .opus: "Opus"
        case .sonnet: "Sonnet"
        case .fable: "Fable"
        case .haiku: "Haiku"
        case .neon: "Neon"
        case .carbon: "Carbon"
        case .helium: "Helium"
        case .argon: "Argon"
        case .hydrogen: "Hydrogen"
        case .flash: "Flash"
        case .astra: "Astra"
        case .sol: "Sol"
        case .terra: "Terra"
        case .luna: "Luna"
        case .gpt: "GPT"
        case .grok: "Grok"
        case .other: "Other"
        }
    }
}
