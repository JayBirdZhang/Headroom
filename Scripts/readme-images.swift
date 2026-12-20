// Frames the pictures from `Headroom --snapshot` for the README. Run by readme-images.sh.
import AppKit
import SwiftUI

let shots = URL(fileURLWithPath: CommandLine.arguments[1]), out = URL(fileURLWithPath: CommandLine.arguments[2])

func shot(_ name: String) -> NSImage {
    guard let image = NSImage(contentsOf: shots.appendingPathComponent("\(name).png")), let pixels = image.representations.first else {
        fatalError("no snapshot called \(name)")
    }
    image.size = CGSize(width: pixels.pixelsWide / 2, height: pixels.pixelsHigh / 2)
    return image
}

@MainActor func save(_ view: some View, _ name: String) {
    let renderer = ImageRenderer(content: view.environment(\.colorScheme, .dark))
    renderer.scale = 2
    guard let image = renderer.cgImage, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        fatalError("couldn't draw \(name)")
    }
    try! png.write(to: out.appendingPathComponent("\(name).png"))
}

func rgb(_ hex: Int) -> Color {
    Color(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
}

/// Dusk, muted so that the model colors stay the brightest thing in the picture.
struct Wallpaper: View {
    var body: some View {
        LinearGradient(colors: [rgb(0x33475A), rgb(0x6F8794), rgb(0xC3B3A2), rgb(0xD9A987)], startPoint: .top, endPoint: .bottom)
    }
}

/// The top of a MacBook's screen, with the glance open.
struct Hero: View {
    var body: some View {
        ZStack(alignment: .top) {
            Wallpaper()
            HStack(spacing: 16) {
                Image(systemName: "apple.logo").font(.system(size: 14))
                Text("Finder").fontWeight(.bold)
                Text("File")
                Text("Edit")
                Spacer()
                Image(systemName: "battery.75percent")
                Image(systemName: "wifi")
                Text("9:41 AM")
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .frame(height: 32)
            Image(nsImage: shot("glance-rings-makers"))
        }
        .frame(width: 896, height: 340, alignment: .top)
        .clipShape(.rect(topLeadingRadius: 14, topTrailingRadius: 14))
        .padding([.top, .horizontal], 12)
        .background(.black, in: .rect(topLeadingRadius: 26, topTrailingRadius: 26))
        .overlay {
            UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26).strokeBorder(.white.opacity(0.22), lineWidth: 1)
                .mask(LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom))
        }
    }
}

/// A window as it looks on screen: the page runs up behind the title bar.
struct Window: View {
    var name: String
    /// The dashboard can be minimized, Settings only closed. The other buttons are grey, as macOS draws them.
    var buttons = [0xFF5F57, 0xFEBC2E, 0x4B4B4D]
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ForEach(0..<3) { Circle().fill(rgb(buttons[$0])).frame(width: 12, height: 12) }
                Spacer()
            }
            .padding(.leading, 12)
            .frame(height: 28)
            Image(nsImage: shot(name))
        }
        .fixedSize()
        .background(.black)
        .clipShape(.rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.2), lineWidth: 1) }
        .padding(1)
    }
}

/// One glance on a piece of wallpaper. They all get the same height, so they line up in a table.
struct Tile: View {
    var name: String
    var height: CGFloat = 330
    var body: some View {
        Image(nsImage: shot(name))
            .frame(width: 580, height: height, alignment: .top)
            .background(Wallpaper())
            .clipShape(.rect(cornerRadius: 14))
    }
}

/// The same days in every palette: the chart alone, since it has all five models in it.
struct Palettes: View {
    static let rows = [[("makers", "Makers"), ("tokyoNight", "Tokyo Night")],
                       [("lagoon", "Lagoon"), ("orchid", "Orchid")]]
    /// Where the bars are in the dashboard.
    static let chart = CGRect(x: 32, y: 126, width: 492, height: 212)

    var body: some View {
        VStack(spacing: 12) {
            ForEach(0..<2) { row in
                HStack(spacing: 12) { ForEach(Self.rows[row], id: \.0) { card($0, $1) } }
            }
        }
        .padding(1)
    }

    private func card(_ id: String, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
            Image(nsImage: shot("dashboard-30-\(id)"))
                .offset(x: -Self.chart.minX, y: -Self.chart.minY)
                .frame(width: Self.chart.width, height: Self.chart.height, alignment: .topLeading)
                .clipped()
                .scaleEffect(0.5, anchor: .topLeading)
                .frame(width: Self.chart.width / 2, height: Self.chart.height / 2, alignment: .topLeading)
        }
        .padding(20)
        .background(.black, in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.16), lineWidth: 1) }
    }
}

MainActor.assumeIsolated {
    save(Hero(), "hero")
    save(Window(name: "line-30-makers"), "dashboard")
    save(Window(name: "dashboard-30-makers"), "dashboard-bars")
    save(Window(name: "line-busiest-day"), "dashboard-day")
    save(Window(name: "settings", buttons: [0xFF5F57, 0x4B4B4D, 0x4B4B4D]), "settings")
    save(Tile(name: "glance-meters-makers"), "glance-meters")
    save(Tile(name: "glance-full-rings-makers"), "glance-warning")
    save(Tile(name: "week-antigravity-rings"), "glance-week")
    save(Tile(name: "one-claude-rings"), "glance-one")
    save(Tile(name: "accounts-separate-rings", height: 400), "glance-accounts")
    save(Tile(name: "accounts-grouped-rings", height: 400), "glance-grouped")
    save(Tile(name: "providers-accounts-rings", height: 400), "glance-providers")
    save(Palettes(), "palettes")
}
