import SwiftUI

/// Text whose digits turn like an odometer's when they change. Nothing fades: a digit is only ever
/// covered by the edge of its own slot. It's all one drawing, so old and new never overlap.
struct RollingText: View {
    var text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ text: String) { self.text = text }

    var body: some View {
        // Counted from the right, so the ones stay the ones when the number gets longer.
        let digits = text.reversed().compactMap { $0.wholeNumberValue.map(Double.init) }
        Odometer(text: text, digits: Steps(digits))
            .animation(reduceMotion ? nil : .timingCurve(0.25, 0.8, 0.3, 1, duration: 0.32), value: text)
            .accessibilityElement()
            .accessibilityLabel(text)
    }
}

private struct Odometer: View, Animatable {
    var text: String
    /// 3.5 is halfway between 3 and 4.
    var digits: Steps
    nonisolated var animatableData: Steps {
        get { digits }
        set { digits = newValue }
    }

    var body: some View {
        // The real text sets the size and the baseline.
        Text(text).fixedSize().hidden().overlay {
            Canvas { context, size in
                var x: CGFloat = 0
                let places = text.count { $0.wholeNumberValue != nil }
                var place = places
                for character in text {
                    let glyph = context.resolve(Text(String(character)))
                    let width = glyph.measure(in: size).width
                    defer { x += width }
                    guard character.wholeNumberValue != nil else {
                        context.draw(glyph, at: CGPoint(x: x, y: 0), anchor: .topLeading)
                        continue
                    }
                    place -= 1
                    let value = place < digits.values.count ? min(max(digits.values[place], 0), 9) : 0
                    let low = value.rounded(.down), part = value - low
                    var slot = context
                    slot.clip(to: Path(CGRect(x: x - 1, y: 0, width: width + 2, height: size.height)))
                    // A digit that's new to the number rolls in from nothing, not from a zero in front.
                    let isBlank = low == 0 && character != "0" && place == places - 1
                    if !isBlank { slot.draw(Text("\(Int(low))"), at: CGPoint(x: x + width / 2, y: -part * size.height), anchor: .top) }
                    if part > 0.001 {
                        slot.draw(Text("\(Int(low) + 1)"), at: CGPoint(x: x + width / 2, y: (1 - part) * size.height), anchor: .top)
                    }
                }
            }
            // Room to the right, because the frame may still be growing when the new digits are drawn.
            .padding(.trailing, -120)
        }
    }
}

/// A row of numbers SwiftUI can animate. A missing one counts as zero.
struct Steps: VectorArithmetic {
    var values: [Double] = []

    init() {}
    init(_ values: [Double]) { self.values = values }

    static let zero = Steps()
    var magnitudeSquared: Double { values.reduce(0) { $0 + $1 * $1 } }
    mutating func scale(by rhs: Double) { for i in values.indices { values[i] *= rhs } }
    static func + (a: Self, b: Self) -> Self { combine(a, b, +) }
    static func - (a: Self, b: Self) -> Self { combine(a, b, -) }

    private static func combine(_ a: Self, _ b: Self, _ f: (Double, Double) -> Double) -> Self {
        Steps((0..<max(a.values.count, b.values.count)).map {
            f($0 < a.values.count ? a.values[$0] : 0, $0 < b.values.count ? b.values[$0] : 0)
        })
    }
}
