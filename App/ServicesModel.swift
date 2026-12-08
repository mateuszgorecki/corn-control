import AppKit
import CornCore
import ServiceManagement
import SwiftUI

/// The daemon and the agent as `SMAppService` services: registers them on launch when they aren't yet,
/// and re-reads their state whenever the app becomes active (e.g. back from System Settings).
/// Dev mode (`--dev DIR`) manages nothing: the dev daemon and agent are started by hand.
/// Both are unregistered only once the daemon says it is uninstalled (`UninstallStatus.done`): removing
/// the daemon any earlier would bypass the locks.
@MainActor @Observable
final class ServicesModel {
    struct Service: Identifiable {
        let id: String
        /// What the user sees: "Daemon" or "Agent".
        let title: String
        let service: SMAppService
        var state: ServiceState
        /// Why the last registration failed, in words; `nil` after a success.
        var problem: String?
    }

    /// Whether this app instance manages the services (production) or not (dev mode).
    let managed: Bool
    private(set) var services: [Service] = []
    private var didLogStates = false
    /// This launch registered a service that wasn't registered: then a daemon that says it is uninstalled
    /// is one the user started again, and the app waits for them instead of unregistering it at once.
    private(set) var registeredThisLaunch = false
    /// Why the last unregister failed, per service; empty after a success.
    private(set) var unregisterProblems: [String] = []
    /// Both services were unregistered after the uninstall.
    private(set) var unregistered = false
    /// The `cornctl` link the daemon keeps in /usr/local/bin, as last read.
    private(set) var commandLink: CommandLink.State = .missing

    static let daemonPlist = "pl.mateusz.corncontrol.daemon.plist"
    static let agentPlist = "pl.mateusz.corncontrol.agent.plist"

    init(managed: Bool) {
        self.managed = managed
        guard managed else { return }
        services = [
            Service(id: "daemon", title: "Daemon", service: .daemon(plistName: Self.daemonPlist), state: .notRegistered),
            Service(id: "agent", title: "Agent", service: .agent(plistName: Self.agentPlist), state: .notRegistered),
        ]
        refresh()
        registerMissing()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// Every managed service is registered and allowed to run.
    var allRunning: Bool { services.allSatisfy { $0.state == .enabled } }

    /// Some service waits for the user in System Settings → Login Items.
    var needsApproval: Bool { services.contains { $0.state.needsApproval } }

    /// Re-reads each service's state.
    func refresh() {
        for i in services.indices {
            let state = ServiceState(rawStatus: services[i].service.status.rawValue)
            if state != services[i].state || !didLogStates {
                Self.note("service \(services[i].id): \(state.summary)")
            }
            services[i].state = state
            if services[i].state == .enabled || services[i].state == .requiresApproval { services[i].problem = nil }
        }
        didLogStates = true
        commandLink = CommandLink(app: Bundle.main.bundleURL,
                                  record: Store.productionDirectory.appendingPathComponent(CommandLink.recordName)).inspect()
    }

    /// Registers each service that isn't registered yet; a failure is kept in words next to its service.
    func registerMissing() {
        for i in services.indices where services[i].state.needsRegistration {
            do {
                try services[i].service.register()
                registeredThisLaunch = true
                services[i].problem = nil
                Self.note("registered \(services[i].id)")
            } catch {
                let text = Self.describe(error)
                services[i].problem = text
                Self.note("register \(services[i].id) failed: \(text) (\(error))", error: true)
            }
        }
        refresh()
    }

    /// Unregisters both services after the daemon said it is uninstalled (never call it before: removing
    /// the daemon would bypass the locks).
    func unregisterAfterUninstall() {
        guard managed, !unregistered else { return }
        unregisterProblems = Self.unregisterAll()
        unregistered = unregisterProblems.isEmpty
        refresh()
    }

    /// Unregisters the daemon and the agent; returns what failed, in words (empty when both went). Each
    /// result is also written to stdout for the live test (`App/Tests/services-live.sh`).
    static func unregisterAll() -> [String] {
        var problems: [String] = []
        for (name, service) in [("daemon", SMAppService.daemon(plistName: daemonPlist)), ("agent", SMAppService.agent(plistName: agentPlist))] {
            do {
                try service.unregister()
                let after = ServiceState(rawStatus: service.status.rawValue)
                note("unregister \(name): done; now \(after.summary)")
                // Still enabled or waiting for approval means macOS kept it registered.
                if !after.needsRegistration { problems.append("\(name): still \(after.summary)") }
            } catch {
                note("unregister \(name): \(describe(error)) (\(error)); now \(ServiceState(rawStatus: service.status.rawValue).summary)",
                     error: true)
                problems.append("\(name): \(describe(error))")
            }
        }
        return problems
    }

    /// Logs a service event, and writes it to stdout unbuffered (the live test reads it through `open --stdout`).
    static func note(_ text: String, error: Bool = false) {
        if error { log.error("\(text, privacy: .public)") } else { log.notice("\(text, privacy: .public)") }
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    /// Opens System Settings → Login Items, where the user allows the daemon and the agent.
    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// The error in words: ServiceManagement codes get our text, anything else macOS's own description.
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == "SMAppServiceErrorDomain" || ns.domain == NSOSStatusErrorDomain, let text = serviceErrorText(code: ns.code) {
            return text
        }
        return ns.localizedDescription
    }
}

/// One line per service with its state, its last error and, while approval is pending, a way to System Settings.
struct ServicesView: View {
    let model: ServicesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.services) { s in
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: s.state == .enabled ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(s.state == .enabled ? .green : .orange)
                    Text("\(s.title): \(s.state.summary)")
                        .accessibilityIdentifier("service.\(s.id)")
                    if let problem = s.problem {
                        Text("(\(problem))").foregroundStyle(.red)
                    }
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: model.commandLink == .linked ? "terminal.fill" : "terminal")
                    .foregroundStyle(model.commandLink == .linked ? .green : .secondary)
                Text(verbatim: model.commandLink.summary)
                    .accessibilityIdentifier("service.cornctl")
            }
            if model.needsApproval || !model.allRunning {
                HStack {
                    if model.needsApproval {
                        Button("Open Login Items…") { model.openLoginItems() }
                            .accessibilityIdentifier("service.openLoginItems")
                    }
                    if model.services.contains(where: { $0.state.needsRegistration }) {
                        Button("Register Again") { model.registerMissing() }
                    }
                    Button("Check Again") { model.refresh() }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
