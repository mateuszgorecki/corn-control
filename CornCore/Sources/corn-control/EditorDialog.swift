import CGtk
import CornCore
import CornWindow
import Foundation

/// Creates or edits one block: draws `EditorSession` and forwards input to it. Saving sends the whole block; the
/// daemon refuses a loosening edit of a locked block and its answer is shown as it worded it. While the block is
/// locked only stricter edits are offered, and a typed change that loosens it is flagged before Save.
///
/// The draft is the editor's own: a refresh redraws what the daemon says (the banner, which choices are offered)
/// and never a field the user types in. The form is rebuilt only when its shape changes (a rule added, a choice
/// that shows other fields, the block locked or unlocked); the focus and the text cursor go back where they were.
/// While a request is on its way the form takes no input. Cancel and Escape ask before throwing a changed draft
/// away.
///
/// Signal handlers hold the dialog weakly: GTK may emit a signal after `closed`, when the window has let it go.
final class EditorDialog {
    let widget: Widget
    private unowned let window: MainWindow
    private var session: EditorSession
    private var sites = RuleInput()
    private var exceptions = RuleInput()
    private var appProblem: String?

    private let banner: OpaquePointer
    private let scroll: Widget
    private let form: Widget
    private let problems: Widget
    private let errorRow: Widget
    private let errorLabel: Widget
    private let errorUnlock: Widget
    private let delete: Widget
    private let save: Widget

    /// Redraws one control from the session; set while the form is built. Only `sync()` calls them, so they may hold
    /// the dialog unowned.
    private var syncers: [() -> Void] = []
    /// Controls that can hold the focus, by a key that survives a rebuild.
    private var keyed: [String: Widget] = [:]
    /// Whether the form was built for a locked block.
    private var builtLocked: Bool?
    private var quiet = false

    private var state: WindowState { window.state }

    init(session: EditorSession, window: MainWindow) {
        self.session = session
        self.window = window

        widget = w(adw_dialog_new()!)
        adw_dialog_set_title(c(widget), session.title)
        adw_dialog_set_content_width(c(widget), 700)
        adw_dialog_set_content_height(c(widget), 640)
        cc_accessible_label(widget, session.title)

        banner = c(adw_banner_new("")!)
        adw_banner_set_use_markup(banner, 0)

        form = box(true, spacing: 18)
        for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] {
            side(form, 18)
        }
        scroll = gtk_scrolled_window_new()
        gtk_scrolled_window_set_child(c(scroll), form)
        gtk_scrolled_window_set_policy(c(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_widget_set_vexpand(scroll, 1)

        problems = box(true, spacing: 4)
        errorLabel = label("", ["error"])
        gtk_widget_set_hexpand(errorLabel, 1)
        cc_accessible_description(errorLabel, "The daemon's answer")
        errorUnlock = gtk_button_new_with_label("Unlock…")
        cc_accessible_label(errorUnlock, "Unlock this block")
        errorRow = box(false, spacing: 12, [errorLabel, errorUnlock])
        delete = gtk_button_new_with_label("Delete Block")
        gtk_widget_add_css_class(delete, "destructive-action")
        let spacer = box(false)
        gtk_widget_set_hexpand(spacer, 1)
        let cancel = gtk_button_new_with_mnemonic("_Cancel")!
        cc_accessible_label(cancel, "Cancel")
        save = gtk_button_new_with_label(session.saveTitle)
        gtk_widget_add_css_class(save, "suggested-action")
        cc_accessible_label(save, session.saveTitle)
        let buttons = box(false, spacing: 8, [delete, spacer, cancel, save])
        let footer = box(true, spacing: 6, [problems, errorRow, buttons])
        for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] {
            side(footer, 12)
        }

        let content = box(true, spacing: 0, [w(banner), scroll, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, footer])
        let toolbar = adw_toolbar_view_new()!
        adw_toolbar_view_add_top_bar(c(toolbar), adw_header_bar_new())
        adw_toolbar_view_set_content(c(toolbar), content)
        adw_dialog_set_child(c(widget), toolbar)
        adw_dialog_set_default_widget(c(widget), save)

        on(save, "clicked") { [weak self] in self?.send(.save) }
        // Closes, or asks first through `close-attempt` when the draft was changed (as Escape does).
        on(cancel, "clicked") { [weak self] in if let self { adw_dialog_close(c(widget)) } }
        on(widget, "close-attempt") { [weak self] in self?.confirmDiscard() }
        on(delete, "clicked") { [weak self] in self?.confirmDelete() }
        on(errorUnlock, "clicked") { [weak self] in self.map { $0.window.openUnlock($0.session.draft.id) } }
        on(banner, "button-clicked") { [weak self] in
            guard let self else { return }
            switch session.banner(state) {
            case .locked?: window.openUnlock(session.draft.id)
            case .unlocked?: send(.lockAgain)
            case nil: break
            }
        }
    }

    func present(over parent: Widget, closed: @escaping () -> Void) {
        on(widget, "closed", closed)
        render()
        adw_dialog_present(c(widget), parent)
    }

    /// Redraws after a refresh or a change of the draft; the form is rebuilt only when the block's lock flipped.
    func render() {
        let locked = session.stricter(state) != nil
        if builtLocked != locked { rebuild() }
        sync()
    }

    // MARK: Requests

    private func send(_ sent: EditorSession.Sent) {
        let focus = focused()
        let request: DaemonRequest?
        switch sent {
        case .save: request = session.canSave(state) ? session.saveRequest : nil
        case .delete: request = session.canDelete(state) ? session.deleteRequest : nil
        case .lockAgain: request = session.isNew ? nil : session.lockAgainRequest
        }
        guard let request, !session.busy else { return }
        session.busy = true
        sync()
        window.send(request) { [weak self] outcome in
            guard let self else { return }
            if session.answered(outcome, to: sent) {
                adw_dialog_force_close(c(widget))
            } else {
                // The form takes input again, the draft as it was sent; the focus goes back where it was.
                render()
                restore(focus)
            }
        }
    }

    private func confirmDelete() {
        let name = session.draft.name.isEmpty ? "this block" : session.draft.name
        let alert = adw_alert_dialog_new("Delete \(name)?", "The block and its lock are removed. This can't be undone.")!
        adw_alert_dialog_add_response(c(alert), "cancel", "_Cancel")
        adw_alert_dialog_add_response(c(alert), "delete", "_Delete")
        adw_alert_dialog_set_response_appearance(c(alert), "delete", ADW_RESPONSE_DESTRUCTIVE)
        adw_alert_dialog_set_default_response(c(alert), "cancel")
        adw_alert_dialog_set_close_response(c(alert), "cancel")
        onPointer(alert, "response") { [weak self] response in
            guard let self, let response, String(cString: response.assumingMemoryBound(to: CChar.self)) == "delete" else { return }
            send(.delete)
        }
        adw_dialog_present(c(alert), widget)
    }

    /// Cancel or Escape on a changed draft: discard it, or keep editing.
    private func confirmDiscard() {
        let alert = adw_alert_dialog_new("Discard changes?", "What you changed in this block hasn't been saved.")!
        adw_alert_dialog_add_response(c(alert), "keep", "_Keep Editing")
        adw_alert_dialog_add_response(c(alert), "discard", "_Discard")
        adw_alert_dialog_set_response_appearance(c(alert), "discard", ADW_RESPONSE_DESTRUCTIVE)
        adw_alert_dialog_set_default_response(c(alert), "keep")
        adw_alert_dialog_set_close_response(c(alert), "keep")
        onPointer(alert, "response") { [weak self] response in
            guard let self, let response, String(cString: response.assumingMemoryBound(to: CChar.self)) == "discard" else { return }
            adw_dialog_force_close(c(widget))
        }
        adw_dialog_present(c(alert), widget)
    }

    // MARK: Drawing

    /// Redraws every control from the session: values the user didn't type, sensitivity, notes and the footer.
    private func sync() {
        quiet = true
        defer { quiet = false }
        switch session.banner(state) {
        case .locked?:
            adw_banner_set_title(banner, "Locked — you can only make this block stricter.")
            adw_banner_set_button_label(banner, session.busy ? nil : "Unlock…")
        case .unlocked?:
            adw_banner_set_title(banner, "Unlocked — you can loosen this block until you lock it again.")
            adw_banner_set_button_label(banner, session.busy ? nil : "Lock again")
        case nil:
            break
        }
        adw_banner_set_revealed(banner, session.banner(state) == nil ? 0 : 1)
        sensitive(scroll, session.editable)
        adw_dialog_set_can_close(c(widget), session.asksBeforeClosing(typed: [sites, exceptions]) ? 0 : 1)
        for f in syncers { f() }

        removeChildren(problems)
        var lines = session.draft.problems
        if session.vanished(state) { lines.append("This block no longer exists in corn-controld; saving creates it again.") }
        for p in lines {
            let l = label(p, ["warning"])
            cc_accessible_description(l, "Problem")
            append(problems, l)
        }
        show(problems, !lines.isEmpty)
        setText(errorLabel, session.daemonError ?? "")
        show(errorRow, session.daemonError != nil)
        show(errorUnlock, session.refused)
        show(delete, !session.isNew)
        sensitive(delete, session.canDelete(state))
        sensitive(save, session.canSave(state))
    }

    /// Builds the form anew from the draft, keeping the scroll position, the focused control and its text cursor.
    private func rebuild() {
        let focus = focused()
        let adjustment = gtk_scrolled_window_get_vadjustment(c(scroll))
        let position = adjustment.map { gtk_adjustment_get_value($0) } ?? 0
        builtLocked = session.stricter(state) != nil
        syncers = []
        keyed = [:]
        removeChildren(form)
        append(form, basics())
        append(form, rules(exceptions: false))
        append(form, rules(exceptions: true))
        append(form, apps())
        append(form, schedule())
        append(form, lockGroup())
        // At once, so a key pressed next goes into the new control; again once it is shown, should it not have
        // taken the focus before.
        restore(focus)
        onMain { [weak self] in
            guard let self else { return }
            if let adjustment { gtk_adjustment_set_value(adjustment, position) }
            restore(focus)
        }
    }

    /// The control holding the focus, by its key that survives a rebuild, and where the text cursor was in it.
    private struct Focus {
        let key: String
        let cursor: Int32
    }

    /// Where the focus is, if in one of the form's controls.
    private func focused() -> Focus? {
        guard let root = gtk_widget_get_root(widget), let focus = gtk_root_get_focus(root),
              let key = keyed.first(where: { $0.value == focus || gtk_widget_is_ancestor(focus, $0.value) != 0 })?.key
        else { return nil }
        return Focus(key: key, cursor: cc_cursor(focus))
    }

    /// Puts the focus back into the control `focus` names, unless it is there already.
    private func restore(_ focus: Focus?) {
        guard let focus, let target = keyed[focus.key], cc_focus_within(widget, target) == 0 else { return }
        cc_focus(target, focus.cursor)
    }

    /// Changes the draft from a control and redraws; `shape` rebuilds the form (the change shows other fields).
    private func edit(shape: Bool = false, _ change: (inout BlockDraft) -> Void) {
        guard !quiet, session.editable else { return }
        change(&session.draft)
        if shape { rebuild() }
        sync()
    }

    private func keep(_ key: String, _ widget: Widget) -> Widget {
        keyed[key] = widget
        return widget
    }

    private func group(_ title: String, _ children: [Widget]) -> Widget {
        let g = adw_preferences_group_new()!
        adw_preferences_group_set_title(c(g), title)
        for child in children { adw_preferences_group_add(c(g), child) }
        return g
    }

    /// A row of the group's list: title, optional subtitle, and controls at its end.
    private func row(_ title: String, subtitle: String? = nil, _ suffixes: [Widget] = [], monospace: Bool = false) -> Widget {
        let r = adw_action_row_new()!
        adw_preferences_row_set_use_markup(c(r), 0)
        adw_preferences_row_set_title(c(r), title)
        if let subtitle { adw_action_row_set_subtitle(c(r), subtitle) }
        if monospace { gtk_widget_add_css_class(r, "monospace") }
        for s in suffixes {
            gtk_widget_set_valign(s, GTK_ALIGN_CENTER)
            adw_action_row_add_suffix(c(r), s)
        }
        return r
    }

    /// "This loosens a locked block" next to the part of the draft that does, with an unlock offer.
    private func loosens(_ part: BlockPart) -> Widget {
        let text = label("This loosens a locked block", ["error"])
        gtk_widget_set_hexpand(text, 1)
        let unlock = button("Unlock…", name: "Unlock to loosen \(part.rawValue)") { [weak self] in self.map { $0.window.openUnlock($0.session.draft.id) } }
        let line = box(false, spacing: 12, [text, unlock])
        syncers.append { [unowned self] in show(line, session.loosened(state).contains(part)) }
        return line
    }

    // MARK: Parts

    private func basics() -> Widget {
        let name = keep("name", entry(session.draft.name, name: "Name") { [weak self] text in self?.edit { $0.name = text } })
        gtk_widget_set_hexpand(name, 1)
        let nameRow = box(false, spacing: 12, [label("Name", wrap: false), name])
        let enabled = LabeledSwitch("On") { [weak self] on in self?.edit { $0.enabled = on } }
        keyed["enabled"] = enabled.toggle
        syncers.append { [unowned self] in
            enabled.update(session.draft.enabled, offered: session.offers(state) { $0.enabled.toggle() })
        }
        return box(true, spacing: 12, [nameRow, enabled.widget, loosens(.enabled)])
    }

    private func rules(exceptions: Bool) -> Widget {
        let kind = exceptions ? "exception" : "site"
        let list = exceptions ? session.draft.exceptions : session.draft.web
        var children: [Widget] = []
        for rule in list {
            let remove = button("Remove", name: "Remove \(kind) \(rule.pattern)") { [weak self] in
                guard let self else { return }
                edit(shape: true) { d in if exceptions { d.exceptions.removeAll { $0 == rule } } else { d.web.removeAll { $0 == rule } } }
            }
            syncers.append { [unowned self] in sensitive(remove, session.offersRemoving(rule, exceptions: exceptions, state)) }
            children.append(row(rule.pattern, [remove], monospace: true))
        }
        let hint = label(exceptions ? "Add exceptions, one per line" : "Add sites, one per line (e.g. example.com, example.com/path, *.xxx)",
                         ["dim-label", "caption"])
        let view = gtk_text_view_new()!
        gtk_text_view_set_monospace(c(view), 1)
        gtk_text_view_set_accepts_tab(c(view), 0)
        gtk_text_view_set_wrap_mode(c(view), GTK_WRAP_WORD_CHAR)
        cc_accessible_label(view, exceptions ? "Exceptions to add" : "Sites to add")
        let buffer = gtk_text_view_get_buffer(c(view))!
        let current = exceptions ? self.exceptions.text : sites.text
        gtk_text_buffer_set_text(buffer, current, -1)
        let frame = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_child(c(frame), view)
        gtk_scrolled_window_set_min_content_height(c(frame), 52)
        gtk_widget_add_css_class(frame, "card")
        gtk_widget_set_hexpand(frame, 1)
        let add = button("Add", name: exceptions ? "Add exceptions" : "Add sites") { [weak self] in
            guard let self else { return }
            if exceptions { self.exceptions.add(to: &session.draft, exceptions: true) } else { sites.add(to: &session.draft, exceptions: false) }
            rebuild()
            sync()
        }
        gtk_widget_set_valign(add, GTK_ALIGN_END)
        let inputRow = box(false, spacing: 8, [w(keep(exceptions ? "exceptions.input" : "sites.input", frame)), add])
        let problemsBox = box(true, spacing: 2)
        on(buffer, "changed") { [weak self] in
            guard let self else { return }
            var start = GtkTextIter(), end = GtkTextIter()
            gtk_text_buffer_get_bounds(buffer, &start, &end)
            // The buffer's text is a copy that is ours to free.
            guard let chars = gtk_text_buffer_get_text(buffer, &start, &end, 0) else { return }
            let text = String(cString: chars)
            g_free(chars)
            if exceptions { self.exceptions.typed(text) } else { sites.typed(text) }
            sync()
        }
        let lockedNote = label("Adding an exception loosens a locked block; it needs an unlock.", ["dim-label", "caption"])
        syncers.append { [unowned self] in
            let input = exceptions ? self.exceptions : sites
            let locked = exceptions && session.addingExceptionsLocked(state)
            sensitive(view, !locked)
            sensitive(add, input.canAdd && !locked)
            show(lockedNote, locked)
            removeChildren(problemsBox)
            for p in input.shown { append(problemsBox, label(p, ["error", "caption"])) }
            show(problemsBox, !input.shown.isEmpty)
        }
        let below = box(true, spacing: 6, [hint, inputRow, lockedNote, problemsBox, loosens(exceptions ? .exceptions : .sites)])
        return group(exceptions ? "Exceptions (allowed even when a site rule matches)" : "Sites", children + [below])
    }

    private func apps() -> Widget {
        var children: [Widget] = []
        for app in session.draft.apps {
            let title = Describe.app(app)
            let remove = button("Remove", name: "Remove app \(title)") { [weak self] in self?.edit(shape: true) { $0.apps.removeAll { $0 == app } } }
            syncers.append { [unowned self] in sensitive(remove, session.offersRemoving(app, state)) }
            children.append(row(title, subtitle: EditorSession.appNote(app), [remove]))
        }
        let addApp = keep("apps.addApp", button("Add App…", name: "Add App") { [weak self] in self?.chooseApp() })
        let addFile = keep("apps.addBinary", button("Add Executable…", name: "Add Executable") { [weak self] in self?.chooseFile(folder: false) })
        let addFolder = keep("apps.addFolder", button("Add Folder…", name: "Add Folder") { [weak self] in self?.chooseFile(folder: true) })
        let problem = label(appProblem ?? "", ["error", "caption"])
        show(problem, appProblem != nil)
        let below = box(true, spacing: 6, [box(false, spacing: 8, [addApp, addFile, addFolder]), problem, loosens(.apps)])
        return group("Apps", children + [below])
    }

    private func added(_ rule: AppRule?, problem: String?) {
        appProblem = problem
        if let rule { session.add(rule) }
        rebuild()
        sync()
    }

    private func chooseApp() {
        AppChooser.present(over: widget) { [weak self] app in self?.added(app.rule, problem: nil) }
    }

    private func chooseFile(folder: Bool) {
        let dialog = gtk_file_dialog_new()!
        gtk_file_dialog_set_title(dialog, folder ? "Choose a folder: every program inside it is blocked" : "Choose an executable to block")
        gtk_file_dialog_set_modal(dialog, 1)
        let parent: UnsafeMutablePointer<GtkWindow>? = gtk_widget_get_root(widget).map { c($0) }
        let (callback, data) = asyncReady { [weak self] source, result in
            guard let self, let source else { return }
            var error: UnsafeMutablePointer<GError>?
            let file = folder ? gtk_file_dialog_select_folder_finish(c(source), result, &error)
                : gtk_file_dialog_open_finish(c(source), result, &error)
            if let error { g_error_free(error) }
            guard let file, let cPath = g_file_get_path(file) else { return }
            let path = String(cString: cPath)
            g_free(cPath)
            g_object_unref(c(file))
            let (rule, problem) = DesktopApps.rule(chosen: path, isFolder: folder, isExecutable: FileManager.default.isExecutableFile(atPath: path))
            added(rule, problem: problem)
        }
        if folder {
            gtk_file_dialog_select_folder(dialog, parent, nil, callback, data)
        } else {
            gtk_file_dialog_open(dialog, parent, nil, callback, data)
        }
        g_object_unref(c(dialog))
    }

    private func schedule() -> Widget {
        let mode = ChoiceRow(name: "When", choices: [("Always", BlockMode.continuous), ("On a schedule", .scheduled)]) { [weak self] m in
            guard let self else { return }
            edit(shape: true) { $0.mode = m }
        }
        keyed["schedule.mode"] = mode.widget
        syncers.append { [unowned self] in mode.update(selected: session.draft.mode) { m in session.offersMode(m, state) } }
        var children: [Widget] = [box(false, spacing: 12, [label("When", wrap: false), mode.widget])]
        if session.draft.mode == .continuous {
            children.append(breakEditor(.continuous, key: "continuous"))
        } else {
            for i in session.draft.segments.indices { children.append(segment(i)) }
            children.append(keep("schedule.addSegment", button("Add Segment") { [weak self] in
                guard let self else { return }
                let day = DayNames.today(window.now)
                edit(shape: true) { $0.segments.append(SegmentDraft(day: day)) }
            }))
            children.append(label("On the same day, an end at or before the start ends on the next day; 24:00 is midnight.",
                                  ["dim-label", "caption"]))
        }
        children.append(loosens(.schedule))
        return group("Schedule", [box(true, spacing: 10, children)])
    }

    private func segment(_ i: Int) -> Widget {
        let n = i + 1
        let day = Choice<Int>(name: "Segment \(n) day", title: { DayNames.full[$0] }) { [weak self] d in
            guard let self else { return }
            edit { $0.segments[i].day = d }
        }
        let from = entry(session.draft.segments[i].from, name: "Segment \(n) from", chars: 6) { [weak self] t in
            guard let self else { return }
            edit { $0.segments[i].from = t }
        }
        let endDay = Choice<Int>(name: "Segment \(n) end day",
                                 title: { [weak self] a in self.map { DayNames.endDay(start: $0.session.draft.segments[i].day, after: a) } ?? "" }) { [weak self] a in
            guard let self else { return }
            edit { $0.segments[i].endsAfterDays = a }
        }
        let to = entry(session.draft.segments[i].to, name: "Segment \(n) to", chars: 6) { [weak self] t in
            guard let self else { return }
            edit { $0.segments[i].to = t }
        }
        let remove = button("Remove", name: "Remove segment \(n)") { [weak self] in
            guard let self else { return }
            let id = session.draft.segments[i].id
            edit(shape: true) { $0.segments.removeAll { $0.id == id } }
        }
        var lastStart = -1
        syncers.append { [unowned self] in
            guard i < session.draft.segments.count else { return }
            let s = session.draft.segments[i]
            day.update(session.dayChoices(segment: i, state), selected: s.day)
            // The end day's names follow the start day.
            if lastStart != s.day { endDay.update([], selected: 0); lastStart = s.day }
            endDay.update(session.endDayChoices(segment: i, state), selected: s.endsAfterDays)
            sensitive(remove, session.offersRemovingSegment(i, state))
        }
        let spacer = box(false)
        gtk_widget_set_hexpand(spacer, 1)
        let line = box(false, spacing: 8, [keep("segment.\(i).day", day.widget), keep("segment.\(i).from", from), label("to", wrap: false),
                                           keep("segment.\(i).endDay", endDay.widget), keep("segment.\(i).to", to), spacer, remove])
        let whole = box(true, spacing: 6, [label("Segment \(n)", ["heading"]), line, breakEditor(.segment(i), key: "segment.\(i)")])
        gtk_widget_add_css_class(whole, "card")
        for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] {
            side(line, 0)
        }
        let padded = box(true, spacing: 0, [whole])
        return padded
    }

    private func breakEditor(_ slot: EditorSession.BreakSlot, key: String) -> Widget {
        let what: String
        if case let .segment(i) = slot { what = "Segment \(i + 1) allowance" } else { what = "Allowance" }
        let allowance = LabeledSwitch(what) { [weak self] on in
            guard let self else { return }
            var rule = session.breakRule(slot)
            rule.allowance = on
            edit(shape: true) { EditorSession.set(rule, at: slot, in: &$0) }
        }
        keyed["\(key).allowance"] = allowance.toggle
        syncers.append { [unowned self] in
            allowance.update(session.breakRule(slot).allowance, offered: session.offersBreak(slot, state) { $0.allowance.toggle() })
        }
        var children = [allowance.widget]
        if session.breakRule(slot).allowance {
            let minutes = entry(session.breakRule(slot).minutes, name: "\(what) minutes", chars: 5) { [weak self] t in
                guard let self else { return }
                var rule = session.breakRule(slot)
                rule.minutes = t
                edit { EditorSession.set(rule, at: slot, in: &$0) }
            }
            let reset = Choice<AllowanceReset>(name: "\(what) resets every", title: { $0.rawValue }) { [weak self] value in
                guard let self else { return }
                var rule = session.breakRule(slot)
                rule.reset = value
                edit { EditorSession.set(rule, at: slot, in: &$0) }
            }
            syncers.append { [unowned self] in reset.update(session.resetChoices(slot, state), selected: session.breakRule(slot).reset) }
            children.append(box(false, spacing: 8, [keep("\(key).allowanceMinutes", minutes), label("min per", wrap: false),
                                                     keep("\(key).reset", reset.widget)]))
        }
        return box(true, spacing: 6, children)
    }

    private func lockGroup() -> Widget {
        let kind = ChoiceRow(name: "Lock", choices: [("None", LockDraft.Kind.none), ("Random text", .randomText), ("Delay", .delay)]) {
            [weak self] k in self?.edit(shape: true) { $0.lock.kind = k }
        }
        keyed["lock.kind"] = kind.widget
        syncers.append { [unowned self] in kind.update(selected: session.draft.lock.kind) { k in session.offersLock(state) { $0.kind = k } } }
        var children: [Widget] = [box(false, spacing: 12, [label("Lock", wrap: false), kind.widget])]
        switch session.draft.lock.kind {
        case .none:
            break
        case .randomText:
            let length = entry(session.draft.lock.textLength, name: "Text length", chars: 5) { [weak self] t in self?.edit { $0.lock.textLength = t } }
            let textKind = Choice<TextKind>(name: "Length in", title: { $0 == .characters ? "characters" : "words" }) { [weak self] k in
                guard let self else { return }
                edit { $0.lock.textKind = k }
            }
            syncers.append { [unowned self] in textKind.update(session.textKindChoices(state), selected: session.draft.lock.textKind) }
            let hidden = LabeledSwitch("Hide what I type") { [weak self] on in self?.edit { $0.lock.hidden = on } }
            let clear = LabeledSwitch("Clear the input on a wrong entry") { [weak self] on in self?.edit { $0.lock.clearOnError = on } }
            keyed["lock.hidden"] = hidden.toggle
            keyed["lock.clear"] = clear.toggle
            syncers.append { [unowned self] in
                hidden.update(session.draft.lock.hidden, offered: session.offersLock(state) { $0.hidden.toggle() })
                clear.update(session.draft.lock.clearOnError, offered: session.offersLock(state) { $0.clearOnError.toggle() })
            }
            children += [box(false, spacing: 8, [keep("lock.length", length), keep("lock.textKind", textKind.widget)]), hidden.widget, clear.widget]
        case .delay:
            let minutes = entry(session.draft.lock.delayMinutes, name: "Delay minutes", chars: 6) { [weak self] t in self?.edit { $0.lock.delayMinutes = t } }
            children.append(box(false, spacing: 8, [label("Wait", wrap: false), keep("lock.delay", minutes),
                                                     label("minutes after asking to unlock", wrap: false)]))
        }
        let window = LabeledSwitch("Lock window") { [weak self] on in self?.edit(shape: true) { $0.lock.hasLockWindow = on } }
        keyed["lock.window"] = window.toggle
        syncers.append { [unowned self] in
            window.update(session.draft.lock.hasLockWindow, offered: session.offersLock(state) { $0.hasLockWindow.toggle() })
        }
        children.append(window.widget)
        if session.draft.lock.hasLockWindow {
            let windowKind = Choice<LockWindow.Kind>(name: "Unlocking is",
                                                     title: { $0 == .lockedDuring ? "impossible during" : "only possible during" }) { [weak self] k in
                guard let self else { return }
                edit { $0.lock.window.kind = k }
            }
            syncers.append { [unowned self] in windowKind.update(session.windowKindChoices(state), selected: session.draft.lock.window.kind) }
            let from = entry(session.draft.lock.window.from, name: "Lock window from", chars: 6) { [weak self] t in self?.edit { $0.lock.window.from = t } }
            let to = entry(session.draft.lock.window.to, name: "Lock window to", chars: 6) { [weak self] t in self?.edit { $0.lock.window.to = t } }
            let days = box(false, spacing: 0)
            gtk_widget_add_css_class(days, "linked")
            for d in 0 ..< 7 {
                let toggle = gtk_toggle_button_new_with_label(Describe.dayNames[d])!
                cc_accessible_label(toggle, "Lock window on \(DayNames.full[d])")
                onPointer(toggle, "notify::active") { [weak self] _ in
                    guard let self else { return }
                    let on = gtk_toggle_button_get_active(c(toggle)) != 0
                    edit { d0 in if on { d0.lock.window.days.insert(d) } else { d0.lock.window.days.remove(d) } }
                }
                syncers.append { [unowned self] in
                    let on = session.draft.lock.window.days.contains(d)
                    if (gtk_toggle_button_get_active(c(toggle)) != 0) != on { gtk_toggle_button_set_active(c(toggle), on ? 1 : 0) }
                    sensitive(toggle, session.offersWindowDay(d, state))
                }
                append(days, keep("lock.window.day.\(d)", toggle))
            }
            children += [box(false, spacing: 8, [label("Unlocking is", wrap: false), keep("lock.window.kind", windowKind.widget)]),
                         box(false, spacing: 8, [keep("lock.window.from", from), label("to", wrap: false), keep("lock.window.to", to)]),
                         days]
        }
        children.append(loosens(.lock))
        return group("Lock", [box(true, spacing: 10, children)])
    }
}
