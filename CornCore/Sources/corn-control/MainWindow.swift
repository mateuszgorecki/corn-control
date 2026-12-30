import CGtk
import CornCore
import CornWindow
import Foundation

/// An open editor of a block or a filter, as the window sees it: whether closing it throws work away, and how to ask.
protocol OpenEditor: AnyObject {
    var widget: Widget { get }
    func render()
    /// Closing would throw a changed draft (or typed text) away.
    var hasChanges: Bool { get }
    /// Asks as Cancel does; `discarded` runs once the user threw the changes away and the editor closed.
    func confirmDiscard(then discarded: (() -> Void)?)
}

/// The main window: Blocks, Filters and Statistics, switched in the header as on macOS (Ctrl+1, Ctrl+2, Ctrl+3).
/// It draws `WindowState`, sends what the user does to the daemon through `DaemonLink`, and opens the editors, the
/// unlock dialog and the not-a-browser list. It decides nothing itself.
final class MainWindow {
    let window: Widget
    private let link: DaemonLink
    private(set) var state = WindowState()
    private var plan = RefreshPlan()
    private var timer: UInt32 = 0

    private let daemonBanner: OpaquePointer
    private let agentBanner: OpaquePointer
    private let sections: OpaquePointer
    private let newButton: Widget
    private let refreshLists: Widget
    private let blocks: BlocksPage
    private let filters: FiltersPage
    private let statistics: StatsPage

    private var editor: OpenEditor?
    private var unlock: UnlockDialog?
    private var notBrowsers: NotBrowsersDialog?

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
        refreshLists = gtk_button_new_with_mnemonic("_Refresh Lists")
        cc_accessible_label(refreshLists, "Refresh Lists")
        gtk_widget_set_tooltip_text(refreshLists, "Fetch the lists of every filter that is on now")
        adw_header_bar_pack_start(c(header), refreshLists)
        let notBrowsersButton = gtk_button_new_with_mnemonic("N_ot Browsers…")!
        cc_accessible_label(notBrowsersButton, "Not Browsers")
        gtk_widget_set_tooltip_text(notBrowsersButton, "Apps that are never treated as browsers")
        adw_header_bar_pack_end(c(header), notBrowsersButton)

        daemonBanner = c(adw_banner_new("")!)
        adw_banner_set_use_markup(daemonBanner, 0)
        agentBanner = c(adw_banner_new("")!)
        adw_banner_set_use_markup(agentBanner, 0)

        sections = c(adw_view_stack_new()!)
        let switcher = adw_view_switcher_new()!
        adw_view_switcher_set_stack(c(switcher), c(sections))
        adw_view_switcher_set_policy(c(switcher), ADW_VIEW_SWITCHER_POLICY_WIDE)
        cc_accessible_label(switcher, "Show")
        adw_header_bar_set_title_widget(c(header), switcher)

        blocks = BlocksPage()
        filters = FiltersPage()
        statistics = StatsPage()
        let icons = [WindowSection.blocks: "action-unavailable-symbolic", .filters: "view-list-symbolic", .statistics: "power-profile-balanced-symbolic"]
        for (section, page) in [(WindowSection.blocks, blocks.widget), (.filters, filters.widget), (.statistics, statistics.widget)] {
            let p = adw_view_stack_add_titled(c(sections), page, section.page, section.rawValue)
            adw_view_stack_page_set_icon_name(p, icons[section])
            adw_view_stack_page_set_use_underline(p, 0)
        }
        gtk_widget_set_vexpand(w(sections), 1)

        let content = box(true, spacing: 0, [w(daemonBanner), w(agentBanner), w(sections)])
        let toolbar = adw_toolbar_view_new()!
        adw_toolbar_view_add_top_bar(c(toolbar), header)
        adw_toolbar_view_set_content(c(toolbar), content)
        adw_application_window_set_content(c(window), toolbar)

        blocks.window = self
        filters.window = self
        statistics.window = self
        on(newButton, "clicked") { [unowned self] in newInSection() }
        on(refreshLists, "clicked") { [unowned self] in refreshFilterLists() }
        on(notBrowsersButton, "clicked") { [unowned self] in openNotBrowsers() }
        onPointer(sections, "notify::visible-child-name") { [unowned self] _ in sectionChanged() }
        for section in WindowSection.allCases {
            shortcut(section.shortcut) { [unowned self] in showSection(section) }
        }
        shortcut("<Control>n") { [unowned self] in newInSection() }
        shortcut("<Control>w") { [unowned self] in gtk_window_close(c(window)) }
        shortcut("<Control>r") { [unowned self] in refresh() }
        onBool(window, "close-request") { [unowned self] in
            // An editor with unsaved changes asks first, as its Cancel does; the window closes once they are thrown away.
            if let editor, editor.hasChanges {
                editor.confirmDiscard { [weak self] in if let self { gtk_window_close(c(window)) } }
                return true
            }
            // Closing the window ends the process; nothing polls once it is gone.
            plan.windowOpen = false
            if timer != 0 { g_source_remove(timer); timer = 0 }
            statistics.stop()
            return false
        }
        sectionChanged()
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
        sectionChanged()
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

    // MARK: Sections

    var section: WindowSection {
        let name = adw_view_stack_get_visible_child_name(sections).map { String(cString: $0) } ?? ""
        return WindowSection.allCases.first { $0.page == name } ?? .blocks
    }

    func showSection(_ section: WindowSection) {
        guard self.section != section else { return }
        adw_view_stack_set_visible_child_name(sections, section.page)
    }

    /// The header follows the section shown; statistics are asked for only while they are shown.
    private func sectionChanged() {
        let section = self.section
        if let title = section.newTitle {
            gtk_button_set_label(c(newButton), "_" + title)
            cc_accessible_label(newButton, title)
            gtk_widget_set_tooltip_text(newButton, "\(title) (Ctrl+N)")
        }
        show(newButton, section.newTitle != nil)
        show(refreshLists, section == .filters)
        if section == .statistics && plan.windowOpen { statistics.start() } else { statistics.stop() }
    }

    private func newInSection() {
        switch section {
        case .blocks: openEditor(nil)
        case .filters: openFilterEditor(nil)
        case .statistics: break
        }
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

    /// Sends a change from a list and shows the daemon's answer under that list.
    func change(_ request: DaemonRequest, target: LockTarget) {
        link.send(request) { [unowned self] outcome in
            state.answered(outcome, target: target)
            render()
            refresh()
        }
    }

    private func refreshFilterLists() {
        sensitive(refreshLists, false)
        link.send(.refreshFilters) { [unowned self] outcome in
            sensitive(refreshLists, true)
            state.listsRefreshed(outcome)
            render()
            refresh()
        }
    }

    /// Sends a request for a dialog; its answer comes to `then`, then the window refreshes.
    func send(_ request: DaemonRequest, then: @escaping (Outcome) -> Void) {
        link.send(request) { [unowned self] outcome in
            if case .unreachable = outcome { state.answered(outcome, target: nil) }
            then(outcome)
            refresh()
        }
    }

    /// Asks the daemon something that changes nothing (statistics); no refresh follows.
    func query(_ request: DaemonRequest, then: @escaping (Outcome) -> Void) {
        link.send(request) { outcome in then(outcome) }
    }

    var now: Date { state.now(monotonic: DaemonTimeAnchor.monotonicNow(), fallback: Date()) }

    // MARK: Drawing

    /// Once a second: countdowns move without a new status.
    private func tick() {
        blocks.renderRows(state, now: now)
        filters.renderRows(state, now: now)
        unlock?.render()
    }

    private func render() {
        let daemon = state.daemonLine
        adw_banner_set_title(daemonBanner, daemon ?? "")
        adw_banner_set_revealed(daemonBanner, daemon == nil ? 0 : 1)
        let agent = state.agentLine
        adw_banner_set_title(agentBanner, agent ?? "")
        adw_banner_set_revealed(agentBanner, agent == nil ? 0 : 1)
        blocks.render(state, now: now)
        filters.render(state, now: now)
        editor?.render()
        unlock?.render()
        notBrowsers?.render()
    }

    // MARK: Dialogs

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

    /// Opens the editor for filter `id`, or for a new filter.
    func openFilterEditor(_ id: UUID?) {
        guard editor == nil else { return }
        let session: FilterEditorSession
        if let id {
            guard let filter = state.filter(id) else { return }
            session = FilterEditorSession(editing: filter)
        } else {
            session = FilterEditorSession()
        }
        let dialog = FilterEditorDialog(session: session, window: self)
        editor = dialog
        dialog.present(over: window) { [unowned self] in editor = nil }
    }

    /// Opens the unlock dialog for a block or filter (over the editor when one is open).
    func openUnlock(_ target: LockTarget) {
        guard unlock == nil else { return }
        let dialog = UnlockDialog(target: target, window: self)
        unlock = dialog
        dialog.present(over: editor?.widget ?? window) { [unowned self] in unlock = nil }
    }

    func openNotBrowsers() {
        guard notBrowsers == nil else { return }
        let dialog = NotBrowsersDialog(window: self)
        notBrowsers = dialog
        dialog.present(over: window) { [unowned self] in notBrowsers = nil }
    }
}

private final class ShortcutBox {
    let f: () -> Void
    init(_ f: @escaping () -> Void) { self.f = f }
}
