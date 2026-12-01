import CornCore
import SwiftUI

/// The app: a window with the blocks, their editor and the unlock sheet, and a menu bar item.
/// Everything goes through `corn-controld` (`--dev DIR` reaches a dev daemon).
@main
struct CornControlMain {
    static func main() {
        #if DEBUG
        if CommandLine.arguments.contains("--unregister-services") {
            exit(MainActor.assumeIsolated { ServicesModel.unregisterAll() })
        }
        #endif
        CornControlApp.main()
    }
}

struct CornControlApp: App {
    @State private var model = DaemonModel()
    /// Registers the daemon and the agent with `SMAppService`, except in dev mode.
    @State private var services = ServicesModel(managed: DaemonModel.endpoint() == .production)

    var body: some Scene {
        Window("corn-control", id: "main") {
            BlockListView(model: model, services: services)
                .frame(minWidth: 560, minHeight: 380)
        }
        MenuBarExtra {
            MenuBarContent(model: model, services: services)
        } label: {
            // The least allowance left among blocks counting one, next to the icon.
            if let left = model.status?.leastAllowanceLeft {
                Image(systemName: "leaf")
                Text("\(Int((left / 60).rounded(.up))) min")
            } else {
                Image(systemName: "leaf")
            }
        }
    }
}

/// The menu bar item: blocks active now, the daemon's reachability and a way to the window.
struct MenuBarContent: View {
    let model: DaemonModel
    let services: ServicesModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if services.needsApproval {
            Text("Waiting for approval in Login Items")
            Button("Open Login Items…") { services.openLoginItems() }
            Divider()
        }
        if model.unreachable != nil {
            Text("corn-controld isn't running")
        } else if model.activeBlocks.isEmpty {
            Text("No blocks active")
        } else {
            Text("Active now:")
            ForEach(model.activeBlocks, id: \.id) { b in
                Text("\(b.name): \(BlockRow.activityText(b.activity))")
            }
            if model.status?.usageReportsMissing == true && model.activeBlocks.contains(where: { $0.activity == .allowanceUsedUp }) {
                Text("The agent isn't reporting use: allowances count as used up")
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
