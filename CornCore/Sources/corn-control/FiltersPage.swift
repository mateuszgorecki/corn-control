import CGtk
import CornCore
import CornWindow
import Foundation

/// The Filters section: each filter with its switch, summary, state, lock, list downloads and a waiting loosening
/// change, and the daemon's answer to the last change made here.
final class FiltersPage {
    let widget: Widget
    unowned var window: MainWindow!
    private let stack: Widget
    private let list: Widget
    private var rows: [UUID: FilterRowWidgets] = [:]
    private var order: [UUID] = []
    private let notice: NoticeBar

    init() {
        list = gtk_list_box_new()
        gtk_list_box_set_selection_mode(c(list), GTK_SELECTION_NONE)
        gtk_widget_add_css_class(list, "boxed-list")
        cc_accessible_label(list, "Filters")
        let empty = adw_status_page_new()!
        adw_status_page_set_title(c(empty), "No filters")
        adw_status_page_set_description(c(empty), "Add a filter to block lists of domains.")
        adw_status_page_set_icon_name(c(empty), "view-list-symbolic")
        stack = listStack(list, empty: empty)
        notice = NoticeBar()
        widget = box(true, spacing: 0, [stack, notice.widget])
        notice.unlockClicked = { [unowned self] in if let target = window.state.filterUnlockOffer { window.openUnlock(target) } }
    }

    func render(_ state: WindowState, now: Date) {
        let page = state.filtersEmpty ? "empty" : state.configuration.filters.isEmpty && state.reach != .answering ? "waiting" : "list"
        showPage(stack, page)
        renderRows(state, now: now)
        let offer = state.filterUnlockOffer
        notice.render(state.filterNotice, unlock: offer.map { "Unlock \(state.subject($0)?.name ?? "the filter")" })
    }

    func renderRows(_ state: WindowState, now: Date) {
        let rowsNow = state.filterRows(now: now)
        let ids = rowsNow.map(\.id)
        if ids != order {
            var keep: [UUID: FilterRowWidgets] = [:]
            while let child = gtk_widget_get_first_child(list) { gtk_list_box_remove(c(list), child) }
            for row in rowsNow {
                let widgets = rows[row.id] ?? FilterRowWidgets(id: row.id, page: self)
                keep[row.id] = widgets
                gtk_list_box_append(c(list), widgets.row)
            }
            rows = keep
            order = ids
        }
        for row in rowsNow { rows[row.id]?.update(row) }
    }

    fileprivate func toggled(_ id: UUID, _ on: Bool) {
        guard let row = window.state.filterRows(now: window.now).first(where: { $0.id == id }) else { return }
        window.change(row.switchRequest(on), target: .filter(id))
    }

    fileprivate func lockAction(_ id: UUID) {
        guard let row = window.state.filterRows(now: window.now).first(where: { $0.id == id }), let action = row.lockAction else { return }
        switch action {
        case .unlock: window.openUnlock(.filter(id))
        case .lockAgain: window.change(row.lockAgainRequest, target: .filter(id))
        }
    }

    fileprivate func edit(_ id: UUID) { window.openFilterEditor(id) }
}

/// The widgets of one filter's row.
private final class FilterRowWidgets {
    let row: Widget
    private let toggle: Widget
    private let name: Widget
    private let summary: Widget
    private let why: Widget
    private let waiting: Widget
    private let lists: Widget
    private var listLabels: [Widget] = []
    private let onOff: Widget
    private let lock: Widget
    private let edit: Widget
    private let lockButton: Widget
    private var quiet = false

    init(id: UUID, page: FiltersPage) {
        toggle = gtk_switch_new()
        gtk_widget_set_valign(toggle, GTK_ALIGN_CENTER)
        name = label("", ["heading"])
        summary = label("", ["dim-label", "caption"])
        why = label("", ["dim-label", "caption"])
        waiting = label("", ["warning", "caption"])
        cc_accessible_description(waiting, "Waiting change")
        lists = box(true, spacing: 1)
        let left = box(true, spacing: 2, [name, summary, why, waiting, lists])
        gtk_widget_set_hexpand(left, 1)
        gtk_widget_set_valign(left, GTK_ALIGN_CENTER)
        onOff = label("", [], xalign: 1)
        cc_accessible_description(onOff, "State")
        lock = label("", ["dim-label", "caption"], xalign: 1)
        cc_accessible_description(lock, "Lock")
        let right = box(true, spacing: 2, [onOff, lock])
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
        g_object_ref_sink(c(row))
        onStateSet(toggle) { [weak self, unowned page] on in
            guard let self, !quiet else { return false }
            page.toggled(id, on)
            return true
        }
    }

    deinit { g_object_unref(c(row)) }

    func update(_ r: FilterRow) {
        quiet = true
        defer { quiet = false }
        setSwitch(toggle, r.enabled)
        sensitive(toggle, r.switchable)
        cc_accessible_label(toggle, "Switch \(r.name)")
        let locked = r.alwaysLocked != nil ? "on, always locked" : "on, locked: unlock to switch it off"
        cc_accessible_description(toggle, r.switchable ? r.state : locked)
        gtk_widget_set_tooltip_text(toggle, r.switchable ? nil : r.alwaysLocked != nil ? "Always locked" : "Locked: unlock the filter to switch it off")
        setText(name, r.name)
        setText(summary, r.summary)
        setText(why, r.alwaysLocked ?? "")
        show(why, r.alwaysLocked != nil)
        setText(waiting, r.waiting ?? "")
        show(waiting, r.waiting != nil)
        if listLabels.count != r.lists.count {
            removeChildren(lists)
            listLabels = r.lists.map { _ in
                let l = label("", ["caption"], wrap: false)
                gtk_label_set_ellipsize(c(l), PANGO_ELLIPSIZE_MIDDLE)
                append(lists, l)
                return l
            }
        }
        for (l, line) in zip(listLabels, r.lists) {
            setText(l, "\(line.label): \(line.text)")
            gtk_widget_set_tooltip_text(l, line.url)
            if line.failed {
                gtk_widget_remove_css_class(l, "dim-label")
                gtk_widget_add_css_class(l, "warning")
            } else {
                gtk_widget_remove_css_class(l, "warning")
                gtk_widget_add_css_class(l, "dim-label")
            }
        }
        setText(onOff, r.state)
        setText(lock, r.lock)
        cc_accessible_label(edit, "Edit \(r.name)")
        lockButtonUpdate(lockButton, r.lockAction, name: r.name)
    }
}
