// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EmptyAppKit",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "EmptyAppKit", path: "Sources")])
