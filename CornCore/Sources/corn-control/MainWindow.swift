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
    private let browserBanner: OpaquePointer
    private let sections: OpaquePointer
    private let newButton: Widget
    private let refreshLists: Widget
    private let blocks: BlocksPage
    private let filters: FiltersPage
    private let statistics: StatsPage

    private var editor: OpenEditor?
    private var closeAfterEditor = false
    /// The window's `close-request` is being emitted (Ctrl+W, the title bar's close button, the window manager).
    private var closing = false
    private var dialogOpen: Bool { editor != nil || unlock != nil || notBrowsers != nil || importing != nil || uninstalling != nil || browsers != nil }
    private var unlock: UnlockDialog?
    private var notBrowsers: NotBrowsersDialog?
    private var importing: ImportDialog?
    private var uninstalling: UninstallDialog?
    private var browsers: BrowsersDialog?
    private let switchFiles = SwitchFiles()
    /// The browsers that can't be read for want of their start switch, as of the last refresh.
    private(set) var switchOffers: [AccessibilitySwitch] = []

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
        let menu = gtk_menu_button_new()!
        gtk_menu_button_set_icon_name(c(menu), "open-menu-symbolic")
        gtk_menu_button_set_primary(c(menu), 1)
        gtk_widget_set_tooltip_text(menu, "Main Menu (F10)")
        cc_accessible_label(menu, "Main Menu")
        adw_header_bar_pack_end(c(header), menu)
        adw_header_bar_pack_end(c(header), notBrowsersButton)

        daemonBanner = c(adw_banner_new("")!)
        adw_banner_set_use_markup(daemonBanner, 0)
        agentBanner = c(adw_banner_new("")!)
        adw_banner_set_use_markup(agentBanner, 0)
        browserBanner = c(adw_banner_new("")!)
        adw_banner_set_use_markup(browserBanner, 0)
        adw_banner_set_button_label(browserBanner, "Fix…")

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

        let content = box(true, spacing: 0, [w(daemonBanner), w(agentBanner), w(browserBanner), w(sections)])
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
        on(browserBanner, "button-clicked") { [unowned self] in openBrowsers() }
        let items = g_menu_new()!
        for (title, name, open) in [("_Import Configuration…", "import", { [unowned self] in openImport() }),
                                    ("_Browsers…", "browsers", { [unowned self] in openBrowsers() }),
                                    ("_Uninstall…", "uninstall", { [unowned self] in openUninstall() })] as [(String, String, () -> Void)] {
            let action = g_simple_action_new(name, nil)!
            onPointer(action, "activate") { _ in open() }
            g_action_map_add_action(c(window), c(action))
            g_object_unref(c(action))
            g_menu_append(items, title, "win.\(name)")
        }
        gtk_menu_button_set_menu_model(c(menu), c(items))
        g_object_unref(c(items))
        onPointer(sections, "notify::visible-child-name") { [unowned self] _ in sectionChanged() }
        for section in WindowSection.allCases {
            shortcut(section.shortcut) { [unowned self] in if !dialogOpen { showSection(section) } }
        }
        shortcut("<Control>n") { [unowned self] in if !dialogOpen { newInSection() } }
        shortcut("<Control>w") { [unowned self] in gtk_window_close(c(window)) }
        shortcut("<Control>r") { [unowned self] in refresh() }
        onBool(window, "close-request") { [unowned self] in
            // libadwaita answers first while a dialog is open (an editor then asks through `close-attempt`, see
            // `afterDiscard`); this is the fallback should the window's handler run with an editor still open.
            if let editor, editor.hasChanges {
                editor.confirmDiscard(then: afterDiscard)
                return true
            }
            // Closing the window ends the process; nothing polls once it is gone.
            plan.windowOpen = false
            if timer != 0 { g_source_remove(timer); timer = 0 }
            statistics.stop()
            return false
        }
        watchClosing()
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

    private func shortcut(_ trigger: String, on target: Widget? = nil, _ f: @escaping () -> Void) {
        let controller = gtk_shortcut_controller_new()!
        if target == nil {
            gtk_shortcut_controller_set_scope(c(controller), GTK_SHORTCUT_SCOPE_GLOBAL)
        } else {
            // On a dialog: taken before its text fields see the key.
            gtk_shortcut_controller_set_scope(c(controller), GTK_SHORTCUT_SCOPE_LOCAL)
            gtk_event_controller_set_propagation_phase(c(controller), GTK_PHASE_CAPTURE)
        }
        let data = Unmanaged.passRetained(ShortcutBox(f)).toOpaque()
        let action = gtk_callback_action_new({ _, _, data in
            Unmanaged<ShortcutBox>.fromOpaque(data!).takeUnretainedValue().f()
            return 1
        }, data, { data in Unmanaged<ShortcutBox>.fromOpaque(data!).release() })
        gtk_shortcut_controller_add_shortcut(c(controller), gtk_shortcut_new(gtk_shortcut_trigger_parse_string(trigger), action))
        gtk_widget_add_controller(target ?? window, c(controller))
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

    func render() {
        let daemon = state.daemonLine
        adw_banner_set_title(daemonBanner, daemon ?? "")
        adw_banner_set_revealed(daemonBanner, daemon == nil ? 0 : 1)
        let agent = state.agentLine
        adw_banner_set_title(agentBanner, agent ?? "")
        adw_banner_set_revealed(agentBanner, agent == nil ? 0 : 1)
        switchOffers = state.reach == .answering
            ? AccessibilitySwitch.offers(state.status?.agentBrowsers ?? [], folder: switchFiles.folder,
                                         executable: SwitchFiles.executable, read: switchFiles.read) : []
        let browserLine = AccessibilitySwitch.line(switchOffers)
        if let browserLine { adw_banner_set_title(browserBanner, browserLine) }
        adw_banner_set_revealed(browserBanner, browserLine == nil ? 0 : 1)
        blocks.render(state, now: now)
        filters.render(state, now: now)
        editor?.render()
        unlock?.render()
        notBrowsers?.render()
        importing?.render()
        uninstalling?.render()
        browsers?.render()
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
        closesWindow(dialog.widget)
        dialog.present(over: window) { [unowned self] in editorClosed() }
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
        closesWindow(dialog.widget)
        dialog.present(over: window) { [unowned self] in editorClosed() }
    }

    /// What an editor's Discard does past closing itself: when the window's close asked (libadwaita turns a window
    /// close into the open dialog's `close-attempt`), the window closes once the editor has gone, at the next turn
    /// of the main loop, since libadwaita keeps a window open while a dialog in it is still closing.
    var afterDiscard: (() -> Void)? {
        closing ? { [weak self] in self?.closeAfterEditor = true } : nil
    }

    /// Notes each emission of the window's `close-request` before any handler runs: libadwaita's handler, connected
    /// before ours, stops the emission while a dialog is open, so ours never sees it.
    private func watchClosing() {
        let hook: GSignalEmissionHook = { _, count, values, data in
            guard count > 0, let values, let data else { return 1 }
            let me = Unmanaged<MainWindow>.fromOpaque(data).takeUnretainedValue()
            if g_value_get_object(values) == UnsafeMutableRawPointer(me.window) {
                me.closing = true
                onMain { me.closing = false }
            }
            return 1
        }
        // The window lives as long as the process.
        g_signal_add_emission_hook(g_signal_lookup("close-request", gtk_window_get_type()), 0, hook,
                                   Unmanaged.passUnretained(self).toOpaque(), nil)
    }

    private func editorClosed() {
        editor = nil
        // At the next turn of the main loop: `closed` comes while the dialog still sits in the window.
        if closeAfterEditor { onMain { [weak self] in if let self { gtk_window_close(c(window)) } } }
    }

    /// Ctrl+W in an editor closes the window as it does elsewhere (asking about the editor's changes first): a
    /// dialog takes the keys before the window's own shortcuts see them.
    private func closesWindow(_ dialog: Widget) {
        shortcut("<Control>w", on: dialog) { [unowned self] in gtk_window_close(c(window)) }
    }

    /// Opens the unlock dialog for a block or filter (over the editor when one is open).
    func openUnlock(_ target: LockTarget) {
        guard unlock == nil else { return }
        let dialog = UnlockDialog(target: target, window: self)
        unlock = dialog
        dialog.present(over: editor?.widget ?? window) { [unowned self] in unlock = nil }
    }

    func openNotBrowsers() {
        guard !dialogOpen else { return }
        let dialog = NotBrowsersDialog(window: self)
        notBrowsers = dialog
        dialog.present(over: window) { [unowned self] in notBrowsers = nil }
    }

    private func openImport() {
        guard !dialogOpen else { return }
        let dialog = ImportDialog(window: self)
        importing = dialog
        dialog.present(over: window) { [unowned self] in importing = nil }
    }

    private func openUninstall() {
        guard !dialogOpen else { return }
        let dialog = UninstallDialog(window: self)
        uninstalling = dialog
        dialog.present(over: window) { [unowned self] in uninstalling = nil }
    }

    private func openBrowsers() {
        guard !dialogOpen else { return }
        let dialog = BrowsersDialog(window: self, files: switchFiles)
        browsers = dialog
        dialog.present(over: window) { [unowned self] in browsers = nil }
    }
}

private final class ShortcutBox {
    let f: () -> Void
    init(_ f: @escaping () -> Void) { self.f = f }
}
