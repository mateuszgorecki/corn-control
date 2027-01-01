import CGtk
import CornCore
import CornWindow
import Foundation

/// The not-a-browser list: the entries corn-controld holds, each with Remove, and adding one typed or chosen from the
/// installed apps as in the block editor. The daemon decides (adding is refused while a block is locked) and its
/// answer is shown under the list.
final class NotBrowsersDialog {
    let widget: Widget
    private unowned let window: MainWindow
    private var session = NotBrowsersSession()
    private let apps = DesktopApps.installed()
    private var shownEntries: [String]?

    private let list: Widget
    private let empty: Widget
    private let field: Widget
    private let add: Widget
    private let choose: Widget
    private let answer: Widget

    init(window: MainWindow) {
        self.window = window
        widget = w(adw_dialog_new()!)
        adw_dialog_set_title(c(widget), "Not Browsers")
        adw_dialog_set_content_width(c(widget), 560)
        adw_dialog_set_content_height(c(widget), 560)
        cc_accessible_label(widget, "Not Browsers")

        let explanation = label(NotBrowsersSession.explanation, ["dim-label"])
        list = gtk_list_box_new()!
        gtk_list_box_set_selection_mode(c(list), GTK_SELECTION_NONE)
        gtk_widget_add_css_class(list, "boxed-list")
        cc_accessible_label(list, "Not browsers")
        empty = label("No apps are on the list.", ["dim-label"])

        field = gtk_entry_new()!
        gtk_entry_set_placeholder_text(c(field), NotBrowsersSession.fieldHint)
        cc_accessible_label(field, "App to add")
        gtk_widget_set_hexpand(field, 1)
        add = gtk_button_new_with_mnemonic("_Add")!
        cc_accessible_label(add, "Add typed app")
        choose = gtk_button_new_with_mnemonic("_Choose App…")!
        cc_accessible_label(choose, "Choose an installed app")
        answer = label("")
        cc_accessible_description(answer, "corn-controld's answer")

        let content = box(true, spacing: 12, [explanation, list, empty, box(false, spacing: 8, [field, add, choose]), answer])
        margins(content, 18)
        let scroll = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_child(c(scroll), content)
        gtk_scrolled_window_set_policy(c(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_widget_set_vexpand(scroll, 1)
        let toolbar = adw_toolbar_view_new()!
        adw_toolbar_view_add_top_bar(c(toolbar), adw_header_bar_new())
        adw_toolbar_view_set_content(c(toolbar), scroll)
        adw_dialog_set_child(c(widget), toolbar)
        adw_dialog_set_focus(c(widget), field)

        on(field, "changed") { [weak self] in
            guard let self else { return }
            session.typed = entryText(field)
            sync()
        }
        on(field, "activate") { [weak self] in self?.addTyped() }
        on(add, "clicked") { [weak self] in self?.addTyped() }
        on(choose, "clicked") { [weak self] in self?.chooseApp() }
    }

    private func chooseApp() {
        let offered = NotBrowsersSession.offered(apps, listed: NotBrowsersSession.entries(window.state))
        AppChooser.present(over: widget, title: "Choose App", apps: offered) { [weak self] app in
            self?.send(.addNotBrowser(NotBrowsersSession.entry(for: app)), typed: false)
        }
    }

    func present(over parent: Widget, closed: @escaping () -> Void) {
        on(widget, "closed", closed)
        render()
        adw_dialog_present(c(widget), parent)
    }

    func render() {
        let entries = NotBrowsersSession.entries(window.state)
        if entries != shownEntries {
            shownEntries = entries
            while let child = gtk_widget_get_first_child(list) { gtk_list_box_remove(c(list), child) }
            for entry in entries {
                let row = adw_action_row_new()!
                adw_preferences_row_set_use_markup(c(row), 0)
                adw_preferences_row_set_title(c(row), entry)
                adw_action_row_set_title_lines(c(row), 2)
                if let line = NotBrowsersSession.line(entry, apps: apps) { adw_action_row_set_subtitle(c(row), line.text) }
                // The chosen app is added beside the entry, which stays for the other system.
                if NotBrowsersSession.line(entry, apps: apps)?.needsApp == true {
                    let pick = button("Choose App…", name: "Choose the app for \(entry)") { [weak self] in self?.chooseApp() }
                    gtk_widget_set_valign(pick, GTK_ALIGN_CENTER)
                    adw_action_row_add_suffix(c(row), pick)
                }
                let remove = button("Remove", name: "Remove \(entry)") { [weak self] in
                    self?.send(NotBrowsersSession.removeRequest(entry), typed: false)
                }
                gtk_widget_set_valign(remove, GTK_ALIGN_CENTER)
                adw_action_row_add_suffix(c(row), remove)
                gtk_list_box_append(c(list), row)
            }
        }
        show(list, !entries.isEmpty)
        show(empty, entries.isEmpty)
        sync()
    }

    private func sync() {
        sensitive(list, !session.busy)
        sensitive(field, !session.busy)
        sensitive(choose, !session.busy)
        sensitive(add, session.addRequest != nil)
        setEntryText(field, session.typed)
        let notice = session.answer
        setText(answer, notice?.text ?? "")
        if notice?.isError == true { gtk_widget_add_css_class(answer, "error") } else { gtk_widget_remove_css_class(answer, "error") }
        show(answer, notice != nil)
    }

    private func addTyped() {
        guard let request = session.addRequest else { return }
        send(request, typed: true)
    }

    private func send(_ request: DaemonRequest, typed: Bool) {
        guard !session.busy else { return }
        session.busy = true
        sync()
        window.send(request) { [weak self] outcome in
            guard let self else { return }
            session.answered(outcome, typedEntry: typed)
            render()
            // After an "Add" the field takes the next entry; a removed row took the focus with it, so it comes back
            // to the field (Escape and Tab keep working in the dialog).
            if typed || cc_focus_within(widget, widget) == 0 { gtk_widget_grab_focus(field) }
        }
    }
}
