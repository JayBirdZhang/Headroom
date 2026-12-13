// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Headroom",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")],
    targets: [
        .target(name: "UsageCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(
            name: "Headroom", dependencies: ["UsageCore", .product(name: "Sparkle", package: "Sparkle")],
            // Sparkle is only named in the code, never called directly, so this leaves it out until Updates.swift loads it.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip_dylibs"])]),
        .executableTarget(name: "usage-cli", dependencies: ["UsageCore"]),
        .testTarget(name: "UsageCoreTests", dependencies: ["UsageCore"]),
        .testTarget(name: "HeadroomTests", dependencies: ["Headroom", "UsageCore"]),
    ])
