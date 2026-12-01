import CornCore
import SwiftUI

/// Creates or edits one filter. Saving sends the whole filter to the daemon, which refuses a loosening
/// edit of a locked filter; its answer is shown as it worded it.
struct FilterEditor: View {
    let model: DaemonModel
    @State var draft: FilterDraft
    let isNew: Bool
    @State private var daemonError: String?
    /// Set when the daemon refused the save because of the lock: the editor offers to unlock.
    @State private var refused = false
    @State private var unlocking = false
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $draft.name).accessibilityIdentifier("editor.name")
                    Toggle("On", isOn: $draft.enabled).accessibilityIdentifier("editor.enabled")
                }
                Section("Lists") {
                    SourcesEditor(draft: $draft, model: model)
                }
                Section("Allowlist (never blocked by this filter's lists)") {
                    DomainsEditor(draft: $draft, allowlist: true)
                }
                Section("Extra domains (blocked on top of the lists)") {
                    DomainsEditor(draft: $draft, allowlist: false)
                }
                Section("Lock") {
                    if draft.isProtection {
                        Text("Always locked: this filter holds the resolver settings, so it can only get stricter.")
                            .accessibilityIdentifier("editor.alwaysLocked")
                    } else {
                        LockEditor(lock: $draft.lock)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            footer.padding(12)
        }
        .frame(minWidth: 620, idealWidth: 660, minHeight: 460, idealHeight: 560)
        .sheet(isPresented: $unlocking) {
            UnlockSheet(model: model, target: .filter(draft.id))
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(draft.problems, id: \.self) { p in
                Text(p).foregroundStyle(.orange).accessibilityIdentifier("editor.problem")
            }
            if let daemonError {
                HStack {
                    Text(daemonError).foregroundStyle(.red).accessibilityIdentifier("editor.error")
                    Spacer()
                    if refused && !draft.isProtection {
                        Button("Unlock…") { unlocking = true }.accessibilityIdentifier("editor.unlock")
                    }
                }
            }
            HStack {
                if !isNew && !draft.isProtection {
                    Button("Delete Filter", role: .destructive) { Task { await delete() } }
                        .accessibilityIdentifier("editor.delete")
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("editor.cancel")
                Button(isNew ? "Create" : "Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.filter == nil || busy)
                    .accessibilityIdentifier("editor.save")
            }
        }
    }

    private func save() async {
        guard let filter = draft.filter else { return }
        await send(.saveFilter(filter))
    }

    private func delete() async {
        await send(.deleteFilter(draft.id.uuidString))
    }

    /// Sends a save or delete; closes the editor once the daemon takes it.
    private func send(_ request: DaemonRequest) async {
        busy = true
        defer { busy = false }
        let reply = await model.send(request)
        if let problem = reply.problem {
            daemonError = problem
            if case .refused = reply { refused = true } else { refused = false }
        } else {
            dismiss()
        }
    }
}

/// The filter's list sources with their last download, and a field to add one.
struct SourcesEditor: View {
    @Binding var draft: FilterDraft
    let model: DaemonModel
    @State private var url = ""
    @State private var format = ListFormat.domains
    @State private var problem: String?

    var body: some View {
        ForEach(draft.sources, id: \.self) { source in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.url).font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
                    Text("\(source.format.rawValue) · \(model.list(source)?.summary ?? "not fetched yet")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Remove") { draft.sources.removeAll { $0 == source } }
                    .accessibilityIdentifier("sources.remove.\(source.url)")
            }
        }
        HStack {
            TextField("Add a list", text: $url, prompt: Text("https://…"))
                .accessibilityIdentifier("sources.url")
            Picker("Format", selection: $format) {
                ForEach(ListFormat.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("sources.format")
            Button("Add") {
                problem = draft.addSource(url, format: format)
                if problem == nil { url = "" }
            }
            .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
            .accessibilityIdentifier("sources.add")
        }
        if let problem {
            Text(problem).font(.caption).foregroundStyle(.red).accessibilityIdentifier("sources.problem")
        }
    }
}

/// The allowlist or the extra domains: the list, and a box for one domain per line (a pasted list works).
struct DomainsEditor: View {
    @Binding var draft: FilterDraft
    let allowlist: Bool
    @State private var input = ""
    @State private var problems: [String] = []

    private var key: String { allowlist ? "allowlist" : "extra" }
    private var domains: [String] { allowlist ? draft.allowlist : draft.extraDomains }

    var body: some View {
        ForEach(domains, id: \.self) { domain in
            HStack {
                Text(domain).font(.body.monospaced())
                Spacer()
                Button("Remove") {
                    if allowlist { draft.allowlist.removeAll { $0 == domain } } else { draft.extraDomains.removeAll { $0 == domain } }
                }
                .accessibilityIdentifier("\(key).remove.\(domain)")
            }
        }
        VStack(alignment: .leading, spacing: 4) {
            Text("Add domains, one per line; each covers its subdomains")
                .font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .bottom) {
                TextEditor(text: $input)
                    .font(.body.monospaced())
                    .frame(height: 48)
                    .accessibilityIdentifier("\(key).input")
                Button("Add") {
                    problems = draft.addDomains(input, toAllowlist: allowlist)
                    if problems.isEmpty { input = "" }
                }
                .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("\(key).add")
            }
            ForEach(problems, id: \.self) { p in
                Text(p).font(.caption).foregroundStyle(.red).accessibilityIdentifier("\(key).problem")
            }
        }
        .onChange(of: input) { problems = [] }
    }
}
