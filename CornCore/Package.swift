// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CornCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CornCore", targets: ["CornCore"]),
        .library(name: "CornXPC", targets: ["CornXPC"]),
        .executable(name: "cornctl", targets: ["cornctl"]),
    ],
    targets: [
        .target(name: "CornCore"),
        // XPC interface and client, kept out of the pure CornCore target.
        .target(name: "CornXPC", dependencies: ["CornCore"]),
        .executableTarget(name: "cornctl", dependencies: ["CornCore", "CornXPC"]),
        .testTarget(name: "CornCoreTests", dependencies: ["CornCore"]),
    ]
)
