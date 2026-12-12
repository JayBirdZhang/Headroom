import SwiftUI

/// Text whose digits turn like an odometer's when they change. A digit is covered by the
/// edge of its own slot. It's all one drawing, so old and new never overlap.
struct RollingText: View {
    var text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ text: String) { self.text = text }

    private static func extractDigits(from text: String) -> [Double] {
        var digits = [Double]()
        for character in text.reversed() {
            if let value = character.wholeNumberValue { digits.append(Double(value)) }
        }
        return digits
    }

    var body: some View {
        // Counted from the right, so the ones stay the ones when the number gets longer.
        let digits = Self.extractDigits(from: text)
        Odometer(text: text, places: digits.count, digits: Steps(digits))
            .animation(reduceMotion ? nil : .timingCurve(0.25, 0.8, 0.3, 1, duration: 0.32), value: text)
            .accessibilityElement()
            .accessibilityLabel(text)
    }
}

private struct Odometer: View, Animatable {
    private static let digitTexts = (0...9).map { Text("\($0)") }

    var text: String
    var places: Int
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
                var place = places
                for character in text {
                    guard let digit = character.wholeNumberValue, (0...9).contains(digit) else {
                        let glyph = context.resolve(Text(String(character)))
                        let width = glyph.measure(in: size).width
                        context.draw(glyph, at: CGPoint(x: x, y: 0), anchor: .topLeading)
                        x += width
                        continue
                    }
                    let glyph = context.resolve(Self.digitTexts[digit])
                    let width = glyph.measure(in: size).width
                    defer { x += width }
                    place -= 1
                    let value = place < digits.values.count ? min(max(digits.values[place], 0), 9) : 0
                    let low = value.rounded(.down), part = value - low
                    let lowIndex = Int(low)
                    var slot = context
                    slot.clip(to: Path(CGRect(x: x - 1, y: 0, width: width + 2, height: size.height)))
                    // A digit that's new to the number rolls in from nothing, not from a zero in front.
                    let isBlank = lowIndex == 0 && digit != 0 && place == places - 1
                    if !isBlank {
                        if lowIndex == digit {
                            slot.draw(glyph, at: CGPoint(x: x + width / 2, y: -part * size.height), anchor: .top)
                        } else {
                            slot.draw(Self.digitTexts[lowIndex], at: CGPoint(x: x + width / 2, y: -part * size.height), anchor: .top)
                        }
                    }
                    if part > 0.001, lowIndex < 9 {
                        slot.draw(Self.digitTexts[lowIndex + 1], at: CGPoint(x: x + width / 2, y: (1 - part) * size.height), anchor: .top)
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
