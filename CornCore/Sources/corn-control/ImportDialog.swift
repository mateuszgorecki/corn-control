import CGtk
import CornCore
import CornWindow
import Foundation

/// Imports a configuration file: choose it, read what it would change here, confirm. Afterwards it lists the app rules
/// and not-a-browser entries of another system, each with "Choose App…". Draws `ImportSession`; the daemon decides and
/// its refusal is shown as it worded it.
final class ImportDialog {
    let widget: Widget
    private unowned let window: MainWindow
    private var session = ImportSession()

    private let choose: Widget
    private let file: Widget
    private let text: Widget
    private let answer: Widget
    private let listTitle: Widget
    private let list: Widget
    private let confirm: Widget
    private let explanation: Widget
    private let close: Widget
    private var shownRows: [ImportSession.Row]?

    init(window: MainWindow) {
        self.window = window
        widget = w(adw_dialog_new()!)
        adw_dialog_set_title(c(widget), "Import Configuration")
        adw_dialog_set_content_width(c(widget), 600)
        adw_dialog_set_content_height(c(widget), 560)
        cc_accessible_label(widget, "Import Configuration")

        explanation = label(ImportSession.explanation, ["dim-label"])
        choose = gtk_button_new_with_mnemonic("Choose _File…")!
        cc_accessible_label(choose, "Choose File")
        file = label("", ["heading"])
        gtk_widget_set_hexpand(file, 1)
        text = box(true, spacing: 6)
        answer = label("", ["error"])
        cc_accessible_description(answer, "corn-controld's answer")
        listTitle = label("These do nothing on this computer yet. Choose the app each stands for; the original stays for the other system.")
        list = gtk_list_box_new()!
        gtk_list_box_set_selection_mode(c(list), GTK_SELECTION_NONE)
        gtk_widget_add_css_class(list, "boxed-list")
        cc_accessible_label(list, "Apps to choose")
        confirm = gtk_button_new_with_mnemonic("_Import")!
        gtk_widget_add_css_class(confirm, "suggested-action")
        cc_accessible_label(confirm, "Import")
        close = gtk_button_new_with_mnemonic("_Close")!
        cc_accessible_label(close, "Close")
        let spacer = box(false)
        gtk_widget_set_hexpand(spacer, 1)

        let content = box(true, spacing: 12, [explanation, box(false, spacing: 12, [choose, file]), text, answer, listTitle, list])
        margins(content, 18)
        let scroll = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_child(c(scroll), content)
        gtk_scrolled_window_set_policy(c(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_widget_set_vexpand(scroll, 1)
        let footer = box(false, spacing: 8, [spacer, close, confirm])
        margins(footer, 12)
        let toolbar = adw_toolbar_view_new()!
        adw_toolbar_view_add_top_bar(c(toolbar), adw_header_bar_new())
        adw_toolbar_view_set_content(c(toolbar), box(true, spacing: 0, [scroll, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, footer]))
        adw_dialog_set_child(c(widget), toolbar)

        on(close, "clicked") { [weak self] in if let self { adw_dialog_close(c(widget)) } }
        on(choose, "clicked") { [weak self] in self?.chooseFile() }
        on(confirm, "clicked") { [weak self] in self?.start() }
    }

    func present(over parent: Widget, closed: @escaping () -> Void) {
        on(widget, "closed", closed)
        render()
        adw_dialog_present(c(widget), parent)
    }

    func render() {
        let done = session.imported != nil
        show(explanation, session.file == nil)
        show(choose, !done)
        show(file, !done && session.file != nil)
        setText(file, session.file ?? "")
        sensitive(choose, !session.busy)
        removeChildren(text)
        for line in [session.problem].compactMap({ $0 }) { append(text, label(line, ["error"])) }
        for line in session.summary(window.state) + session.result { append(text, label(line)) }
        setText(answer, session.answer?.text ?? "")
        show(answer, session.answer != nil)
        show(confirm, !done)
        sensitive(confirm, session.canImport)

        let rows = session.rows
        if rows != shownRows {
            shownRows = rows
            while let child = gtk_widget_get_first_child(list) { gtk_list_box_remove(c(list), child) }
            for r in rows {
                let line = adw_action_row_new()!
                adw_preferences_row_set_use_markup(c(line), 0)
                adw_preferences_row_set_title(c(line), r.title)
                adw_action_row_set_subtitle(c(line), r.subtitle)
                let pick = button("Choose App…", name: r.buttonName) { [weak self] in self?.chooseApp(r.choice) }
                gtk_widget_set_valign(pick, GTK_ALIGN_CENTER)
                adw_action_row_add_suffix(c(line), pick)
                gtk_list_box_append(c(list), line)
            }
        }
        show(listTitle, !rows.isEmpty)
        show(list, !rows.isEmpty)
        sensitive(list, !session.busy)
    }

    private func chooseFile() {
        let dialog = gtk_file_dialog_new()!
        gtk_file_dialog_set_title(dialog, "Choose a configuration file")
        gtk_file_dialog_set_modal(dialog, 1)
        let parent: UnsafeMutablePointer<GtkWindow>? = gtk_widget_get_root(widget).map { c($0) }
        let (callback, data) = asyncReady { [weak self] source, result in
            guard let self, let source else { return }
            var error: UnsafeMutablePointer<GError>?
            let chosen = gtk_file_dialog_open_finish(c(source), result, &error)
            if let error { g_error_free(error) }
            guard let chosen else { return }
            defer { g_object_unref(c(chosen)) }
            guard let cPath = g_file_get_path(chosen) else { return }
            let path = String(cString: cPath)
            g_free(cPath)
            session.choose(path: path, Result { () throws(ConfigurationFile.Problem) in try ConfigurationFile.read(path) })
            check()
        }
        gtk_file_dialog_open(dialog, parent, nil, callback, data)
        g_object_unref(c(dialog))
    }

    /// The daemon's word on the chosen file, before "Import" is on.
    private func check() {
        let request = session.check()
        render()
        guard let request else { return }
        window.query(request) { [weak self] outcome in
            guard let self else { return }
            session.checkAnswered(outcome)
            render()
        }
    }

    private func start() {
        guard let request = session.start(window.state) else { return }
        render()
        window.send(request) { [weak self] outcome in
            guard let self else { return }
            session.importAnswered(outcome)
            render()
            keepFocus()
        }
    }

    /// A button or row that went took the focus with it; it stays in the dialog (Escape and Tab keep working).
    private func keepFocus() {
        if cc_focus_within(widget, widget) == 0 { gtk_widget_grab_focus(close) }
    }

    private func chooseApp(_ choice: ImportSession.Choice) {
        AppChooser.present(over: widget, title: "Choose App") { [weak self] app in
            guard let self else { return }
            let request = session.choose(app, for: choice, window.state)
            render()
            guard let request else { return }
            window.send(request) { [weak self] outcome in
                guard let self else { return }
                session.chosenAnswered(outcome, app: app, for: choice)
                render()
                keepFocus()
            }
        }
    }
}
