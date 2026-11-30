// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CornCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CornCore", targets: ["CornCore"]),
        .executable(name: "cornctl", targets: ["cornctl"]),
    ],
    targets: [
        .target(name: "CornCore"),
        .executableTarget(name: "cornctl", dependencies: ["CornCore"]),
        .testTarget(name: "CornCoreTests", dependencies: ["CornCore"]),
    ]
)
