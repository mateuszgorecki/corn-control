import CGtk
import CornCore
import CornWindow
import Foundation

/// The Blocks section: the block list (or its empty or waiting state) and the daemon's answer to the last change.
final class BlocksPage {
    let widget: Widget
    unowned var window: MainWindow!
    private let stack: Widget
    private let list: Widget
    private var rows: [UUID: BlockRowWidgets] = [:]
    private var order: [UUID] = []
    private let notice: NoticeBar

    init() {
        list = gtk_list_box_new()
        gtk_list_box_set_selection_mode(c(list), GTK_SELECTION_NONE)
        gtk_widget_add_css_class(list, "boxed-list")
        cc_accessible_label(list, "Blocks")
        let empty = adw_status_page_new()!
        adw_status_page_set_title(c(empty), "No blocks")
        adw_status_page_set_description(c(empty), "Add a block to start.")
        adw_status_page_set_icon_name(c(empty), "action-unavailable-symbolic")
        stack = listStack(list, empty: empty)
        notice = NoticeBar()
        widget = box(true, spacing: 0, [stack, notice.widget])
        notice.unlockClicked = { [unowned self] in if let target = window.state.unlockOffer { window.openUnlock(target) } }
    }

    func render(_ state: WindowState, now: Date) {
        let page = state.isEmpty ? "empty" : state.configuration.blocks.isEmpty && state.reach != .answering ? "waiting" : "list"
        showPage(stack, page)
        renderRows(state, now: now)
        let offer = state.unlockOffer
        notice.render(state.notice, unlock: offer.map { "Unlock \(state.subject($0)?.name ?? "the block")" })
    }

    func renderRows(_ state: WindowState, now: Date) {
        let rowsNow = state.rows(now: now)
        let ids = rowsNow.map(\.id)
        if ids != order {
            // The set of blocks changed: rows are rebuilt (keeping those that stay, so focus survives).
            var keep: [UUID: BlockRowWidgets] = [:]
            while let child = gtk_widget_get_first_child(list) { gtk_list_box_remove(c(list), child) }
            for row in rowsNow {
                let widgets = rows[row.id] ?? BlockRowWidgets(id: row.id, page: self)
                keep[row.id] = widgets
                gtk_list_box_append(c(list), widgets.row)
            }
            rows = keep
            order = ids
        }
        for row in rowsNow { rows[row.id]?.update(row) }
    }

    fileprivate func toggled(_ id: UUID, _ on: Bool) {
        guard let row = window.state.rows(now: window.now).first(where: { $0.id == id }) else { return }
        window.change(row.switchRequest(on), target: .block(id))
    }

    fileprivate func lockAction(_ id: UUID) {
        guard let row = window.state.rows(now: window.now).first(where: { $0.id == id }), let action = row.lockAction else { return }
        switch action {
        case .unlock: window.openUnlock(.block(id))
        case .lockAgain: window.change(row.lockAgainRequest, target: .block(id))
        }
    }

    fileprivate func edit(_ id: UUID) { window.openEditor(id) }
}

/// A list in a stack with its empty state and a page for while the daemon doesn't answer.
func listStack(_ list: Widget, empty: Widget) -> Widget {
    let clamp = adw_clamp_new()!
    adw_clamp_set_maximum_size(c(clamp), 1100)
    adw_clamp_set_child(c(clamp), list)
    margins(clamp, 12)
    let scroll = gtk_scrolled_window_new()!
    gtk_scrolled_window_set_child(c(scroll), clamp)
    gtk_scrolled_window_set_policy(c(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
    let waiting = adw_status_page_new()!
    adw_status_page_set_title(c(waiting), "corn-controld")
    adw_status_page_set_icon_name(c(waiting), "network-offline-symbolic")
    let stack = gtk_stack_new()!
    gtk_stack_add_named(c(stack), scroll, "list")
    gtk_stack_add_named(c(stack), empty, "empty")
    gtk_stack_add_named(c(stack), waiting, "waiting")
    gtk_widget_set_vexpand(stack, 1)
    return stack
}

/// Shows page `name` of a stack, unless it is shown already.
func showPage(_ stack: Widget, _ name: String) {
    if gtk_stack_get_visible_child_name(c(stack)).map({ String(cString: $0) }) != name { gtk_stack_set_visible_child_name(c(stack), name) }
}

/// The daemon's answer under a list, with "Unlock…" when a lock refused the change.
final class NoticeBar {
    let widget: Widget
    private let text: Widget
    private let unlock: Widget
    var unlockClicked: () -> Void = {}

    init() {
        text = label("", ["notice"])
        gtk_widget_set_hexpand(text, 1)
        gtk_label_set_selectable(c(text), 1)
        cc_accessible_description(text, "The daemon's answer")
        unlock = gtk_button_new_with_label("Unlock…")
        widget = box(false, spacing: 12, [text, unlock])
        margins(widget, 12)
        on(unlock, "clicked") { [weak self] in self?.unlockClicked() }
    }

    /// Shows `notice`; `unlock` is the accessible name of "Unlock…", `nil` to hide it.
    func render(_ notice: CornWindow.Notice?, unlock name: String?) {
        if let notice {
            setText(text, notice.text)
            if notice.isError { gtk_widget_add_css_class(text, "error") } else { gtk_widget_remove_css_class(text, "error") }
        }
        show(widget, notice != nil)
        show(unlock, name != nil)
        if let name { cc_accessible_label(unlock, name) }
    }
}

/// The widgets of one block's row.
private final class BlockRowWidgets {
    let row: Widget
    private let toggle: Widget
    private let name: Widget
    private let summary: Widget
    private let activity: Widget
    private let lock: Widget
    private let edit: Widget
    private let lockButton: Widget
    private var quiet = false

    init(id: UUID, page: BlocksPage) {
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
        edit = button("Edit…") { [unowned page] in page.edit(id) }
        gtk_widget_set_valign(edit, GTK_ALIGN_CENTER)
        lockButton = button("Unlock…") { [unowned page] in page.lockAction(id) }
        gtk_widget_set_valign(lockButton, GTK_ALIGN_CENTER)
        let content = box(false, spacing: 12, [toggle, left, right, edit, lockButton])
        margins(content, 10)
        row = gtk_list_box_row_new()
        gtk_list_box_row_set_activatable(c(row), 0)
        gtk_list_box_row_set_child(c(row), content)
        // Held while the row is out of the list (the list is refilled when the blocks change); `deinit` lets it go.
        g_object_ref_sink(c(row))
        onStateSet(toggle) { [weak self, unowned page] on in
            guard let self, !quiet else { return false }
            // The switch shows the daemon's word: it moves when the refresh after the answer says so.
            page.toggled(id, on)
            return true
        }
    }

    deinit { g_object_unref(c(row)) }

    func update(_ r: BlockRow) {
        quiet = true
        defer { quiet = false }
        setSwitch(toggle, r.enabled)
        sensitive(toggle, r.switchable)
        cc_accessible_label(toggle, "Switch \(r.name)")
        cc_accessible_description(toggle, r.switchable ? (r.enabled ? "on" : "off") : "on, locked: unlock to switch it off")
        gtk_widget_set_tooltip_text(toggle, r.switchable ? nil : "Locked: unlock the block to switch it off")
        setText(name, r.name)
        setText(summary, r.summary)
        setText(activity, r.activity)
        setText(lock, r.lock)
        cc_accessible_label(edit, "Edit \(r.name)")
        lockButtonUpdate(lockButton, r.lockAction, name: r.name)
    }
}

/// Moves a row's switch to what the daemon says, its position and its state both.
func setSwitch(_ toggle: Widget, _ on: Bool) {
    if (gtk_switch_get_active(c(toggle)) != 0) != on { gtk_switch_set_active(c(toggle), on ? 1 : 0) }
    if (gtk_switch_get_state(c(toggle)) != 0) != on { gtk_switch_set_state(c(toggle), on ? 1 : 0) }
}

/// A row's "Unlock…" or "Lock again", hidden when it offers neither.
func lockButtonUpdate(_ b: Widget, _ action: LockAction?, name: String) {
    switch action {
    case .unlock?:
        gtk_button_set_label(c(b), "Unlock…")
        cc_accessible_label(b, "Unlock \(name)")
    case .lockAgain?:
        gtk_button_set_label(c(b), "Lock again")
        cc_accessible_label(b, "Lock \(name) again")
    case nil:
        break
    }
    show(b, action != nil)
}

/// The same margin on all four sides.
func margins(_ widget: Widget, _ m: Int32) {
    for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] {
        side(widget, m)
    }
}
