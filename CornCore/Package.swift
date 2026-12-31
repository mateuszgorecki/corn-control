// swift-tools-version: 6.0
import Foundation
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
    .testTarget(name: "CornLinuxTests", dependencies: ["CornCore", "CornSocket", "corn-controld", "CornAgent", "CornWindow"]),
]
// The window's logic (what its rows, editor and unlock dialog show and send) is plain Swift without GTK, so it builds
// and is tested everywhere on Linux.
package.targets += [
    .target(name: "CornWindow", dependencies: ["CornCore", "CornSocket"]),
    .testTarget(name: "CornWindowTests", dependencies: ["CornCore", "CornWindow"]),
]
// The window `corn-control` draws with GTK 4 and libadwaita (`libgtk-4-dev` and `libadwaita-1-dev`, Arch's `gtk4`
// and `libadwaita`). It is part of the package only where they are installed, so a build without them still works:
// `CORN_GTK=1` adds it, `CORN_GTK=0` leaves it out, else libadwaita's header decides.
let gtkSetting = ProcessInfo.processInfo.environment["CORN_GTK"]
if gtkSetting == "1" || (gtkSetting != "0" && FileManager.default.fileExists(atPath: "/usr/include/libadwaita-1/adwaita.h")) {
    package.products.append(.executable(name: "corn-control", targets: ["corn-control"]))
    package.targets += [
        .systemLibrary(name: "CGtk", pkgConfig: "libadwaita-1", providers: [.apt(["libadwaita-1-dev"])]),
        // The GTK layer only draws what `CornWindow` decides and forwards input; GTK's C callbacks run on its main
        // thread, outside Swift's actors, so this target keeps the Swift 5 language mode.
        .executableTarget(name: "corn-control", dependencies: ["CornCore", "CornSocket", "CornWindow", "CGtk"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
}
#endif
