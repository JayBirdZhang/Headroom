import SwiftUI

/// A single `Shape` built from a closure, avoiding `Canvas` and `GeometryReader`.
struct DrawnShape: Shape {
    var build: @Sendable (CGRect) -> Path
    func path(in rect: CGRect) -> Path { build(rect) }
}

/// Draws vector layers with SwiftUI `Path` shapes instead of `Canvas`, avoiding the Metal
/// renderer that `Canvas` pulls in.
struct VectorDrawing: View {
    struct Layers {
        enum Kind {
            case fill(Path, Color, Double)
            case gradient(Path, Gradient, UnitPoint, UnitPoint, Double)
            case stroke(Path, Color, StrokeStyle, Double)
        }

        var items: [Kind] = []
        var clipRect: CGRect?

        mutating func fill(_ path: Path, with color: Color, opacity: Double = 1) {
            guard !path.isEmpty, opacity > 0 else { return }
            items.append(.fill(path, color, opacity))
        }

        mutating func fill(_ path: Path, gradient: Gradient, start: UnitPoint, end: UnitPoint, opacity: Double = 1) {
            guard !path.isEmpty, opacity > 0 else { return }
            items.append(.gradient(path, gradient, start, end, opacity))
        }

        mutating func stroke(_ path: Path, with color: Color, lineWidth: CGFloat = 1, opacity: Double = 1) {
            stroke(path, with: color, style: StrokeStyle(lineWidth: lineWidth), opacity: opacity)
        }

        mutating func stroke(_ path: Path, with color: Color, style: StrokeStyle, opacity: Double = 1) {
            guard !path.isEmpty, opacity > 0 else { return }
            items.append(.stroke(path, color, style, opacity))
        }
    }

    private let size: CGSize
    private let layers: Layers

    init(size: CGSize, _ build: (inout Layers) -> Void) {
        self.size = size
        var layers = Layers()
        if size.width > 0, size.height > 0 { build(&layers) }
        self.layers = layers
    }

    var body: some View {
        let stack = ZStack(alignment: .topLeading) {
            ForEach(layers.items.indices, id: \.self) { index in
                switch layers.items[index] {
                case let .fill(path, color, opacity):
                    if opacity < 1 {
                        path.fill(color).opacity(opacity)
                    } else {
                        path.fill(color)
                    }
                case let .gradient(path, gradient, start, end, opacity):
                    let filled = path.fill(LinearGradient(gradient: gradient, startPoint: start, endPoint: end))
                    if opacity < 1 {
                        filled.opacity(opacity)
                    } else {
                        filled
                    }
                case let .stroke(path, color, style, opacity):
                    if opacity < 1 {
                        path.stroke(color, style: style).opacity(opacity)
                    } else {
                        path.stroke(color, style: style)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .transaction { $0.animation = nil }

        if let clip = layers.clipRect {
            stack.clipShape(ClipRectShape(rect: clip))
        } else {
            stack
        }
    }
}

private struct ClipRectShape: Shape {
    var rect: CGRect
    func path(in _: CGRect) -> Path { Path(rect) }
}
