import AppKit
import Combine
import CornCore
import SwiftUI
import UniformTypeIdentifiers

/// The Automation permission per running browser the agent reads through Apple Events (tier 1). macOS
/// attributes the agent's Apple Events to this app, so the app's own consent is the agent's, and asking here
/// shows the same prompt the agent's first event would.
@MainActor @Observable
final class AutomationModel {
    private(set) var rows: [AutomationRow] = []
    /// A browser whose prompt is open (asking blocks until the user answers).
    private(set) var asking: String?
    private var catalog = BrowserCatalog()

    /// Lists the running browsers whose scripting dictionary offers tier 1, without `notBrowsers`, with
    /// their consent as macOS answers it now (it never prompts here).
    func refresh(notBrowsers: [String]) {
        if catalog.use(notBrowsers: notBrowsers) || catalog.handlers.https.isEmpty { refreshHandlers() }
        var running: [(bundleID: String, name: String, pid: Int32)] = []
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated && app.activationPolicy == .regular {
            guard let url = app.bundleURL, let id = app.bundleIdentifier else { continue }
            let path = url.standardizedFileURL.path
            let (verdict, _) = catalog.verdict(path: path, bundleID: id, contents: { BrowserClassifier.contents(ofBundle: path) },
                                               tabs: { ScriptingDictionary.tabDictionary(ofApp: url) })
            if verdict.isBrowser, verdict.tabs != nil {
                running.append((id, app.localizedName ?? url.deletingPathExtension().lastPathComponent, app.processIdentifier))
            }
        }
        rows = AutomationRow.rows(running: running, notBrowsers: notBrowsers) { AutomationConsent.of(pid: $0) }
    }

    /// Asks macOS for `row`'s browser: it prompts while nobody asked yet; then lists again.
    func ask(_ row: AutomationRow, notBrowsers: [String]) {
        guard asking == nil else { return }
        asking = row.bundleID
        let pid = row.pid
        Task.detached {
            let answer = AutomationConsent.of(pid: pid, ask: true)
            await MainActor.run {
                log.notice("Automation for \(row.bundleID, privacy: .public) asked: \(answer.label, privacy: .public)")
                self.asking = nil
                self.refresh(notBrowsers: notBrowsers)
            }
        }
    }

    func openSettings() { NSWorkspace.shared.open(AutomationSettings.url) }

    private func refreshHandlers() {
        let ws = NSWorkspace.shared
        func paths(_ urls: [URL]) -> Set<String> { Set(urls.map { $0.standardizedFileURL.path }) }
        catalog.update(handlers: .init(https: paths(ws.urlsForApplications(toOpen: URL(string: "https://example.com/")!)),
                                       http: paths(ws.urlsForApplications(toOpen: URL(string: "http://example.com/")!)),
                                       html: paths(ws.urlsForApplications(toOpen: UTType.html)))) { Bundle(path: $0)?.bundleIdentifier }
    }
}

/// The agent's permissions as this app can see them: Automation per running browser.
struct PermissionsSheet: View {
    let model: DaemonModel
    /// The agent asks as itself in dev mode (started with `open`), so this app's consent isn't its own then.
    let dev: Bool
    @State private var automation = AutomationModel()
    @Environment(\.dismiss) private var dismiss
    /// Lists again while the sheet is open, so a change in System Settings shows up.
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Permissions").font(.title2)
            Text("Automation lets the agent read and replace the address of a browser's tabs (tier 1). Without it the "
                + "agent reads the front window through Accessibility (tier 2), or closes the browser while a block "
                + "needs page addresses. macOS lists these browsers under “\(AutomationSettings.entryName)” in "
                + "System Settings → Privacy & Security → Automation.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if dev {
                Text("Dev mode: an agent started with open asks as CornControlAgent, so its entry is that one.")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            list
            HStack {
                Button("Open Automation Settings…") { automation.openSettings() }
                    .accessibilityIdentifier("permissions.openSettings")
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("permissions.close")
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear { refresh() }
        .onReceive(tick) { _ in refresh() }
    }

    private func refresh() { automation.refresh(notBrowsers: model.configuration.notBrowsers) }

    @ViewBuilder private var list: some View {
        if automation.rows.isEmpty {
            Text("No browser that the agent reads through Automation is running. Open one to see its state.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("permissions.empty")
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(automation.rows) { row in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.name)
                            Text("Automation: \(row.consent.label)")
                                .foregroundStyle(row.consent == .allowed ? Color.secondary : Color.orange)
                                .accessibilityIdentifier("permissions.state.\(row.bundleID)")
                            if let hint = row.hint {
                                Text(hint).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        switch row.action {
                        case .ask:
                            Button(automation.asking == row.bundleID ? "Asking…" : "Ask") {
                                automation.ask(row, notBrowsers: model.configuration.notBrowsers)
                            }
                            .disabled(automation.asking != nil)
                            .accessibilityIdentifier("permissions.ask.\(row.bundleID)")
                        case .openSettings:
                            Button("Open Settings…") { automation.openSettings() }
                                .accessibilityIdentifier("permissions.settings.\(row.bundleID)")
                        case .none:
                            EmptyView()
                        }
                    }
                }
            }
            .padding(10)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 6))
        }
    }
}
