import SwiftUI

/// One line under the notch, for two seconds after launch: the app is on, and here's what it knows.
struct Greeting: View {
    var gauges: [Gauge]
    var notchHeight: CGFloat
    var isOpen: Bool

    static let size = CGSize(width: 264, height: 46)
    private static let rows = 6

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Headroom is on").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Text("Point at the notch").font(.system(size: 11)).foregroundStyle(Surface.secondary)
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                ForEach(gauges) { gauge in
                    Levels(level: isOpen ? Double(gauge.fiveHour.lit(of: Self.rows)) : 0, color: gauge.colors(week: false)[0].0)
                        .frame(width: 14)
                }
            }
            .frame(height: 28)
            // A beat after the panel, so the eye is there when they light.
            .animation(.linear(duration: 0.35).delay(0.25), value: isOpen)
        }
        .lineLimit(1)
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .frame(width: Self.size.width, height: Self.size.height)
        .padding(.top, notchHeight)
        .accessibilityElement(children: .combine)
    }

    private struct Levels: View, Animatable {
        var level: Double
        var color: Color
        nonisolated var animatableData: Double {
            get { level }
            set { level = newValue }
        }

        var body: some View {
            let unlit = Surface.unlit
            Canvas { context, size in
                let step = (size.height + 1.5) / CGFloat(Greeting.rows)
                for i in 0..<Greeting.rows {
                    let row = CGRect(x: 0, y: size.height + 1.5 - CGFloat(i + 1) * step, width: size.width, height: step - 1.5)
                    context.fill(Path(tile: row), with: .color(level >= Double(i) + 0.5 ? color : unlit))
                }
            }
        }
    }
}
