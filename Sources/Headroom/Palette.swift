import SwiftUI

/// The dashboard's colors: one for each model, and a green and red for lines added and removed.
///
/// Catppuccin and Tokyo Night are published palettes (credits in the README) and Apple is the system's
/// own colours. In those two some pairs look alike to colour-blind eyes, so the dashboard always
/// names the models too.
enum Palette: String, CaseIterable, Identifiable {
    case makers, catppuccin, tokyoNight, lagoon, orchid, apple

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

    /// In `ModelFamily` order: Opus, Sonnet, Fable, Neon, Carbon, GPT, Grok.
    private var hues: [UInt32] {
        switch self {
        // Frappé, the softer of Catppuccin's dark flavours.
        case .catppuccin: [0xCA9EE6, 0x81C8BE, 0xEA999C, 0x8CAAEE, 0xE5C890, 0xA6D189, 0xEF9F76]
        case .tokyoNight: [0x7AA2F7, 0x73DACA, 0xF7768E, 0xBB9AF7, 0xE0AF68, 0x9ECE6A, 0xFF9E64]
        // Lagoon & Orchid keep every pair of models separated across protanopia, deuteranopia and tritanopia.
        case .lagoon: [0x09C9B2, 0x8D65D4, 0xD63190, 0x4FA8FB, 0xC8AF3D, 0x4C905C, 0xD88490]
        case .orchid: [0x8560E4, 0xD95198, 0x9AB3F7, 0x3694C2, 0x58D5C4, 0xE6C255, 0x6C8448]
        // System blue, mint, orange, purple, yellow, green and pink.
        case .apple: [0x0091FF, 0x00DAC3, 0xFF9230, 0xDB34F2, 0xFFD600, 0x32D74B, 0xFF375F]
        // Warm for Claude, blue for Google, green for OpenAI, violet for xAI.
        case .makers: [0xD97757, 0xE8C07D, 0xB3536A, 0x5B8DEF, 0x86C5DA, 0x5CB88A, 0x9E86E8]
        }
    }

    var added: Color {
        switch self {
        case .catppuccin: Color(hex: 0x9BDD6E)
        case .tokyoNight: Color(hex: 0x95DB4F)
        case .lagoon, .orchid: Color(hex: 0x4FD98F)
        case .apple: Color(hex: 0x30D158)
        case .makers: Color(hex: 0x7FD45F)
        }
    }

    var removed: Color {
        switch self {
        case .catppuccin: Color(hex: 0xF76D70)
        case .tokyoNight: Color(hex: 0xFF5F7C)
        case .lagoon, .orchid: Color(hex: 0xFA6A8A)
        case .apple: Color(hex: 0xFF5A50)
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

/// The models the app tells apart, in the order they stack.
enum ModelFamily: Int, CaseIterable, Identifiable, Codable {
    case opus, sonnet, fable, neon, carbon, gpt, grok, other

    var id: Int { rawValue }

    init(model: String) {
        if let asciiMatch = Self.matchASCII(model) {
            self = asciiMatch
            return
        }
        let name = model.lowercased()
        self = switch true {
        case name.contains("opus"): .opus
        case name.contains("sonnet"): .sonnet
        case name.contains("fable"): .fable
        case name.contains("neon"): .neon
        case name.contains("carbon"): .carbon
        case name.contains("gpt") || name.contains("codex") || Self.isOpenAIReasoning(name): .gpt
        case name.contains("grok"): .grok
        default: .other
        }
    }

    private static func isOpenAIReasoning(_ lowered: String) -> Bool {
        for prefix in ["o1", "o3", "o4"] {
            if lowered == prefix || lowered.hasPrefix("\(prefix)-") || lowered.hasPrefix("\(prefix).") || lowered.hasPrefix("\(prefix)_") {
                return true
            }
        }
        return false
    }

    private static func matchASCII(_ model: String) -> ModelFamily? {
        var str = model
        return str.withUTF8 { buf -> ModelFamily? in
            let n = buf.count
            guard let base = buf.baseAddress else { return .other }
            for i in 0..<n where base[i] >= 0x80 { return nil }
            var found: UInt16 = 0
            // Bit flags: 1=opus, 2=sonnet, 4=fable, 8=neon, 16=carbon, 32=gpt, 64=grok (precedence: lowest bit).
            if n >= 2, (base[0] | 0x20) == 0x6F { // 'o' -> o1/o3/o4 reasoning models
                let d = base[1]
                if d == 0x31 || d == 0x33 || d == 0x34 {
                    if n == 2 || base[2] == 0x2D || base[2] == 0x2E || base[2] == 0x5F {
                        found |= 32
                    }
                }
            }
            var i = 0
            while i + 3 <= n {
                let c0 = base[i] | 0x20
                if c0 == 0x6F && i + 4 <= n { // 'o' -> opus
                    if (base[i + 1] | 0x20) == 0x70 && (base[i + 2] | 0x20) == 0x75 && (base[i + 3] | 0x20) == 0x73 {
                        return .opus
                    }
                } else if c0 == 0x73 && (found & 2) == 0 && i + 6 <= n { // 's' -> sonnet
                    if (base[i + 1] | 0x20) == 0x6F && (base[i + 2] | 0x20) == 0x6E &&
                       (base[i + 3] | 0x20) == 0x6E && (base[i + 4] | 0x20) == 0x65 && (base[i + 5] | 0x20) == 0x74 {
                        found |= 2
                    }
                } else if c0 == 0x66 && (found & 6) == 0 && i + 5 <= n { // 'f' -> fable
                    if (base[i + 1] | 0x20) == 0x61 && (base[i + 2] | 0x20) == 0x62 &&
                       (base[i + 3] | 0x20) == 0x6C && (base[i + 4] | 0x20) == 0x65 {
                        found |= 4
                    }
                } else if c0 == 0x6E && (found & 14) == 0 && i + 4 <= n { // 'n' -> neon
                    if (base[i + 1] | 0x20) == 0x65 && (base[i + 2] | 0x20) == 0x6F && (base[i + 3] | 0x20) == 0x6E {
                        found |= 8
                    }
                } else if c0 == 0x63 && (found & 30) == 0 && i + 6 <= n { // 'c' -> carbon
                    if (base[i + 1] | 0x20) == 0x61 && (base[i + 2] | 0x20) == 0x72 &&
                       (base[i + 3] | 0x20) == 0x62 && (base[i + 4] | 0x20) == 0x6F && (base[i + 5] | 0x20) == 0x6E {
                        found |= 16
                    } else if (found & 62) == 0 && i + 5 <= n &&
                              (base[i + 1] | 0x20) == 0x6F && (base[i + 2] | 0x20) == 0x64 &&
                              (base[i + 3] | 0x20) == 0x65 && (base[i + 4] | 0x20) == 0x78 {
                        found |= 32 // codex
                    }
                } else if c0 == 0x63 && (found & 62) == 0 && i + 5 <= n { // 'c' -> codex (at last 5 bytes)
                    if (base[i + 1] | 0x20) == 0x6F && (base[i + 2] | 0x20) == 0x64 &&
                       (base[i + 3] | 0x20) == 0x65 && (base[i + 4] | 0x20) == 0x78 {
                        found |= 32
                    }
                } else if c0 == 0x67 { // 'g' -> gpt or grok
                    if (found & 62) == 0 && (base[i + 1] | 0x20) == 0x70 && (base[i + 2] | 0x20) == 0x74 {
                        found |= 32
                    } else if (found & 126) == 0 && i + 4 <= n &&
                              (base[i + 1] | 0x20) == 0x72 && (base[i + 2] | 0x20) == 0x6F &&
                              (base[i + 3] | 0x20) == 0x6B {
                        found |= 64
                    }
                }
                i += 1
            }
            if (found & 2) != 0 { return .sonnet }
            if (found & 4) != 0 { return .fable }
            if (found & 8) != 0 { return .neon }
            if (found & 16) != 0 { return .carbon }
            if (found & 32) != 0 { return .gpt }
            if (found & 64) != 0 { return .grok }
            return .other
        }
    }

    var name: String {
        switch self {
        case .opus: "Opus"
        case .sonnet: "Sonnet"
        case .fable: "Fable"
        case .neon: "Neon"
        case .carbon: "Carbon"
        case .gpt: "GPT"
        case .grok: "Grok"
        case .other: "Other"
        }
    }
}
