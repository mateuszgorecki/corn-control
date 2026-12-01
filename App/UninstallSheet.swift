import CornCore
import SwiftUI

/// Uninstalling through the daemon: it refuses while a block is active, or a filter is on, under a closed lock (the reason is
/// shown and the button stays unavailable), otherwise takes everything down, Protection after its cooldown.
/// The app unregisters the daemon and the agent only once the daemon says it is done.
struct UninstallSheet: View {
    let model: DaemonModel
    let services: ServicesModel
    @State private var answer: DaemonModel.Message?
    @Environment(\.dismiss) private var dismiss

    /// A filter that is on runs the resolver (Protection): it goes away with its cooldown.
    private var protectionOn: Bool { model.configuration.filters.contains { $0.enabled && $0.resolver != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Uninstall corn-control").font(.title2)
            content
            if let answer {
                Text(answer.text)
                    .foregroundStyle(answer.isError ? .red : .primary)
                    .accessibilityIdentifier("uninstall.answer")
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("uninstall.close")
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    @ViewBuilder private var content: some View {
        switch model.status?.uninstall {
        case nil:
            Text(model.unreachable == nil ? "Asking the daemon…" : "The daemon can't be reached, so it can't be uninstalled now.")
                .foregroundStyle(.secondary)
        case .available?:
            Text(explanation)
            Button("Uninstall") { Task { await send(.requestUninstall) } }
                .accessibilityIdentifier("uninstall.start")
        case let .refused(why)?:
            Text(explanation)
            Label("Not possible now: \(why).", systemImage: "lock")
                .foregroundStyle(.red)
                .accessibilityIdentifier("uninstall.refused")
            Button("Uninstall") {}
                .disabled(true)
                .accessibilityIdentifier("uninstall.start")
        case let .waiting(until)?:
            Text(until.map { "Protection goes away at \($0.formatted(date: .omitted, time: .shortened)), after the same cooldown as switching it off. Then everything else goes and the app unregisters the daemon and the agent. You can close this window meanwhile." }
                ?? "Taking everything down…")
                .accessibilityIdentifier("uninstall.waiting")
            Button("Cancel Uninstalling") { Task { await send(.cancelUninstall) } }
                .accessibilityIdentifier("uninstall.cancel")
        case .done?:
            doneView
        }
    }

    private var explanation: String {
        "The daemon stops enforcing blocks and takes down the resolver, pf, the DNS settings and the browser policies; "
            + "then the app unregisters the daemon and the agent."
            + (protectionOn ? " Protection goes first, after the same 30-minute cooldown as switching it off; you can cancel until then." : "")
    }

    @ViewBuilder private var doneView: some View {
        if !services.managed {
            Text("The daemon is uninstalled. Dev mode registers no services, so there is nothing to unregister.")
        } else if services.unregistered {
            Text("Uninstalled: the daemon and the agent are unregistered. You can move corn-control to the Trash.")
                .accessibilityIdentifier("uninstall.done")
        } else {
            Text("The daemon is uninstalled and sets nothing up any more.")
            if !services.unregisterProblems.isEmpty {
                Text("Unregistering failed: \(services.unregisterProblems.joined(separator: "; "))").foregroundStyle(.red)
            }
            HStack {
                Button("Unregister Services") { services.unregisterAfterUninstall() }
                    .accessibilityIdentifier("uninstall.unregister")
                Button("Set Up Again") { Task { await send(.cancelUninstall) } }
                    .accessibilityIdentifier("uninstall.setUpAgain")
            }
        }
    }

    private func send(_ request: DaemonRequest) async {
        let reply = await model.send(request)
        switch reply {
        case let .done(text): answer = DaemonModel.Message(text: text, isError: false)
        default: answer = reply.problem.map { DaemonModel.Message(text: $0, isError: true) }
        }
    }
}
