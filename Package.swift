// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "UsageChecker",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "UsageCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "UsageChecker", dependencies: ["UsageCore"]),
        .executableTarget(name: "usage-cli", dependencies: ["UsageCore"]),
        .testTarget(name: "UsageCoreTests", dependencies: ["UsageCore"]),
        .testTarget(name: "UsageCheckerTests", dependencies: ["UsageChecker", "UsageCore"]),
    ])
