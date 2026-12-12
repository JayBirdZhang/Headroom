#if DEBUG
import AppKit
import Metal
import QuartzCore
import SwiftUI

/// Draws a view with real Liquid Glass to a file, over a stand-in desktop. The usual renderer leaves
/// glass out, so this hands the view's layers to Metal. Nothing goes on screen.
@MainActor
enum GlassShot {
    static let desktops = ["bright": "Big Sur Graphic Light", "dark": "The Lake Dark", "busy": "Ventura Graphic Light"]

    static func write(_ view: some View, over desktop: String, size: CGSize, to file: URL) {
        let picture = NSImage(contentsOfFile: "/System/Library/Desktop Pictures/.thumbnails/\(desktop).heic")
        let stage = ZStack {
            if let picture { Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill).frame(width: size.width, height: size.height).clipped() }
            // A page of text behind one half, the hardest thing to read through.
            VStack(alignment: .leading, spacing: 7) {
                ForEach(0..<60) { i in Capsule().fill(.black.opacity(0.75)).frame(width: 130 + CGFloat(i * 67 % 120), height: 5) }
            }
            .padding(20).background(.white).frame(width: size.width, height: size.height - 40, alignment: .topTrailing).clipped().offset(y: 34)
            view
        }
        .frame(width: size.width, height: size.height)
        .environment(\.isSnapshot, true).environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: stage)
        host.wantsLayer = true
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))

        let wide = Int(size.width * 2), high = Int(size.height * 2)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: wide, height: high, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let layer = host.layer, let texture = MTLCreateSystemDefaultDevice()?.makeTexture(descriptor: descriptor) else { return print("no Metal") }
        let root = CALayer()
        root.frame = CGRect(x: 0, y: 0, width: wide, height: high)
        layer.removeFromSuperlayer()
        root.addSublayer(layer)
        layer.anchorPoint = .zero
        // Metal's picture starts at the top.
        layer.position = CGPoint(x: 0, y: high)
        layer.transform = CATransform3DMakeScale(2, -2, 1)
        let renderer = CARenderer(mtlTexture: texture)
        renderer.layer = root
        renderer.bounds = root.frame
        CATransaction.flush()
        for _ in 0..<3 {
            renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
            renderer.addUpdate(renderer.bounds)
            renderer.render()
            renderer.endFrame()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        var bytes = [UInt8](repeating: 0, count: wide * high * 4)
        texture.getBytes(&bytes, bytesPerRow: wide * 4, from: MTLRegionMake2D(0, 0, wide, high), mipmapLevel: 0)
        let image = bytes.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: wide * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.makeImage()
        }
        guard let image else { return }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: file)
    }
}
#endif
