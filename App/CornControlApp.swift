import CornCore
import SwiftUI

/// The app: a window with the blocks and the filters, their editors and the unlock sheet, and a menu bar
/// item.
/// Everything goes through `corn-controld` (`--dev DIR` reaches a dev daemon).
@main
struct CornControlMain {
    static func main() {
        #if DEBUG
        // The live test's cleanup only; Release builds unregister after the daemon's uninstall alone.
        if CommandLine.arguments.contains("--unregister-services") {
            exit(MainActor.assumeIsolated { ServicesModel.unregisterAll().isEmpty ? 0 : 1 })
        }
        #endif
        // The live check of the agent start (hidden; Release too, since it runs against a Developer ID build):
        // touches the agent only, never the daemon.
        if CommandLine.arguments.contains("--restart-agent-service") {
            exit(MainActor.assumeIsolated { ServicesModel.restartAgentService() ? 0 : 1 })
        }
        CornControlApp.main()
    }
}

struct CornControlApp: App {
    @State private var model: DaemonModel
    /// Registers the daemon and the agent with `SMAppService`, except in dev mode.
    @State private var services: ServicesModel
    /// Sparkle's updater, except in dev mode.
    @State private var updates: Updates

    init() {
        let model = DaemonModel()
        let production = DaemonModel.endpoint() == .production
        let services = ServicesModel(managed: production)
        // Unregister once the daemon is uninstalled, unless this launch registered the services again: then
        // the user decides in the uninstall sheet (unregister, or set up again).
        model.onUninstalled = { [weak services] in
            // A failed attempt isn't repeated on every refresh; the sheet offers to try again.
            guard let services, !services.registeredThisLaunch, services.unregisterProblems.isEmpty else { return }
            services.unregisterAfterUninstall()
        }
        _model = State(initialValue: model)
        _services = State(initialValue: services)
        _updates = State(initialValue: Updates(running: production))
    }

    var body: some Scene {
        Window("corn-control", id: "main") {
            MainView(model: model, services: services)
                .frame(minWidth: 620, minHeight: 420)
        }
        .commands {
            CommandGroup(after: .appInfo) { CheckForUpdatesButton(updates: updates) }
        }
        MenuBarExtra {
            MenuBarContent(model: model, services: services, updates: updates)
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

/// The window: services waiting for approval, the daemon's reachability, and blocks, filters or statistics.
struct MainView: View {
    let model: DaemonModel
    let services: ServicesModel
    @State private var section = Section.blocks
    @State private var uninstalling = false
    @State private var editingNotBrowsers = false
    @State private var showingPermissions = false

    enum Section: String, CaseIterable {
        case blocks = "Blocks"
        case filters = "Filters"
        case statistics = "Statistics"
    }

    var body: some View {
        VStack(spacing: 0) {
            if services.managed {
                ServicesView(model: services, commandLink: model.status?.commandLink)
                Divider()
            }
            if let u = model.status?.uninstall, u.isUnderway {
                Label(u.summary.prefix(1).uppercased() + u.summary.dropFirst(), systemImage: "trash")
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("uninstall.banner")
            }
            if let line = model.updateLine {
                Label(line, systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("update.finishing")
            }
            if let why = model.unreachable {
                Label("corn-controld isn't running or can't be reached: \(why)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("daemon.unreachable")
            }
            switch section {
            case .blocks: BlockListView(model: model)
            case .filters: FilterListView(model: model)
            case .statistics: StatisticsView(model: model)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $section) {
                    ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("main.section")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Permissions…") { showingPermissions = true }
                    .help("Automation for each running browser")
                    .accessibilityIdentifier("main.permissions")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Not Browsers…") { editingNotBrowsers = true }
                    .help("Apps that are never treated as browsers")
                    .accessibilityIdentifier("main.notBrowsers")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Uninstall…") { uninstalling = true }
                    .help(model.status?.uninstall?.summary ?? "Uninstall corn-control")
                    .accessibilityIdentifier("main.uninstall")
            }
        }
        .sheet(isPresented: $uninstalling) { UninstallSheet(model: model, services: services) }
        .sheet(isPresented: $editingNotBrowsers) { NotBrowsersSheet(model: model) }
        .sheet(isPresented: $showingPermissions) { PermissionsSheet(model: model, dev: !services.managed) }
    }
}

extension UninstallStatus {
    /// Asked for or done: the window says so.
    var isUnderway: Bool {
        switch self {
        case .waiting, .done: true
        case .available, .refused: false
        }
    }
}

/// The menu bar item: blocks active now, the daemon's reachability and a way to the window.
struct MenuBarContent: View {
    let model: DaemonModel
    let services: ServicesModel
    let updates: Updates
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if services.needsApproval {
            Text("Waiting for approval in Login Items")
            Button("Open Login Items…") { services.openLoginItems() }
            Divider()
        } else if services.agentStalled {
            Text("The agent isn't running")
            Button("Start Agent") { services.startAgent() }
            Divider()
        }
        if model.unreachable != nil {
            Text("corn-controld isn't running")
        } else if model.activeBlocks.isEmpty {
            Text("No blocks active")
        } else {
            Text("Active now:")
            ForEach(model.activeBlocks, id: \.id) { b in
                Text("\(b.name): \(BlockRow.activityText(b, now: model.now, updating: model.skew != nil, separator: " · "))")
            }
            if model.status?.usageReportsMissing == true && model.activeBlocks.contains(where: { $0.activity == .allowanceUsedUp }) {
                Text("The agent isn't reporting use: allowances count as used up")
            }
        }
        if let line = model.updateLine { Text(line) }
        ForEach(model.status?.silenceLines ?? [], id: \.self) { line in
            Text(line.prefix(1).uppercased() + line.dropFirst())
        }
        Divider()
        Button("Open corn-control") {
            openWindow(id: "main")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        CheckForUpdatesButton(updates: updates)
        Button("Quit corn-control") { NSApplication.shared.terminate(nil) }
    }
}
