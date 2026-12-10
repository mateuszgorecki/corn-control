import CornCore
import SwiftUI

/// The blocks with on/off switches, what is active now and how each one is locked.
struct BlockListView: View {
    let model: DaemonModel
    @State private var editing: EditorRequest?
    @State private var unlocking: LockTarget?

    struct EditorRequest: Identifiable {
        var id = UUID()
        var draft: BlockDraft
        var isNew: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.configuration.blocks.isEmpty {
                ContentUnavailableView("No blocks", systemImage: "tray", description: Text("Add a block to start."))
            } else {
                List(model.configuration.blocks) { block in
                    BlockRow(block: block, status: model.status(of: block.id), model: model,
                             edit: { editing = EditorRequest(draft: BlockDraft(block), isNew: false) },
                             unlock: { unlocking = .block(block.id) })
                }
            }
            if let message = model.message {
                HStack {
                    Text(message.text)
                        .foregroundStyle(message.isError ? .red : .secondary)
                        .accessibilityIdentifier("list.message")
                    Spacer()
                    if let target = message.refused, model.exists(target) {
                        Button("Unlock…") { unlocking = target }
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
        .sheet(item: $unlocking) { target in
            UnlockSheet(model: model, target: target)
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
                set: { on in Task { await model.change(.setEnabled(block: block.id.uuidString, enabled: on), of: .block(block.id)) } }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            // Switching a locked block off loosens it: only switching on is offered until it is unlocked.
            .disabled(block.enabled && status?.lock.isLocked == true)
            .accessibilityIdentifier("block.toggle.\(block.name)")
            VStack(alignment: .leading, spacing: 2) {
                Text(block.name).font(.headline)
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(status.map { Self.activityText($0, now: model.now, updating: model.skew != nil) } ?? "")
                    .multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("block.activity.\(block.name)")
                Text(status.map { Self.lockText($0.lock, now: model.now) } ?? "")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("block.lock.\(block.name)")
            }
            Button("Edit…", action: edit).accessibilityIdentifier("block.edit.\(block.name)")
            if status?.lock.canLockAgain == true {
                Button("Lock again") { Task { await model.change(.lock(block: block.id.uuidString), of: .block(block.id)) } }
                    .accessibilityIdentifier("block.lockAgain.\(block.name)")
            } else if block.lock != .none || block.lockWindow != nil {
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

    /// What the block does now and what happens next, one line each. While an update is `updating` the daemon,
    /// a status without the next change (a daemon from before it) says so instead.
    static func activityText(_ s: BlockStatus, now: Date, updating: Bool = false, separator: String = "\n") -> String {
        var lines = StatusText.activity(s, now: now, calendar: .current)
        if updating, s.next == nil, s.activity != .disabled { lines.append("next change: finishing the update…") }
        return lines.joined(separator: separator)
    }

    static func lockText(_ l: BlockStatus.LockStatus, now: Date) -> String {
        StatusText.lock(l, now: now, calendar: .current)
    }
}
