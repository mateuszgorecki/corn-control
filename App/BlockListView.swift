import CornCore
import SwiftUI

/// The blocks with on/off switches, what is active now and how each one is locked.
struct BlockListView: View {
    let model: DaemonModel
    let services: ServicesModel
    @State private var editing: EditorRequest?
    @State private var unlocking: UnlockRequest?

    struct EditorRequest: Identifiable {
        var id = UUID()
        var draft: BlockDraft
        var isNew: Bool
    }

    struct UnlockRequest: Identifiable {
        var id: UUID
    }

    var body: some View {
        VStack(spacing: 0) {
            if services.managed {
                ServicesView(model: services)
                Divider()
            }
            if let why = model.unreachable {
                Label("corn-controld isn't running or can't be reached: \(why)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("daemon.unreachable")
            }
            if model.configuration.blocks.isEmpty {
                ContentUnavailableView("No blocks", systemImage: "tray", description: Text("Add a block to start."))
            } else {
                List(model.configuration.blocks) { block in
                    BlockRow(block: block, status: model.status(of: block.id), model: model,
                             edit: { editing = EditorRequest(draft: BlockDraft(block), isNew: false) },
                             unlock: { unlocking = UnlockRequest(id: block.id) })
                }
            }
            if let message = model.message {
                HStack {
                    Text(message.text)
                        .foregroundStyle(message.isError ? .red : .secondary)
                        .accessibilityIdentifier("list.message")
                    Spacer()
                    if let id = message.refusedBlock, model.block(id) != nil {
                        Button("Unlock…") { unlocking = UnlockRequest(id: id) }
                            .accessibilityIdentifier("list.unlock")
                    }
                }
                .padding(8)
            }
        }
        .toolbar {
            Button("New Block", systemImage: "plus") {
                editing = EditorRequest(draft: BlockDraft(), isNew: true)
            }
            .accessibilityIdentifier("list.new")
        }
        .sheet(item: $editing) { request in
            BlockEditor(model: model, draft: request.draft, isNew: request.isNew)
        }
        .sheet(item: $unlocking) { request in
            UnlockSheet(model: model, blockID: request.id)
        }
    }
}

/// One block: switch, name, activity, lock state and actions.
struct BlockRow: View {
    let block: Block
    let status: BlockStatus?
    let model: DaemonModel
    let edit: () -> Void
    let unlock: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Toggle("", isOn: Binding(
                get: { block.enabled },
                set: { on in Task { await model.change(.setEnabled(block: block.id.uuidString, enabled: on), block: block.id) } }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityIdentifier("block.toggle.\(block.name)")
            VStack(alignment: .leading, spacing: 2) {
                Text(block.name).font(.headline)
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(status.map { Self.activityText($0.activity) } ?? "")
                    .accessibilityIdentifier("block.activity.\(block.name)")
                Text(status.map { Self.lockText($0.lock) } ?? "")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("block.lock.\(block.name)")
            }
            Button("Edit…", action: edit).accessibilityIdentifier("block.edit.\(block.name)")
            if block.lock != .none || block.lockWindow != nil {
                Button("Unlock…", action: unlock).accessibilityIdentifier("block.unlock.\(block.name)")
            }
        }
        .padding(.vertical, 4)
    }

    private var summary: String {
        var parts: [String] = []
        if !block.web.isEmpty { parts.append("\(block.web.count) site\(block.web.count == 1 ? "" : "s")") }
        if !block.apps.isEmpty { parts.append("\(block.apps.count) app\(block.apps.count == 1 ? "" : "s")") }
        parts.append(block.mode == .continuous ? "continuous" : Describe.segments(block.segments).joined(separator: "; "))
        parts.append("lock: \(Describe.lock(block.lock))")
        return parts.joined(separator: " · ")
    }

    static func activityText(_ a: BlockStatus.Activity) -> String {
        switch a {
        case .disabled: "off"
        case .inactive: "not active now"
        case .blocking: "active now: blocking"
        case let .metering(remaining): "active now: \(Int((remaining / 60).rounded(.up))) min left"
        case .allowanceUsedUp: "active now: allowance used up"
        }
    }

    static func lockText(_ l: BlockStatus.LockStatus) -> String {
        switch l {
        case .none: "no lock"
        case .locked: "locked"
        case let .unlocked(until):
            until.map { "unlocked until \($0.formatted(date: .omitted, time: .shortened))" } ?? "unlockable now (lock window)"
        case let .waiting(until): "unlock pending until \(until.formatted(date: .omitted, time: .shortened))"
        case .challenge: "unlock challenge pending"
        case .permanent: "always locked"
        }
    }
}
