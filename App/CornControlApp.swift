import CornCore
import SwiftUI

/// The app: a window with the blocks, their editor and the unlock sheet, and a menu bar item.
/// Everything goes through `corn-controld` (`--dev DIR` reaches a dev daemon).
@main
struct CornControlApp: App {
    @State private var model = DaemonModel()

    var body: some Scene {
        Window("corn-control", id: "main") {
            BlockListView(model: model)
                .frame(minWidth: 560, minHeight: 380)
        }
        MenuBarExtra("corn-control", systemImage: "leaf") {
            MenuBarContent(model: model)
        }
    }
}

/// The menu bar item: blocks active now, the daemon's reachability and a way to the window.
struct MenuBarContent: View {
    let model: DaemonModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.unreachable != nil {
            Text("corn-controld isn't running")
        } else if model.activeBlocks.isEmpty {
            Text("No blocks active")
        } else {
            Text("Active now:")
            ForEach(model.activeBlocks, id: \.id) { b in
                Text("\(b.name): \(BlockRow.activityText(b.activity))")
            }
        }
        Divider()
        Button("Open corn-control") {
            openWindow(id: "main")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        Button("Quit corn-control") { NSApplication.shared.terminate(nil) }
    }
}
