// Draws what's behind the icons in the disk image: where each one sits, and an arrow between them in the app's own
// segments. Run by make-dmg.sh.
//
//   swift Scripts/dmg-background.swift <folder> [note under the icons]
//
// The places have to match ICONS in dmg-layout.py. Finder writes the names under the icons in black or white,
// depending on the Mac's appearance, so they get a strip of grey that both can be read on.
import AppKit

let size = NSSize(width: 600, height: 440), iconY: CGFloat = 190, icons: [CGFloat] = [160, 440]
let note = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : ""

func text(_ words: String, y: CGFloat, font: NSFont, white: CGFloat) {
    let centered = NSMutableParagraphStyle()
    centered.alignment = .center
    centered.lineSpacing = 3
    (words as NSString).draw(
        with: NSRect(x: 40, y: y, width: size.width - 80, height: 60), options: .usesLineFragmentOrigin,
        attributes: [.font: font, .foregroundColor: NSColor(white: white, alpha: 1), .paragraphStyle: centered])
}

func fill(_ rect: NSRect, radius: CGFloat, white: CGFloat) {
    NSColor(white: white, alpha: 1).setFill()
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
}

func draw() {
    NSColor.black.setFill()
    NSRect(origin: .zero, size: size).fill()
    text("Drag Headroom into Applications", y: 34, font: .systemFont(ofSize: 18, weight: .medium, width: .expanded), white: 1)

    for x in icons {
        let card = NSRect(x: x - 84, y: iconY - 80, width: 168, height: 184)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: card, xRadius: 16, yRadius: 16).addClip()
        fill(card, radius: 0, white: 0.11)
        fill(NSRect(x: card.minX, y: card.maxY - 38, width: card.width, height: 38), radius: 0, white: 0.465)
        NSGraphicsContext.restoreGraphicsState()
    }

    // Segments that light up on the way to Applications.
    let tile: CGFloat = 10, step: CGFloat = 13, levels: [CGFloat] = [0.2, 0.3, 0.45, 0.65, 0.85]
    var x = size.width / 2 - (step * 7 - 3) / 2
    for level in levels {
        fill(NSRect(x: x, y: iconY - tile / 2, width: tile, height: tile), radius: 2, white: level)
        x += step
    }
    for (column, rows) in [(0, -2...2), (1, -1...1), (2, 0...0)] {
        for row in rows {
            fill(NSRect(x: x + CGFloat(column) * step - step, y: iconY - tile / 2 + CGFloat(row) * step, width: tile, height: tile), radius: 2, white: 1)
        }
    }
    text(note, y: 326, font: .systemFont(ofSize: 12), white: 0.62)
}

for scale in [1, 2] {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = size
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let flip = NSAffineTransform()
    flip.translateX(by: 0, yBy: size.height)
    flip.scaleX(by: 1, yBy: -1)
    flip.concat()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: NSGraphicsContext.current!.cgContext, flipped: true)
    draw()
    let file = URL(filePath: CommandLine.arguments[1]).appending(path: scale == 1 ? "background.png" : "background@2x.png")
    try! bitmap.representation(using: .png, properties: [:])!.write(to: file)
}
