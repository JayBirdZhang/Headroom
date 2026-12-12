// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EmptySwiftUI",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "EmptySwiftUI", path: "Sources")])
