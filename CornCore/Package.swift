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

#if os(Linux)
// Linux builds the core and the offline `cornctl` commands. CryptoKit has no Linux build, so the same API comes
// from swift-crypto, declared only here: the macOS build gets no extra dependency and no `Package.resolved`.
// CornXPC is macOS-only (XPC) and stays out of the graph.
let crypto = Target.Dependency.product(name: "Crypto", package: "swift-crypto")
package.dependencies.append(.package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0"))
package.products.removeAll { $0.name == "CornXPC" }
package.targets.removeAll { $0.name == "CornXPC" }
for target in package.targets {
    target.dependencies.removeAll { if case .byNameItem("CornXPC", _) = $0 { true } else { false } }
    if target.name == "CornCore" || target.name == "CornCoreTests" { target.dependencies.append(crypto) }
    // On Linux `cornctl` reaches the daemon over its Unix socket instead of XPC.
    if target.name == "cornctl" { target.dependencies.append("CornSocket") }
}
// The Linux daemon: the socket (client and server) and `corn-controld`, which runs under systemd. The agent
// `corn-control-agent` runs in the user's graphical session: it reads browser tabs through AT-SPI over D-Bus
// (`libdbus-1`, the system's `libdbus-1-dev`) and the focused window from Hyprland.
package.products += [
    .library(name: "CornSocket", targets: ["CornSocket"]),
    .executable(name: "corn-controld", targets: ["corn-controld"]),
    .executable(name: "corn-control-agent", targets: ["corn-control-agent"]),
]
package.targets += [
    .target(name: "CornSocket", dependencies: ["CornCore"]),
    .executableTarget(name: "corn-controld", dependencies: ["CornCore", "CornSocket"]),
    .systemLibrary(name: "CDBus", pkgConfig: "dbus-1", providers: [.apt(["libdbus-1-dev"]), .brew(["dbus"])]),
    .target(name: "CornAgent", dependencies: ["CornCore", "CornSocket", "CDBus"]),
    .executableTarget(name: "corn-control-agent", dependencies: ["CornCore", "CornSocket", "CornAgent"]),
    .testTarget(name: "CornLinuxTests", dependencies: ["CornCore", "CornSocket", "corn-controld", "CornAgent"]),
]
#endif
