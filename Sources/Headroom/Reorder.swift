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
    func reorders(_ id: String, _ drag: Reorder?, _ axis: Axis) -> some View {
        let shift = drag?.shift(of: id) ?? 0, isMoving = drag?.isMoving(id) == true
        return background(isMoving ? Color.black : .clear)
            .offset(x: axis == .horizontal ? shift : 0, y: axis == .vertical ? shift : 0)
            // Only the others glide. Once it's let go everything is where it belongs, so nothing may.
            .animation(drag == nil ? nil : .easeOut(duration: 0.15), value: isMoving ? 0 : shift)
            .zIndex(isMoving ? 1 : 0)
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
            if abs(distance) > 3 { isDragging = true }
            if isDragging { drag(distance) }
        }
        override func mouseUp(with event: NSEvent) {
            if isDragging { drag(nil) } else if bounds.contains(convert(event.locationInWindow, from: nil)) { click() }
            (start, isDragging) = (nil, false)
        }
    }
}
