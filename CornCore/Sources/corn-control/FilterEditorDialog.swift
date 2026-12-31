import CGtk
import CornCore
import CornWindow
import Foundation

/// Creates or edits one filter: draws `FilterEditorSession` and forwards input to it, with the block editor's rules.
/// Saving sends the whole filter; the daemon refuses a loosening edit of a locked filter and its answer is shown as it
/// worded it. While the filter is locked only stricter edits are offered, and a typed change that loosens it is
/// flagged before Save. A refresh never touches what is typed; the form is rebuilt only when its shape changes, with
/// the focus and the text cursor back where they were. While a request is on its way the form takes no input. Cancel,
/// Escape and closing the window ask before throwing a changed draft away.
///
/// Signal handlers hold the dialog weakly: GTK may emit a signal after `closed`, when the window has let it go.
final class FilterEditorDialog: OpenEditor {
    let widget: Widget
    private unowned let window: MainWindow
    private var session: FilterEditorSession
    private var source = SourceInput()
    private var allowlist = DomainInput()
    private var extra = DomainInput()

    private let banner: OpaquePointer
    private let scroll: Widget
    private let form: Widget
    private let problems: Widget
    private let errorRow: Widget
    private let errorLabel: Widget
    private let errorUnlock: Widget
    private let delete: Widget
    private let save: Widget

    private var syncers: [() -> Void] = []
    private var keyed: [String: Widget] = [:]
    private var builtLocked: Bool?
    private var quiet = false

    private var state: WindowState { window.state }

    init(session: FilterEditorSession, window: MainWindow) {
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
        margins(form, 18)
        scroll = gtk_scrolled_window_new()
        gtk_scrolled_window_set_child(c(scroll), form)
        gtk_scrolled_window_set_policy(c(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_widget_set_vexpand(scroll, 1)

        problems = box(true, spacing: 4)
        errorLabel = label("", ["error"])
        gtk_widget_set_hexpand(errorLabel, 1)
        cc_accessible_description(errorLabel, "The daemon's answer")
        errorUnlock = gtk_button_new_with_label("Unlock…")
        cc_accessible_label(errorUnlock, "Unlock this filter")
        errorRow = box(false, spacing: 12, [errorLabel, errorUnlock])
        delete = gtk_button_new_with_label("Delete Filter")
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
        margins(footer, 12)

        let content = box(true, spacing: 0, [w(banner), scroll, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, footer])
        let toolbar = adw_toolbar_view_new()!
        adw_toolbar_view_add_top_bar(c(toolbar), adw_header_bar_new())
        adw_toolbar_view_set_content(c(toolbar), content)
        adw_dialog_set_child(c(widget), toolbar)
        adw_dialog_set_default_widget(c(widget), save)

        on(save, "clicked") { [weak self] in self?.send(.save) }
        on(cancel, "clicked") { [weak self] in if let self { adw_dialog_close(c(widget)) } }
        on(widget, "close-attempt") { [weak self] in self.map { $0.confirmDiscard(then: $0.window.afterDiscard) } }
        on(delete, "clicked") { [weak self] in self?.confirmDelete() }
        on(errorUnlock, "clicked") { [weak self] in self.map { $0.window.openUnlock($0.session.target) } }
        on(banner, "button-clicked") { [weak self] in
            guard let self else { return }
            switch session.banner(state) {
            case .locked?: window.openUnlock(session.target)
            case .unlocked?: send(.lockAgain)
            case .always?, nil: break
            }
        }
    }

    func present(over parent: Widget, closed: @escaping () -> Void) {
        on(widget, "closed", closed)
        render()
        adw_dialog_present(c(widget), parent)
    }

    func render() {
        let locked = session.stricter(state) != nil
        if builtLocked != locked { rebuild() }
        sync()
    }

    var hasChanges: Bool { session.asksBeforeClosing(typed: [source.url, allowlist.text, extra.text]) }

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
                render()
                restore(focus)
            }
        }
    }

    private func confirmDelete() {
        let name = session.draft.name.isEmpty ? "this filter" : session.draft.name
        let alert = adw_alert_dialog_new("Delete \(name)?", "The filter and its lock are removed. This can't be undone.")!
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

    func confirmDiscard(then discarded: (() -> Void)?) {
        let alert = adw_alert_dialog_new("Discard changes?", "What you changed in this filter hasn't been saved.")!
        adw_alert_dialog_add_response(c(alert), "keep", "_Keep Editing")
        adw_alert_dialog_add_response(c(alert), "discard", "_Discard")
        adw_alert_dialog_set_response_appearance(c(alert), "discard", ADW_RESPONSE_DESTRUCTIVE)
        adw_alert_dialog_set_default_response(c(alert), "keep")
        adw_alert_dialog_set_close_response(c(alert), "keep")
        onPointer(alert, "response") { [weak self] response in
            guard let self, let response, String(cString: response.assumingMemoryBound(to: CChar.self)) == "discard" else { return }
            discarded?()
            adw_dialog_force_close(c(widget))
        }
        adw_dialog_present(c(alert), widget)
    }

    // MARK: Drawing

    private func sync() {
        quiet = true
        defer { quiet = false }
        switch session.banner(state) {
        case .locked?:
            adw_banner_set_title(banner, "Locked — you can only make this filter stricter.")
            adw_banner_set_button_label(banner, session.busy ? nil : "Unlock…")
        case .unlocked?:
            adw_banner_set_title(banner, "Unlocked — you can loosen this filter until you lock it again.")
            adw_banner_set_button_label(banner, session.busy ? nil : "Lock again")
        case .always?:
            adw_banner_set_title(banner, "Always locked — this filter holds the resolver settings, so it can only get stricter.")
            adw_banner_set_button_label(banner, nil)
        case nil:
            break
        }
        adw_banner_set_revealed(banner, session.banner(state) == nil ? 0 : 1)
        sensitive(scroll, session.editable)
        adw_dialog_set_can_close(c(widget), hasChanges ? 0 : 1)
        for f in syncers { f() }

        removeChildren(problems)
        var lines = session.draft.problems
        if session.vanished(state) { lines.append("This filter no longer exists in corn-controld; saving creates it again.") }
        for p in lines {
            let l = label(p, ["warning"])
            cc_accessible_description(l, "Problem")
            append(problems, l)
        }
        show(problems, !lines.isEmpty)
        setText(errorLabel, session.daemonError ?? "")
        show(errorRow, session.daemonError != nil)
        show(errorUnlock, session.refused)
        show(delete, session.showsDelete)
        sensitive(delete, session.canDelete(state))
        sensitive(save, session.canSave(state))
    }

    private func rebuild() {
        let focus = focused()
        let adjustment = gtk_scrolled_window_get_vadjustment(c(scroll))
        let position = adjustment.map { gtk_adjustment_get_value($0) } ?? 0
        builtLocked = session.stricter(state) != nil
        syncers = []
        keyed = [:]
        removeChildren(form)
        append(form, basics())
        append(form, lists())
        append(form, domains(allowlist: true))
        append(form, domains(allowlist: false))
        append(form, lockGroup())
        // At once, so a key pressed next goes into the new control. GTK drops the first grab after the focused
        // control was removed (the window's focus stays empty), so it is grabbed twice; then again ahead of the input
        // events already queued (a key handled first goes to whatever has the focus, here none), should it not have
        // taken the focus or lost it since. Each miss is noted in the log.
        if !restore(focus), let focus {
            let state = keyed[focus.key].map(focusState) ?? ""
            if restore(focus) {
                note("focus: \(focus.key) dropped the first grab after the form was rebuilt (\(state)); the second took it")
            } else {
                note("focus: \(focus.key) didn't take the focus at once after the form was rebuilt (\(state))")
            }
        }
        onMain(aheadOfInput: true) { [weak self] in
            guard let self, let focus, !holds(focus) else { return }
            note("focus: \(focus.key) is put back ahead of input")
            if !restore(focus) { note("focus: \(focus.key) didn't take the focus ahead of input either") }
        }
        cc_scroll_back(scroll, position)
    }

    private struct Focus {
        let key: String
        let cursor: Int32
        /// The button of a choice row that had it (`cc_focused_child`), -1 for any other control.
        let child: Int32
    }

    private func focused() -> Focus? {
        guard let root = gtk_widget_get_root(widget), let focus = gtk_root_get_focus(root),
              let key = keyed.first(where: { $0.value == focus || gtk_widget_is_ancestor(focus, $0.value) != 0 })?.key
        else { return nil }
        return Focus(key: key, cursor: cc_cursor(focus), child: keyed[key].map { cc_focused_child($0, focus) } ?? -1)
    }

    @discardableResult
    private func restore(_ focus: Focus?) -> Bool {
        guard let focus, let target = keyed[focus.key] else { return true }
        if !holds(focus) { cc_focus_child(target, focus.child, focus.cursor) }
        return holds(focus)
    }

    /// Whether the control `focus` names has the focus (true when the form has no such control any more).
    private func holds(_ focus: Focus) -> Bool {
        guard let target = keyed[focus.key] else { return true }
        return cc_focus_within(widget, target) != 0
    }

    private func edit(shape: Bool = false, _ change: (inout FilterDraft) -> Void) {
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

    private func loosens(_ part: FilterPart) -> Widget {
        let text = label("This loosens a locked filter", ["error"])
        gtk_widget_set_hexpand(text, 1)
        let unlock = button("Unlock…", name: "Unlock to loosen \(part.rawValue)") { [weak self] in self.map { $0.window.openUnlock($0.session.target) } }
        let line = box(false, spacing: 12, [text, unlock])
        syncers.append { [unowned self] in
            show(line, session.loosened(state).contains(part))
            show(unlock, !session.draft.isProtection)
        }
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

    private func lists() -> Widget {
        var children: [Widget] = []
        for s in session.draft.sources {
            let remove = button("Remove", name: "Remove list \(s.url)") { [weak self] in self?.edit(shape: true) { $0.sources.removeAll { $0 == s } } }
            syncers.append { [unowned self] in sensitive(remove, session.offersRemoving(s, state)) }
            children.append(row(s.url, subtitle: "\(s.format.rawValue) · \(state.list(s)?.summary ?? "not fetched yet")", [remove], monospace: true))
        }
        let url = keep("lists.url", entry(source.url, name: "List address") { [weak self] text in
            guard let self, !quiet else { return }
            source.typed(text)
            sync()
        })
        gtk_entry_set_placeholder_text(c(url), "https://…")
        gtk_widget_set_hexpand(url, 1)
        let format = Choice<ListFormat>(name: "List format", title: { $0.rawValue }) { [weak self] f in self?.source.format = f }
        format.update(ListFormat.allCases, selected: source.format)
        let add = button("Add", name: "Add list") { [weak self] in
            guard let self, session.editable else { return }
            source.add(to: &session.draft)
            rebuild()
            sync()
        }
        let problem = label("", ["error", "caption"])
        syncers.append { [unowned self] in
            sensitive(add, source.canAdd)
            setText(problem, source.problem ?? "")
            show(problem, source.problem != nil)
        }
        on(url, "activate") { [weak self] in
            guard let self, source.canAdd, session.editable else { return }
            source.add(to: &session.draft)
            rebuild()
            sync()
        }
        let below = box(true, spacing: 6, [box(false, spacing: 8, [url, keep("lists.format", format.widget), add]), problem, loosens(.lists)])
        return group("Lists", children + [below])
    }

    private func domains(allowlist: Bool) -> Widget {
        let key = allowlist ? "allowlist" : "extra"
        let list = allowlist ? session.draft.allowlist : session.draft.extraDomains
        var children: [Widget] = []
        for domain in list {
            let remove = button("Remove", name: "Remove \(allowlist ? "allowed" : "extra") domain \(domain)") { [weak self] in
                self?.edit(shape: true) { d in if allowlist { d.allowlist.removeAll { $0 == domain } } else { d.extraDomains.removeAll { $0 == domain } } }
            }
            syncers.append { [unowned self] in sensitive(remove, session.offersRemoving(domain: domain, allowlist: allowlist, state)) }
            children.append(row(domain, [remove], monospace: true))
        }
        let hint = label("Add domains, one per line; each covers its subdomains", ["dim-label", "caption"])
        let view = gtk_text_view_new()!
        gtk_text_view_set_monospace(c(view), 1)
        gtk_text_view_set_accepts_tab(c(view), 0)
        gtk_text_view_set_wrap_mode(c(view), GTK_WRAP_WORD_CHAR)
        cc_accessible_label(view, allowlist ? "Allowed domains to add" : "Extra domains to add")
        let buffer = gtk_text_view_get_buffer(c(view))!
        gtk_text_buffer_set_text(buffer, allowlist ? self.allowlist.text : extra.text, -1)
        let frame = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_child(c(frame), view)
        gtk_scrolled_window_set_min_content_height(c(frame), 52)
        gtk_widget_add_css_class(frame, "card")
        gtk_widget_set_hexpand(frame, 1)
        let add = button("Add", name: allowlist ? "Add allowed domains" : "Add extra domains") { [weak self] in
            guard let self, session.editable else { return }
            if allowlist { self.allowlist.add(to: &session.draft, allowlist: true) } else { extra.add(to: &session.draft, allowlist: false) }
            rebuild()
            sync()
        }
        gtk_widget_set_valign(add, GTK_ALIGN_END)
        let problemsBox = box(true, spacing: 2)
        on(buffer, "changed") { [weak self] in
            guard let self else { return }
            var start = GtkTextIter(), end = GtkTextIter()
            gtk_text_buffer_get_bounds(buffer, &start, &end)
            guard let chars = gtk_text_buffer_get_text(buffer, &start, &end, 0) else { return }
            let text = String(cString: chars)
            g_free(chars)
            if allowlist { self.allowlist.typed(text) } else { extra.typed(text) }
            sync()
        }
        let lockedNote = label("Allowing a domain loosens a locked filter; it needs an unlock.", ["dim-label", "caption"])
        syncers.append { [unowned self] in
            let input = allowlist ? self.allowlist : extra
            let locked = allowlist && session.addingAllowlistLocked(state)
            sensitive(view, !locked)
            sensitive(add, input.canAdd && !locked)
            show(lockedNote, locked)
            removeChildren(problemsBox)
            for p in input.problems { append(problemsBox, label(p, ["error", "caption"])) }
            show(problemsBox, !input.problems.isEmpty)
        }
        let below = box(true, spacing: 6, [hint, box(false, spacing: 8, [w(keep("\(key).input", frame)), add]), lockedNote, problemsBox,
                                           loosens(allowlist ? .allowlist : .extraDomains)])
        return group(allowlist ? "Allowlist (never blocked by this filter's lists)" : "Extra domains (blocked on top of the lists)",
                     children + [below])
    }

    private func lockGroup() -> Widget {
        if session.draft.isProtection {
            return group("Lock", [label("Always locked: this filter holds the resolver settings, so it can only get stricter.")])
        }
        let form = LockForm(
            draft: { [unowned self] in session.draft.lock },
            edit: { [weak self] shape, change in self?.edit(shape: shape) { change(&$0.lock) } },
            offers: { [unowned self] change in session.offersLock(state, change) },
            textKinds: { [unowned self] in session.textKindChoices(state) },
            windowKinds: { [unowned self] in session.windowKindChoices(state) },
            offersDay: { [unowned self] d in session.offersWindowDay(d, state) },
            keep: { [unowned self] key, widget in keep(key, widget) },
            sync: { [unowned self] f in syncers.append(f) })
        return group("Lock", [box(true, spacing: 10, form.controls() + [loosens(.lock)])])
    }
}
