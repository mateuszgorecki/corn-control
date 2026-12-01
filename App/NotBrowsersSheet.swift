import AppKit
import CornCore
import SwiftUI

/// The user's not-a-browser list: apps the agent never reads, meters or reports as a browser and the daemon
/// never closes as one. Adding an entry spares the app from every block, so the daemon refuses it while any
/// block is locked; removing one is always allowed.
struct NotBrowsersSheet: View {
    let model: DaemonModel
    @State private var typed = ""
    @State private var answer: DaemonModel.Message?
    @Environment(\.dismiss) private var dismiss

    /// Running apps with a Dock icon that aren't on the list yet, by name.
    private var runningApps: [(name: String, id: String)] {
        let listed = Set(model.configuration.notBrowsers.map { $0.lowercased() })
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app in app.bundleIdentifier.map { (name: app.localizedName ?? $0, id: $0) } }
            .filter { !listed.contains($0.id.lowercased()) && seen.insert($0.id).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Not Browsers").font(.title2)
            Text("Apps on this list are never treated as browsers: their pages aren't read or counted against allowances, "
                + "and they aren't closed as browsers. Adding an app is refused while any block is locked.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            list
            HStack {
                TextField("Bundle ID, e.g. com.example.app", text: $typed)
                    .onSubmit(addTyped)
                    .accessibilityIdentifier("notBrowsers.field")
                Button("Add", action: addTyped)
                    .disabled(typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("notBrowsers.add")
                Menu("Running App") {
                    ForEach(runningApps, id: \.id) { app in
                        Button("\(app.name) (\(app.id))") { Task { await send(.addNotBrowser(app.id)) } }
                    }
                }
                .fixedSize()
                .accessibilityIdentifier("notBrowsers.running")
            }
            if let answer {
                Text(answer.text)
                    .foregroundStyle(answer.isError ? .red : .primary)
                    .accessibilityIdentifier("notBrowsers.answer")
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("notBrowsers.close")
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    @ViewBuilder private var list: some View {
        let ids = model.configuration.notBrowsers
        if ids.isEmpty {
            Text("No apps are marked as not a browser.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("notBrowsers.empty")
        } else {
            List(ids, id: \.self) { id in
                HStack {
                    Text(id)
                    Spacer()
                    Button("Remove") { Task { await send(.removeNotBrowser(id)) } }
                        .accessibilityIdentifier("notBrowsers.remove.\(id)")
                }
            }
            .frame(minHeight: 80, maxHeight: 200)
            .accessibilityIdentifier("notBrowsers.list")
        }
    }

    private func addTyped() {
        let id = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        Task {
            await send(.addNotBrowser(id))
            if answer?.isError == false { typed = "" }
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
