import CornCore
import SwiftUI

/// The filters with on/off switches, how each one is locked and how fresh its lists are.
struct FilterListView: View {
    let model: DaemonModel
    @State private var editing: EditorRequest?
    @State private var unlocking: LockTarget?

    struct EditorRequest: Identifiable {
        var id = UUID()
        var draft: FilterDraft
        var isNew: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.configuration.filters.isEmpty {
                ContentUnavailableView("No filters", systemImage: "line.3.horizontal.decrease.circle",
                                       description: Text("Add a filter to block lists of domains."))
            } else {
                List(model.configuration.filters) { filter in
                    FilterRow(filter: filter, status: model.filterStatus(of: filter.id), model: model,
                              edit: { editing = EditorRequest(draft: FilterDraft(filter), isNew: false) },
                              unlock: { unlocking = .filter(filter.id) })
                }
            }
            if let message = model.filterMessage {
                HStack {
                    Text(message.text)
                        .foregroundStyle(message.isError ? .red : .secondary)
                        .accessibilityIdentifier("filters.message")
                    Spacer()
                    if let target = message.refused, model.exists(target), model.lockStatus(of: target) != .permanent {
                        Button("Unlock…") { unlocking = target }
                            .accessibilityIdentifier("filters.unlock")
                    }
                }
                .padding(8)
            }
        }
        .toolbar {
            Button("Refresh Lists", systemImage: "arrow.clockwise") {
                Task { await refreshLists() }
            }
            .accessibilityIdentifier("filters.refresh")
            Button("New Filter", systemImage: "plus") {
                editing = EditorRequest(draft: FilterDraft(), isNew: true)
            }
            .accessibilityIdentifier("filters.new")
        }
        .sheet(item: $editing) { request in
            FilterEditor(model: model, draft: request.draft, isNew: request.isNew)
        }
        .sheet(item: $unlocking) { target in
            UnlockSheet(model: model, target: target)
        }
    }

    private func refreshLists() async {
        let reply = await model.send(.refreshFilters)
        if case let .done(text) = reply {
            model.filterMessage = DaemonModel.Message(text: text, isError: false)
        } else if let problem = reply.problem {
            model.filterMessage = DaemonModel.Message(text: problem, isError: true)
        }
    }
}

/// One filter: switch, name, lock state, its lists with their last refresh, and actions.
struct FilterRow: View {
    let filter: Filter
    let status: FilterStatus?
    let model: DaemonModel
    let edit: () -> Void
    let unlock: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Toggle("", isOn: Binding(
                get: { filter.enabled },
                set: { on in
                    Task {
                        await model.change(.setFilterEnabled(filter: filter.id.uuidString, enabled: on), of: .filter(filter.id))
                    }
                }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityIdentifier("filter.toggle.\(filter.name)")
            VStack(alignment: .leading, spacing: 2) {
                Text(filter.name).font(.headline)
                Text(summary).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("filter.summary.\(filter.name)")
                if filter.alwaysLocked {
                    Text("Always locked: it keeps the resolver's encrypted upstream and SafeSearch in place, so it can't be switched off, loosened or unlocked.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("filter.why.\(filter.name)")
                }
                if let at = model.loosening(of: filter.name) {
                    Text("Loosening change applies at \(at.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("filter.waiting.\(filter.name)")
                }
                ForEach(Array(filter.sources.enumerated()), id: \.offset) { i, source in
                    Text("\(Self.label(source)): \(model.list(source)?.summary ?? "not fetched yet")")
                        .font(.caption)
                        .foregroundStyle(model.list(source)?.error == nil ? Color.secondary : Color.orange)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(source.url)
                        .accessibilityIdentifier("filter.list.\(filter.name).\(i)")
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(filter.enabled ? "on" : "off")
                    .accessibilityIdentifier("filter.state.\(filter.name)")
                Text(status.map { BlockRow.lockText($0.lock, now: model.now) } ?? "")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("filter.lock.\(filter.name)")
            }
            Button("Edit…", action: edit).accessibilityIdentifier("filter.edit.\(filter.name)")
            if status?.lock.canLockAgain == true {
                Button("Lock again") { Task { await model.change(.lockFilter(filter: filter.id.uuidString), of: .filter(filter.id)) } }
                    .accessibilityIdentifier("filter.lockAgain.\(filter.name)")
            } else if !filter.alwaysLocked && (filter.lock != .none || filter.lockWindow != nil) {
                Button("Unlock…", action: unlock).accessibilityIdentifier("filter.unlock.\(filter.name)")
            }
        }
        .padding(.vertical, 4)
    }

    private var summary: String {
        var parts = ["\(filter.sources.count) list\(filter.sources.count == 1 ? "" : "s")"]
        if !filter.allowlist.isEmpty { parts.append("\(filter.allowlist.count) allowed") }
        if !filter.extraDomains.isEmpty {
            parts.append("\(filter.extraDomains.count) extra domain\(filter.extraDomains.count == 1 ? "" : "s")")
        }
        if let r = filter.resolver { parts.append("upstream \(r.upstream), SafeSearch \(r.safeSearch ? "on" : "off")") }
        if !filter.alwaysLocked { parts.append("lock: \(Describe.lock(filter.lock))") }
        return parts.joined(separator: " · ")
    }

    /// A list's host and file name, e.g. `lists.example/ads.txt`.
    static func label(_ source: ListSource) -> String {
        guard let u = URL(string: source.url), let host = u.host else { return source.url }
        return u.lastPathComponent.isEmpty || u.lastPathComponent == "/" ? host : "\(host)/\(u.lastPathComponent)"
    }
}
