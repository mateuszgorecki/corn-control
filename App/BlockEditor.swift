import AppKit
import CornCore
import SwiftUI
import UniformTypeIdentifiers

/// Creates or edits one block. Saving sends the whole block to the daemon, which refuses a loosening
/// edit of a locked block; its answer is shown as it worded it. While the block is locked the editor
/// offers only stricter edits and flags a typed change that loosens it before Save.
struct BlockEditor: View {
    let model: DaemonModel
    @State var draft: BlockDraft
    let isNew: Bool
    @State private var daemonError: String?
    /// Set when the daemon refused the save because of the lock: the editor offers to unlock.
    @State private var refused = false
    @State private var unlocking = false
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss

    /// Stricter-only editing while the daemon says the saved block is locked; `nil` for full editing.
    /// Read on every render, so an unlock (or its end) switches the editor without reopening it.
    private var stricter: StricterOnly? {
        guard !isNew, model.status(of: draft.id)?.lock.isLocked == true, let saved = model.block(draft.id) else { return nil }
        return StricterOnly(saved: saved, draft: draft)
    }

    var body: some View {
        let stricter = self.stricter
        VStack(spacing: 0) {
            if stricter != nil {
                HStack {
                    Image(systemName: "lock.fill")
                    Text("Locked — you can only make this block stricter.").accessibilityIdentifier("editor.locked")
                    Spacer()
                    Button("Unlock…") { unlocking = true }.accessibilityIdentifier("editor.locked.unlock")
                }
                .padding(12)
                .background(.yellow.opacity(0.15))
                Divider()
            } else if !isNew, model.status(of: draft.id)?.lock.canLockAgain == true {
                HStack {
                    Image(systemName: "lock.open")
                    Text("Unlocked — you can loosen this block until you lock it again.").accessibilityIdentifier("editor.unlocked")
                    Spacer()
                    Button("Lock again") { Task { await lockAgain() } }
                        .disabled(busy)
                        .accessibilityIdentifier("editor.lockAgain")
                }
                .padding(12)
                .background(.green.opacity(0.12))
                Divider()
            }
            Form {
                Section {
                    TextField("Name", text: $draft.name).accessibilityIdentifier("editor.name")
                    Toggle("On", isOn: $draft.enabled)
                        .disabled(!(stricter?.offers { $0.enabled.toggle() } ?? true))
                        .accessibilityIdentifier("editor.enabled")
                    loosens(.enabled, stricter)
                }
                Section("Sites") {
                    RuleEditor(draft: $draft, exceptions: false, stricter: stricter)
                    loosens(.sites, stricter)
                }
                Section("Exceptions (allowed even when a site rule matches)") {
                    RuleEditor(draft: $draft, exceptions: true, stricter: stricter)
                    loosens(.exceptions, stricter)
                }
                Section("Apps") {
                    AppsEditor(apps: $draft.apps, canRemove: { app in stricter?.offers { $0.apps.removeAll { $0 == app } } ?? true })
                    loosens(.apps, stricter)
                }
                Section("Schedule") {
                    ScheduleEditor(draft: $draft, stricter: stricter)
                    loosens(.schedule, stricter)
                }
                Section("Lock") {
                    LockEditor(lock: $draft.lock, offers: { lock in stricter?.offers { $0.lock = lock } ?? true })
                    loosens(.lock, stricter)
                }
            }
            .formStyle(.grouped)
            Divider()
            footer.padding(12)
        }
        .frame(minWidth: 620, idealWidth: 660, minHeight: 460, idealHeight: 560)
        .sheet(isPresented: $unlocking) {
            UnlockSheet(model: model, target: .block(draft.id))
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
                    if refused {
                        Button("Unlock…") { unlocking = true }.accessibilityIdentifier("editor.unlock")
                    }
                }
            }
            HStack {
                if !isNew {
                    Button("Delete Block", role: .destructive) { Task { await delete() } }
                        .disabled(!(stricter?.offersDeletion ?? true))
                        .accessibilityIdentifier("editor.delete")
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("editor.cancel")
                Button(isNew ? "Create" : "Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.block == nil || busy || stricter?.loosens == true)
                    .accessibilityIdentifier("editor.save")
            }
        }
    }

    /// `This loosens a locked block` next to the part of the draft that does, with an unlock offer.
    @ViewBuilder private func loosens(_ part: BlockPart, _ stricter: StricterOnly?) -> some View {
        if stricter?.loosened.contains(part) == true {
            HStack {
                Text("This loosens a locked block").foregroundStyle(.red).accessibilityIdentifier("\(part.rawValue).loosens")
                Spacer()
                Button("Unlock…") { unlocking = true }.accessibilityIdentifier("\(part.rawValue).unlock")
            }
        }
    }

    private func save() async {
        guard let block = draft.block else { return }
        busy = true
        defer { busy = false }
        let reply = await model.send(.saveBlock(block))
        if let problem = reply.problem {
            daemonError = problem
            if case .refused = reply { refused = true } else { refused = false }
        } else {
            dismiss()
        }
    }

    /// Ends the unlock; the editor turns stricter-only once the daemon reports the block locked.
    private func lockAgain() async {
        busy = true
        defer { busy = false }
        let reply = await model.lockAgain(.block(draft.id))
        daemonError = reply.problem
        refused = false
    }

    private func delete() async {
        busy = true
        defer { busy = false }
        let reply = await model.send(.deleteBlock(draft.id.uuidString))
        if let problem = reply.problem {
            daemonError = problem
            if case .refused = reply { refused = true } else { refused = false }
        } else {
            dismiss()
        }
    }
}

/// Site rules or exceptions: the list, and a box for one rule per line (a pasted list works).
struct RuleEditor: View {
    @Binding var draft: BlockDraft
    let exceptions: Bool
    /// Set while the block is locked: only removals that keep it as strict, and no new exceptions.
    var stricter: StricterOnly?
    @State private var input = ""
    @State private var problems: [String] = []

    private var key: String { exceptions ? "exceptions" : "sites" }
    private var rules: [WebRule] { exceptions ? draft.exceptions : draft.web }

    var body: some View {
        ForEach(rules, id: \.self) { rule in
            HStack {
                Text(rule.pattern).font(.body.monospaced())
                Spacer()
                Button("Remove") { remove(rule, from: &draft) }
                    .disabled(!(stricter?.offers { remove(rule, from: &$0) } ?? true))
                    .accessibilityIdentifier("\(key).remove.\(rule.pattern)")
            }
        }
        VStack(alignment: .leading, spacing: 4) {
            Text(exceptions ? "Add exceptions, one per line" : "Add sites, one per line (e.g. example.com, example.com/path, *.xxx)")
                .font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .bottom) {
                TextEditor(text: $input)
                    .font(.body.monospaced())
                    .frame(height: 48)
                    .disabled(addingLocked)
                    .accessibilityIdentifier("\(key).input")
                Button("Add") {
                    problems = draft.addRules(input, exceptions: exceptions)
                    if problems.isEmpty { input = "" }
                }
                .disabled(WebRule.rules(fromLines: input).isEmpty || addingLocked)
                .accessibilityIdentifier("\(key).add")
            }
            if addingLocked {
                Text("Adding an exception loosens a locked block; it needs an unlock.")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("\(key).locked")
            }
            ForEach(livePlusLast, id: \.self) { p in
                Text(p).font(.caption).foregroundStyle(.red).accessibilityIdentifier("\(key).problem")
            }
        }
        .onChange(of: input) { problems = [] }
    }

    /// Every new exception loosens a block, so a locked one takes none.
    private var addingLocked: Bool { exceptions && stricter != nil }

    private func remove(_ rule: WebRule, from draft: inout BlockDraft) {
        if exceptions { draft.exceptions.removeAll { $0 == rule } } else { draft.web.removeAll { $0 == rule } }
    }

    /// Problems of what is typed now, plus those of the last "Add".
    private var livePlusLast: [String] {
        var seen = Set<String>()
        return (WebRule.rules(fromLines: input).compactMap(\.problem) + problems).filter { seen.insert($0).inserted }
    }
}

/// App rules: an app (bundle ID and path), a folder, or one executable.
struct AppsEditor: View {
    @Binding var apps: [AppRule]
    /// Whether removing an app is offered (not when it loosens a locked block).
    var canRemove: (AppRule) -> Bool = { _ in true }
    @State private var problem: String?

    var body: some View {
        ForEach(apps, id: \.self) { app in
            HStack {
                Text(Describe.app(app))
                Spacer()
                Button("Remove") { apps.removeAll { $0 == app } }
                    .disabled(!canRemove(app))
                    .accessibilityIdentifier("apps.remove.\(Describe.app(app))")
            }
        }
        HStack {
            Button("Add App…") { pick(.app) }.accessibilityIdentifier("apps.addApp")
            Button("Add Folder…") { pick(.folder) }.accessibilityIdentifier("apps.addFolder")
            Button("Add Executable…") { pick(.binary) }.accessibilityIdentifier("apps.addBinary")
        }
        if let problem {
            Text(problem).font(.caption).foregroundStyle(.red)
        }
    }

    enum Kind { case app, folder, binary }

    private func pick(_ kind: Kind) {
        problem = nil
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        switch kind {
        case .app:
            panel.allowedContentTypes = [.application]
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.message = "Choose an app to block"
        case .folder:
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.message = "Choose a folder: every program inside it is blocked"
        case .binary:
            panel.treatsFilePackagesAsDirectories = true
            panel.message = "Choose an executable to block"
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let rule: AppRule
        switch kind {
        case .app:
            guard let id = Bundle(url: url)?.bundleIdentifier else {
                problem = "\(url.lastPathComponent) has no bundle ID; add its folder or executable instead"
                return
            }
            rule = .bundle(id: id, path: url.path)
        case .folder:
            rule = .folder(path: url.path)
        case .binary:
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                problem = "\(url.lastPathComponent) is not an executable"
                return
            }
            rule = .binary(path: url.path)
        }
        if !apps.contains(rule) { apps.append(rule) }
    }
}

/// Continuous, or a list of weekly segments (day, start, end, break rule).
struct ScheduleEditor: View {
    @Binding var draft: BlockDraft
    /// Set while the block is locked: choices that would loosen it are disabled.
    var stricter: StricterOnly?

    /// A pop-up menu can't grey out one item on macOS, so choices that aren't offered are left out.
    private func offers(_ change: (inout BlockDraft) -> Void) -> Bool { stricter?.offers(change) ?? true }

    var body: some View {
        ChoiceRow(label: "When", selection: $draft.mode, key: "schedule.mode", choices: [
            .init(title: "Always", value: .continuous, enabled: offers { $0.mode = .continuous }),
            .init(title: "On a schedule", value: .scheduled, enabled: offers { $0.mode = .scheduled }),
        ])
        if draft.mode == .continuous {
            BreakEditor(rule: $draft.continuousBreak, key: "continuous",
                        offers: { rule in offers { $0.continuousBreak = rule } })
        } else {
            ForEach($draft.segments) { $segment in
                let i = draft.segments.firstIndex { $0.id == segment.id } ?? 0
                VStack(alignment: .leading) {
                    HStack {
                        Picker("Day", selection: $segment.day) {
                            ForEach((0..<7).filter { d in offers { $0.segments[i].day = d } }, id: \.self) { d in
                                Text(Self.dayNames[d]).tag(d)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityIdentifier("segment.\(i).day")
                        TextField("From", text: $segment.from)
                            .labelsHidden()
                            .frame(width: 70)
                            .accessibilityIdentifier("segment.\(i).from")
                        Text("to").fixedSize()
                        Picker("End day", selection: $segment.endsAfterDays) {
                            ForEach((0...7).filter { n in offers { $0.segments[i].endsAfterDays = n } }, id: \.self) { n in
                                Text(Self.endDayName(start: segment.day, after: n)).tag(n)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityIdentifier("segment.\(i).endDay")
                        TextField("To", text: $segment.to)
                            .labelsHidden()
                            .frame(width: 70)
                            .accessibilityIdentifier("segment.\(i).to")
                        Spacer()
                        Button("Remove") { draft.segments.removeAll { $0.id == segment.id } }
                            .disabled(!offers { $0.segments.removeAll { $0.id == segment.id } })
                            .accessibilityIdentifier("segment.\(i).remove")
                    }
                    BreakEditor(rule: $segment.breakRule, key: "segment.\(i)",
                                offers: { rule in offers { $0.segments[i].breakRule = rule } })
                }
            }
            Button("Add Segment") {
                let today = (Calendar.current.component(.weekday, from: .now) + 5) % 7
                draft.segments.append(SegmentDraft(day: today))
            }
            .accessibilityIdentifier("schedule.addSegment")
            Text("On the same day, an end at or before the start ends on the next day; 24:00 is midnight.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    static let dayNames = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    /// Label of the end-day choice `after` days past `start`: "same day", or the day's name.
    static func endDayName(start: Int, after: Int) -> String {
        switch after {
        case 0: "same day"
        case 7: "\(dayNames[(start + 7) % 7]) next week"
        default: dayNames[(start + after) % 7]
        }
    }
}

/// No break, or an allowance of minutes per segment, day or week.
struct BreakEditor: View {
    @Binding var rule: BreakDraft
    let key: String
    /// Whether the editor offers this rule in place of the current one (not when it loosens a locked block).
    var offers: (BreakDraft) -> Bool = { _ in true }

    private func offers(_ change: (inout BreakDraft) -> Void) -> Bool {
        var changed = rule
        change(&changed)
        return offers(changed)
    }

    var body: some View {
        HStack {
            Toggle("Allowance", isOn: $rule.allowance)
                .disabled(!offers { $0.allowance.toggle() })
                .accessibilityIdentifier("\(key).allowance")
            if rule.allowance {
                TextField("Minutes", text: $rule.minutes)
                    .labelsHidden()
                    .frame(width: 60)
                    .accessibilityIdentifier("\(key).allowanceMinutes")
                Text("min per")
                Picker("Reset", selection: $rule.reset) {
                    ForEach([AllowanceReset.segment, .day, .week].filter { r in offers { $0.reset = r } }, id: \.self) { reset in
                        Text(reset.rawValue).tag(reset)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }
}

/// None, random text or delay, plus an optional lock window.
struct LockEditor: View {
    @Binding var lock: LockDraft
    /// Whether the editor offers this lock in place of the current one (only stronger ones while locked).
    var offers: (LockDraft) -> Bool = { _ in true }

    private func offers(_ change: (inout LockDraft) -> Void) -> Bool {
        var changed = lock
        change(&changed)
        return offers(changed)
    }

    var body: some View {
        ChoiceRow(label: "Lock", selection: $lock.kind, key: "lock.kind", choices: [
            .init(title: "None", value: .none, enabled: offers { $0.kind = .none }),
            .init(title: "Random text", value: .randomText, enabled: offers { $0.kind = .randomText }),
            .init(title: "Delay", value: .delay, enabled: offers { $0.kind = .delay }),
        ])
        switch lock.kind {
        case .none:
            EmptyView()
        case .randomText:
            HStack {
                TextField("Length", text: $lock.textLength)
                    .labelsHidden()
                    .frame(width: 60)
                    .accessibilityIdentifier("lock.length")
                Picker("Length in", selection: $lock.textKind) {
                    ForEach([TextKind.characters, .words].filter { k in offers { $0.textKind = k } }, id: \.self) { kind in
                        Text(kind == .characters ? "characters" : "words").tag(kind)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("lock.textKind")
            }
            Toggle("Hide what I type", isOn: $lock.hidden)
                .disabled(!offers { $0.hidden.toggle() })
                .accessibilityIdentifier("lock.hidden")
            Toggle("Clear the input on a wrong entry", isOn: $lock.clearOnError)
                .disabled(!offers { $0.clearOnError.toggle() })
                .accessibilityIdentifier("lock.clear")
        case .delay:
            HStack {
                Text("Wait")
                TextField("Minutes", text: $lock.delayMinutes)
                    .labelsHidden()
                    .frame(width: 60)
                    .accessibilityIdentifier("lock.delay")
                Text("minutes after asking to unlock")
            }
        }
        Toggle("Lock window", isOn: $lock.hasLockWindow)
            .disabled(!offers { $0.hasLockWindow.toggle() })
            .accessibilityIdentifier("lock.window")
        if lock.hasLockWindow {
            Picker("Unlocking is", selection: $lock.window.kind) {
                ForEach([LockWindow.Kind.lockedDuring, .unlockableOnlyDuring].filter { k in offers { $0.window.kind = k } },
                        id: \.self) { kind in
                    Text(kind == .lockedDuring ? "impossible during" : "only possible during").tag(kind)
                }
            }
            HStack {
                TextField("From", text: $lock.window.from).labelsHidden().frame(width: 70).accessibilityIdentifier("lock.window.from")
                Text("to")
                TextField("To", text: $lock.window.to).labelsHidden().frame(width: 70).accessibilityIdentifier("lock.window.to")
            }
            HStack {
                ForEach(0..<7, id: \.self) { d in
                    Toggle(Describe.dayNames[d], isOn: Binding(
                        get: { lock.window.days.contains(d) },
                        set: { on in if on { lock.window.days.insert(d) } else { lock.window.days.remove(d) } }
                    ))
                    .toggleStyle(.button)
                    .disabled(!offers { if !$0.window.days.insert(d).inserted { $0.window.days.remove(d) } })
                }
            }
        }
    }
}

/// One of a few choices as a row of buttons, the chosen one highlighted. Unlike a segmented or radio
/// picker on macOS, a single disabled choice greys out. Each button is `<key>.<title>`.
struct ChoiceRow<Value: Hashable>: View {
    struct Choice {
        var title: String
        var value: Value
        var enabled = true
    }

    let label: String
    @Binding var selection: Value
    let key: String
    let choices: [Choice]

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 4) {
                ForEach(choices.indices, id: \.self) { i in
                    let choice = choices[i]
                    let chosen = choice.value == selection
                    Group {
                        if chosen {
                            Button(choice.title) {}.buttonStyle(.borderedProminent)
                        } else {
                            Button(choice.title) { selection = choice.value }.buttonStyle(.bordered)
                        }
                    }
                    .disabled(!choice.enabled && !chosen)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                    .accessibilityIdentifier("\(key).\(choice.title)")
                }
            }
        }
    }
}
