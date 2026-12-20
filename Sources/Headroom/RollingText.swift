import SwiftUI

/// Text whose digits turn like an odometer's when they change. Each one slides out at the top or bottom edge, so old
/// and new never overlap.
struct RollingText: View {
    var text: String
    var font: NSFont
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ text: String, font: NSFont) { self.text = text; self.font = font }

    var body: some View {
        // Counted from the right, so the ones stay the ones when the number gets longer.
        let digits = text.reversed().compactMap(\.wholeNumberValue).map(Double.init)
        Odometer(text: text, font: font, digits: Steps(digits))
            .animation(reduceMotion ? nil : .timingCurve(0.25, 0.8, 0.3, 1, duration: 0.32), value: text)
            .accessibilityElement()
            .accessibilityLabel(text)
    }
}

struct Odometer: View, Animatable {
    var text: String
    var font: NSFont
    /// From the right. 3.5 is halfway between 3 and 4.
    var digits: Steps
    nonisolated var animatableData: Steps {
        get { digits }
        set { digits = newValue }
    }

    /// What each character shows, a number for a digit.
    private var shown: [(character: Character, digit: Int?, value: Double)] {
        var place = text.count { $0.wholeNumberValue != nil }
        return text.map { character in
            guard let digit = character.wholeNumberValue else { return (character, nil, 0) }
            place -= 1
            return (character, digit, place < digits.values.count ? min(max(digits.values[place], 0), 9) : 0)
        }
    }

    var body: some View {
        let shown = shown, isSettled = shown.allSatisfy { $0.digit == nil || abs($0.value - Double($0.digit!)) <= 0.001 }
        // The real text sets the size and the baseline, and shows at rest. The rest is one drawing, as a view for every
        // digit takes several times longer. Both are always there: SwiftUI would fade from one to the other.
        let drawing = isSettled ? Path() : drawing(of: shown), ascent = font.ascender
        Text(text).fixedSize().opacity(isSettled ? 1 : 0)
            .overlay(alignment: Alignment(horizontal: .leading, vertical: .firstTextBaseline)) {
                DrawnShape { _ in drawing }.frame(width: 1, height: 1).alignmentGuide(.firstTextBaseline) { _ in ascent }
            }
            .padding(.horizontal, 2).clipped().padding(.horizontal, -2)
            .font(Font(font as CTFont))
            .transaction { $0.animation = nil }
    }

    /// Every character where the whole text has it, as the font moves some pairs closer together, so the number doesn't
    /// shift as it settles.
    private func drawing(of shown: [(character: Character, digit: Int?, value: Double)]) -> Path {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        let height = font.ascender - font.descender + font.leading
        var path = Path(), index = 0, isFirst = true
        for (character, digit, value) in shown {
            let x = CTLineGetOffsetForStringIndex(line, index, nil), own = Glyph.of(character, in: font)
            index += character.utf16.count
            func add(_ glyph: Glyph, down: CGFloat) {
                path.addPath(glyph.path, transform: CGAffineTransform(
                    translationX: x + (own.width - glyph.width) / 2, y: font.ascender + down * height))
            }
            guard let digit else { add(own, down: 0); continue }
            let low = value.rounded(.down), part = value - low
            // A digit that's new to the number rolls in from nothing, not from a zero in front.
            if !(low == 0 && digit != 0 && isFirst) { add(Glyph.digit(Int(low), in: font), down: -part) }
            if part > 0.001, low < 9 { add(Glyph.digit(Int(low) + 1, in: font), down: 1 - part) }
            isFirst = false
        }
        return path
    }
}

/// The outline of a character, standing on zero.
private struct Glyph {
    var path: Path
    var width: CGFloat

    @MainActor private static var known: [NSFont: [Character: Glyph]] = [:]

    @MainActor static func digit(_ digit: Int, in font: NSFont) -> Glyph { of(Character("\(digit)"), in: font) }

    @MainActor static func of(_ character: Character, in font: NSFont) -> Glyph {
        if let glyph = known[font]?[character] { return glyph }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(character), attributes: [.font: font]))
        let outline = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            // The run's own font, as it may be a fallback.
            let attributes = CTRunGetAttributes(run) as? [NSAttributedString.Key: Any], used = (attributes?[.font] as? NSFont ?? font) as CTFont
            var glyphs = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run)), places = [CGPoint](repeating: .zero, count: glyphs.count)
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            CTRunGetPositions(run, CFRange(), &places)
            for (glyph, place) in zip(glyphs, places) {
                guard let shape = CTFontCreatePathForGlyph(used, glyph, nil) else { continue }
                outline.addPath(shape, transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: place.x, ty: -place.y))
            }
        }
        let glyph = Glyph(path: Path(outline), width: CTLineGetTypographicBounds(line, nil, nil, nil))
        known[font, default: [:]][character] = glyph
        return glyph
    }
}

/// A row of numbers SwiftUI can animate. A missing one counts as zero.
struct Steps: VectorArithmetic {
    var values: [Double] = []

    init() {}
    init(_ values: [Double]) { self.values = values }

    static let zero = Steps()

    var magnitudeSquared: Double {
        var sum = 0.0
        for value in values { sum += value * value }
        return sum
    }

    mutating func scale(by rhs: Double) {
        for i in values.indices { values[i] *= rhs }
    }

    static func + (a: Self, b: Self) -> Self {
        if a.values.isEmpty { return b }
        if b.values.isEmpty { return a }
        let count = max(a.values.count, b.values.count)
        return Steps(Array(unsafeUninitializedCapacity: count) { buffer, initializedCount in
            for i in 0..<count {
                let lhs = i < a.values.count ? a.values[i] : 0
                let rhs = i < b.values.count ? b.values[i] : 0
                buffer[i] = lhs + rhs
            }
            initializedCount = count
        })
    }

    static func - (a: Self, b: Self) -> Self {
        if b.values.isEmpty { return a }
        let count = max(a.values.count, b.values.count)
        return Steps(Array(unsafeUninitializedCapacity: count) { buffer, initializedCount in
            for i in 0..<count {
                let lhs = i < a.values.count ? a.values[i] : 0
                let rhs = i < b.values.count ? b.values[i] : 0
                buffer[i] = lhs - rhs
            }
            initializedCount = count
        })
    }

    static func += (a: inout Self, b: Self) {
        if b.values.isEmpty { return }
        if a.values.count < b.values.count {
            a.values.append(contentsOf: repeatElement(0.0, count: b.values.count - a.values.count))
        }
        for i in b.values.indices { a.values[i] += b.values[i] }
    }

    static func -= (a: inout Self, b: Self) {
        if b.values.isEmpty { return }
        if a.values.count < b.values.count {
            a.values.append(contentsOf: repeatElement(0.0, count: b.values.count - a.values.count))
        }
        for i in b.values.indices { a.values[i] -= b.values[i] }
    }
}
