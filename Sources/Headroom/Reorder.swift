import AppKit
import SwiftUI

/// One of several things in a row, or in a list, on its way to another place among them. The others make room
/// while it moves, and the new order is saved once it's let go.
struct Reorder: Equatable {
    let ids: [String]
    /// What each takes up along the way, with the space after it.
    let lengths: [CGFloat]
    let from: Int
    private(set) var offset: CGFloat = 0

    init(_ ids: [String], lengths: [CGFloat], from: Int) {
        (self.ids, self.lengths, self.from) = (ids, lengths, from)
    }

    /// No further than the first place or the last.
    mutating func move(by distance: CGFloat) {
        offset = min(max(distance, -lengths[..<from].reduce(0, +)), lengths[(from + 1)...].reduce(0, +))
    }

    /// The place it would take now. It passes a neighbour halfway.
    var target: Int {
        var passed: CGFloat = 0, place = from
        let step = offset < 0 ? -1 : 1
        while lengths.indices.contains(place + step), abs(offset) > passed + lengths[place + step] / 2 {
            place += step
            passed += lengths[place]
        }
        return place
    }

    /// The offset at which it lies exactly in that place.
    var rest: CGFloat {
        let to = target
        return to < from ? -lengths[to..<from].reduce(0, +) : lengths[(from + 1)..<(to + 1)].reduce(0, +)
    }

    func isMoving(_ id: String) -> Bool { ids[from] == id }

    /// How far something is from where it was.
    func shift(of id: String) -> CGFloat {
        guard let index = ids.firstIndex(of: id) else { return 0 }
        if index == from { return offset }
        let to = target
        return index > from && index <= to ? -lengths[from] : index < from && index >= to ? lengths[from] : 0
    }

    /// Whether it's the last one now.
    func isLast(_ id: String) -> Bool {
        let end = ids.count - 1
        return id == ids[target == end ? from : from == end ? end - 1 : end]
    }
}

extension View {
    /// Follows the pointer, or makes room for what does.
    func reorders(_ id: String, _ axis: Axis, _ drag: @escaping () -> Reorder?) -> some View {
        modifier(Reordering(id: id, axis: axis, drag: drag))
    }
}

extension Animation {
    /// For what makes room, and for what's let go. Both take as long, so one never cuts the other short.
    static var reorder: Animation { .smooth(duration: 0.26) }
}

/// Asks for the drag itself, so moving the pointer draws nothing again and only moves what's there.
private struct Reordering: ViewModifier {
    var id: String
    var axis: Axis
    var drag: () -> Reorder?

    func body(content: Content) -> some View {
        let drag = drag(), shift = drag?.shift(of: id) ?? 0, isMoving = drag?.isMoving(id) == true
        // As one piece: text that never animates would otherwise be there before the rest.
        content.geometryGroup()
            .background { if isMoving { cover } }
            .offset(x: axis == .horizontal ? shift : 0, y: axis == .vertical ? shift : 0)
            // Only the others glide. Once it's let go everything is where it belongs, so nothing may.
            .animation(drag == nil ? nil : .reorder, value: isMoving ? 0 : shift)
            .zIndex(isMoving ? 1 : 0)
    }

    /// Hides what it passes over, without a hard edge on its way.
    private var cover: some View {
        let clear = Color.black.opacity(0)
        return LinearGradient(
            stops: [.init(color: clear, location: 0), .init(color: .black, location: 0.12), .init(color: .black, location: 0.88), .init(color: clear, location: 1)],
            startPoint: axis == .horizontal ? .leading : .top, endPoint: axis == .horizontal ? .trailing : .bottom)
            .padding(axis == .horizontal ? .horizontal : .vertical, -8)
    }
}

/// Where a row can be picked up. It's AppKit's, because a drag on a SwiftUI view would move the window instead.
struct DragArea: NSViewRepresentable {
    var click: () -> Void = {}
    /// How far down it has been dragged, then nil once it's let go.
    var drag: (CGFloat?) -> Void

    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) { (view.click, view.drag) = (click, drag) }

    final class Area: NSView {
        var click: () -> Void = {}
        var drag: (CGFloat?) -> Void = { _ in }
        private var start: CGFloat?
        private var isDragging = false

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func isAccessibilityElement() -> Bool { false }
        override func mouseDown(with event: NSEvent) { (start, isDragging) = (event.locationInWindow.y, false) }
        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            let distance = start - event.locationInWindow.y
            if isDragging { return drag(distance) }
            guard abs(distance) > 3 else { return }
            // From here on, so it doesn't jump by what it took to notice.
            (self.start, isDragging) = (event.locationInWindow.y, true)
            drag(0)
        }
        override func mouseUp(with event: NSEvent) {
            if isDragging { drag(nil) } else if bounds.contains(convert(event.locationInWindow, from: nil)) { click() }
            (start, isDragging) = (nil, false)
        }
    }
}

extension View {
    /// Whether the pointer is over it. macOS says so once on the way in and once on the way out, whatever is drawn inside,
    /// where SwiftUI's own flickers over a chart.
    func pointed(_ isPointed: Binding<Bool>) -> some View { overlay { PointerArea(isPointed: isPointed).accessibilityHidden(true) } }
}

private struct PointerArea: NSViewRepresentable {
    @Binding var isPointed: Bool

    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) { view.tell = { isPointed = $0 } }

    final class Area: NSView {
        var tell: (Bool) -> Void = { _ in }

        override init(frame: NSRect) {
            super.init(frame: frame)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        /// Clicks are for what's below.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { tell(true) }
        override func mouseExited(with event: NSEvent) { tell(false) }
    }
}
