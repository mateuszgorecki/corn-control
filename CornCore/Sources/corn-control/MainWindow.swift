import CGtk
import CornCore
import CornWindow
import Foundation

/// The block list window: draws `WindowState`, sends what the user does to the daemon through `DaemonLink`, and opens
/// the editor and the unlock dialog. It decides nothing itself.
final class MainWindow {
    let window: Widget
    private let link: DaemonLink
    private(set) var state = WindowState()
    private var plan = RefreshPlan()
    private var timer: UInt32 = 0

    private let daemonBanner: OpaquePointer
    private let agentBanner: OpaquePointer
    private let stack: Widget
    private let list: Widget
    private var rows: [UUID: RowWidgets] = [:]
    private var order: [UUID] = []
    private let noticeBar: Widget
    private let noticeLabel: Widget
    private let noticeUnlock: Widget
    private let newButton: Widget

    private var editor: EditorDialog?
    private var unlock: UnlockDialog?

    init(application: Ptr, link: DaemonLink) {
        self.link = link
        window = adw_application_window_new(c(application))
        gtk_window_set_title(c(window), "corn-control")
        gtk_window_set_default_size(c(window), 900, 600)
        cc_accessible_label(window, "corn-control")

        let header = adw_header_bar_new()!
        newButton = gtk_button_new_with_mnemonic("_New Block")
        cc_accessible_label(newButton, "New Block")
        gtk_widget_set_tooltip_text(newButton, "New Block (Ctrl+N)")
        adw_header_bar_pack_start(c(header), newButton)

        daemonBanner = c(adw_banner_new("")!)
        adw_banner_set_use_markup(daemonBanner, 0)
        agentBanner = c(adw_banner_new("")!)
        adw_banner_set_use_markup(agentBanner, 0)

        list = gtk_list_box_new()
        gtk_list_box_set_selection_mode(c(list), GTK_SELECTION_NONE)
        gtk_widget_add_css_class(list, "boxed-list")
        cc_accessible_label(list, "Blocks")
        let clamp = adw_clamp_new()!
        adw_clamp_set_maximum_size(c(clamp), 1100)
        adw_clamp_set_child(c(clamp), list)
        for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] {
            side(clamp, 12)
        }
        let scroll = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_child(c(scroll), clamp)
        gtk_scrolled_window_set_policy(c(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)

        let empty = adw_status_page_new()!
        adw_status_page_set_title(c(empty), "No blocks")
        adw_status_page_set_description(c(empty), "Add a block to start.")
        adw_status_page_set_icon_name(c(empty), "action-unavailable-symbolic")
        let waiting = adw_status_page_new()!
        adw_status_page_set_title(c(waiting), "corn-controld")
        adw_status_page_set_icon_name(c(waiting), "network-offline-symbolic")

        stack = gtk_stack_new()
        gtk_stack_add_named(c(stack), scroll, "list")
        gtk_stack_add_named(c(stack), empty, "empty")
        gtk_stack_add_named(c(stack), waiting, "waiting")
        gtk_widget_set_vexpand(stack, 1)

        noticeLabel = label("", ["notice"])
        gtk_widget_set_hexpand(noticeLabel, 1)
        gtk_label_set_selectable(c(noticeLabel), 1)
        cc_accessible_description(noticeLabel, "The daemon's answer")
        noticeUnlock = gtk_button_new_with_label("Unlock…")
        noticeBar = box(false, spacing: 12, [noticeLabel, noticeUnlock])
        for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] {
            side(noticeBar, 12)
        }

        let content = box(true, spacing: 0, [w(daemonBanner), w(agentBanner), stack, noticeBar])
        let toolbar = adw_toolbar_view_new()!
        adw_toolbar_view_add_top_bar(c(toolbar), header)
        adw_toolbar_view_set_content(c(toolbar), content)
        adw_application_window_set_content(c(window), toolbar)

        on(newButton, "clicked") { [unowned self] in openEditor(nil) }
        on(noticeUnlock, "clicked") { [unowned self] in
            if let id = state.unlockOffer { openUnlock(id) }
        }
        shortcut("<Control>n") { [unowned self] in openEditor(nil) }
        shortcut("<Control>w") { [unowned self] in gtk_window_close(c(window)) }
        shortcut("<Control>r") { [unowned self] in refresh() }
        onBool(window, "close-request") { [unowned self] in
            // Closing the window ends the process; nothing polls once it is gone.
            plan.windowOpen = false
            if timer != 0 { g_source_remove(timer); timer = 0 }
            return false
        }
        render()
    }

    /// Shows the window and starts asking the daemon every 2 s while it is open.
    func present() {
        gtk_window_present(c(window))
        guard !plan.windowOpen else { return }
        plan.windowOpen = true
        refresh()
        timer = every(milliseconds: UInt32(plan.interval * 1000)) { [unowned self] in
            refresh()
            tick()
            return plan.windowOpen
        }
    }

    private func shortcut(_ trigger: String, _ f: @escaping () -> Void) {
        let controller = gtk_shortcut_controller_new()!
        gtk_shortcut_controller_set_scope(c(controller), GTK_SHORTCUT_SCOPE_GLOBAL)
        let data = Unmanaged.passRetained(ShortcutBox(f)).toOpaque()
        let action = gtk_callback_action_new({ _, _, data in
            Unmanaged<ShortcutBox>.fromOpaque(data!).takeUnretainedValue().f()
            return 1
        }, data, { data in Unmanaged<ShortcutBox>.fromOpaque(data!).release() })
        gtk_shortcut_controller_add_shortcut(c(controller), gtk_shortcut_new(gtk_shortcut_trigger_parse_string(trigger), action))
        gtk_widget_add_controller(window, c(controller))
    }

    // MARK: The daemon

    /// Asks for status and configuration (never two at once); the answer redraws the window and any open dialog.
    func refresh() {
        guard plan.want() else { return }
        link.send(RefreshPlan.requests) { [unowned self] outcomes in
            state.refreshed(status: outcomes.first ?? .unreachable("no answer"), snapshot: outcomes.count > 1 ? outcomes[1] : nil,
                            monotonic: DaemonTimeAnchor.monotonicNow())
            render()
            if plan.finished() { refresh() }
        }
    }

    /// Sends a change from the list and shows the daemon's answer under it.
    private func change(_ request: DaemonRequest, block: UUID) {
        link.send(request) { [unowned self] outcome in
            state.answered(outcome, block: block)
            render()
            refresh()
        }
    }

    /// Sends a request for a dialog; its answer comes to `then`, then the window refreshes.
    func send(_ request: DaemonRequest, then: @escaping (Outcome) -> Void) {
        link.send(request) { [unowned self] outcome in
            if case .unreachable = outcome { state.answered(outcome, block: UUID()) }
            then(outcome)
            refresh()
        }
    }

    var now: Date { state.now(monotonic: DaemonTimeAnchor.monotonicNow(), fallback: Date()) }

    // MARK: Drawing

    /// Once a second: countdowns move without a new status.
    private func tick() {
        renderRows()
        unlock?.render()
    }

    private func render() {
        let daemon = state.daemonLine
        adw_banner_set_title(daemonBanner, daemon ?? "")
        adw_banner_set_revealed(daemonBanner, daemon == nil ? 0 : 1)
        let agent = state.agentLine
        adw_banner_set_title(agentBanner, agent ?? "")
        adw_banner_set_revealed(agentBanner, agent == nil ? 0 : 1)

        let page = state.isEmpty ? "empty" : state.configuration.blocks.isEmpty && state.reach != .answering ? "waiting" : "list"
        if String(cString: gtk_stack_get_visible_child_name(c(stack))) != page { gtk_stack_set_visible_child_name(c(stack), page) }
        renderRows()

        if let notice = state.notice {
            setText(noticeLabel, notice.text)
            if notice.isError { gtk_widget_add_css_class(noticeLabel, "error") } else { gtk_widget_remove_css_class(noticeLabel, "error") }
        }
        show(noticeBar, state.notice != nil)
        let offer = state.unlockOffer
        show(noticeUnlock, offer != nil)
        if let offer { cc_accessible_label(noticeUnlock, "Unlock \(state.block(offer)?.name ?? "the block")") }

        editor?.render()
        unlock?.render()
    }

    private func renderRows() {
        let rowsNow = state.rows(now: now)
        let ids = rowsNow.map(\.id)
        if ids != order {
            // The set of blocks changed: rows are rebuilt (keeping those that stay, so focus survives).
            var keep: [UUID: RowWidgets] = [:]
            while let child = gtk_widget_get_first_child(list) { gtk_list_box_remove(c(list), child) }
            for row in rowsNow {
                let widgets = rows[row.id] ?? RowWidgets(id: row.id, window: self)
                keep[row.id] = widgets
                gtk_list_box_append(c(list), widgets.row)
            }
            rows = keep
            order = ids
        }
        for row in rowsNow { rows[row.id]?.update(row) }
    }

    // MARK: Actions

    fileprivate func toggled(_ id: UUID, _ on: Bool) {
        guard let row = state.rows(now: now).first(where: { $0.id == id }) else { return }
        change(row.switchRequest(on), block: id)
    }

    fileprivate func lockAction(_ id: UUID) {
        guard let row = state.rows(now: now).first(where: { $0.id == id }), let action = row.lockAction else { return }
        switch action {
        case .unlock: openUnlock(id)
        case .lockAgain: change(row.lockAgainRequest, block: id)
        }
    }

    /// Opens the editor for block `id`, or for a new block.
    func openEditor(_ id: UUID?) {
        guard editor == nil else { return }
        let session: EditorSession
        if let id {
            guard let block = state.block(id) else { return }
            session = EditorSession(editing: block)
        } else {
            session = EditorSession()
        }
        let dialog = EditorDialog(session: session, window: self)
        editor = dialog
        dialog.present(over: window) { [unowned self] in editor = nil }
    }

    /// Opens the unlock dialog for block `id` (over the editor when one is open).
    func openUnlock(_ id: UUID) {
        guard unlock == nil else { return }
        let dialog = UnlockDialog(block: id, window: self)
        unlock = dialog
        dialog.present(over: editor?.widget ?? window) { [unowned self] in unlock = nil }
    }
}

private final class ShortcutBox {
    let f: () -> Void
    init(_ f: @escaping () -> Void) { self.f = f }
}

/// The widgets of one block's row.
private final class RowWidgets {
    let row: Widget
    private let toggle: Widget
    private let name: Widget
    private let summary: Widget
    private let activity: Widget
    private let lock: Widget
    private let edit: Widget
    private let lockButton: Widget
    private var quiet = false

    init(id: UUID, window: MainWindow) {
        toggle = gtk_switch_new()
        gtk_widget_set_valign(toggle, GTK_ALIGN_CENTER)
        name = label("", ["heading"])
        summary = label("", ["dim-label", "caption"])
        let left = box(true, spacing: 2, [name, summary])
        gtk_widget_set_hexpand(left, 1)
        gtk_widget_set_valign(left, GTK_ALIGN_CENTER)
        activity = label("", [], xalign: 1)
        gtk_label_set_justify(c(activity), GTK_JUSTIFY_RIGHT)
        lock = label("", ["dim-label", "caption"], xalign: 1)
        let right = box(true, spacing: 2, [activity, lock])
        gtk_widget_set_valign(right, GTK_ALIGN_CENTER)
        edit = button("Edit…") { [unowned window] in window.openEditor(id) }
        gtk_widget_set_valign(edit, GTK_ALIGN_CENTER)
        lockButton = button("Unlock…") { [unowned window] in window.lockAction(id) }
        gtk_widget_set_valign(lockButton, GTK_ALIGN_CENTER)
        let content = box(false, spacing: 12, [toggle, left, right, edit, lockButton])
        for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] {
            side(content, 10)
        }
        row = gtk_list_box_row_new()
        gtk_list_box_row_set_activatable(c(row), 0)
        gtk_list_box_row_set_child(c(row), content)
        // Held while the row is out of the list (the list is refilled when the blocks change); `deinit` lets it go.
        g_object_ref_sink(c(row))
        onStateSet(toggle) { [weak self, unowned window] on in
            guard let self, !quiet else { return false }
            // The switch shows the daemon's word: it moves when the refresh after the answer says so.
            window.toggled(id, on)
            return true
        }
    }

    deinit { g_object_unref(c(row)) }

    func update(_ r: BlockRow) {
        quiet = true
        defer { quiet = false }
        if (gtk_switch_get_active(c(toggle)) != 0) != r.enabled { gtk_switch_set_active(c(toggle), r.enabled ? 1 : 0) }
        if (gtk_switch_get_state(c(toggle)) != 0) != r.enabled { gtk_switch_set_state(c(toggle), r.enabled ? 1 : 0) }
        sensitive(toggle, r.switchable)
        cc_accessible_label(toggle, "Switch \(r.name)")
        cc_accessible_description(toggle, r.switchable ? (r.enabled ? "on" : "off") : "on, locked: unlock to switch it off")
        gtk_widget_set_tooltip_text(toggle, r.switchable ? nil : "Locked: unlock the block to switch it off")
        setText(name, r.name)
        setText(summary, r.summary)
        setText(activity, r.activity)
        setText(lock, r.lock)
        cc_accessible_label(edit, "Edit \(r.name)")
        switch r.lockAction {
        case .unlock?:
            gtk_button_set_label(c(lockButton), "Unlock…")
            cc_accessible_label(lockButton, "Unlock \(r.name)")
        case .lockAgain?:
            gtk_button_set_label(c(lockButton), "Lock again")
            cc_accessible_label(lockButton, "Lock \(r.name) again")
        case nil:
            break
        }
        show(lockButton, r.lockAction != nil)
    }
}
