import CGtk
import CornCore
import CornWindow
import Foundation

/// Uninstalling through the daemon, as the macOS app's sheet: it refuses while a block is active, or a filter is on,
/// under a closed lock (the reason is shown and the button stays off), otherwise takes everything down, Protection after
/// its cooldown. Then the package can be removed. Draws `UninstallSession`.
final class UninstallDialog {
    let widget: Widget
    private unowned let window: MainWindow
    private var session = UninstallSession()

    private let text: Widget
    private let refusal: Widget
    private let command: Widget
    private let uninstall: Widget
    private let cancel: Widget
    private let setUp: Widget
    private let answer: Widget
    private let close: Widget
    private var presented = false

    init(window: MainWindow) {
        self.window = window
        widget = w(adw_dialog_new()!)
        adw_dialog_set_title(c(widget), "Uninstall corn-control")
        adw_dialog_set_content_width(c(widget), 520)
        cc_accessible_label(widget, "Uninstall corn-control")

        text = label("")
        refusal = label("", ["error"])
        cc_accessible_description(refusal, "Why not now")
        let line = label(UninstallSession.removeCommand, ["monospace"])
        gtk_label_set_selectable(c(line), 1)
        gtk_widget_set_hexpand(line, 1)
        command = box(false, spacing: 12, [line, copyButton(UninstallSession.removeCommand, name: "Copy the command")])
        uninstall = gtk_button_new_with_mnemonic("_Uninstall")!
        gtk_widget_add_css_class(uninstall, "destructive-action")
        cc_accessible_label(uninstall, "Uninstall")
        cancel = gtk_button_new_with_mnemonic("Ca_ncel Uninstalling")!
        cc_accessible_label(cancel, "Cancel Uninstalling")
        setUp = gtk_button_new_with_mnemonic("_Set Up Again")!
        cc_accessible_label(setUp, "Set Up Again")
        answer = label("")
        cc_accessible_description(answer, "corn-controld's answer")
        close = gtk_button_new_with_mnemonic("_Close")!
        cc_accessible_label(close, "Close")
        let spacer = box(false)
        gtk_widget_set_hexpand(spacer, 1)

        let content = box(true, spacing: 12, [text, refusal, command, answer, box(false, spacing: 8, [uninstall, cancel, setUp, spacer, close])])
        margins(content, 18)
        let toolbar = adw_toolbar_view_new()!
        adw_toolbar_view_add_top_bar(c(toolbar), adw_header_bar_new())
        adw_toolbar_view_set_content(c(toolbar), content)
        adw_dialog_set_child(c(widget), toolbar)

        on(close, "clicked") { [weak self] in if let self { adw_dialog_close(c(widget)) } }
        on(uninstall, "clicked") { [weak self] in self?.send(.requestUninstall) }
        on(cancel, "clicked") { [weak self] in self?.send(.cancelUninstall) }
        on(setUp, "clicked") { [weak self] in self?.send(.cancelUninstall) }
    }

    func present(over parent: Widget, closed: @escaping () -> Void) {
        on(widget, "closed", closed)
        render()
        adw_dialog_present(c(widget), parent)
        presented = true
    }

    func render() {
        let screen = session.screen(window.state, now: window.now)
        setText(text, screen.text)
        setText(refusal, screen.refusal ?? "")
        show(refusal, screen.refusal != nil)
        show(command, screen.done)
        show(uninstall, screen.offersUninstall)
        sensitive(uninstall, screen.refusal == nil && !session.busy)
        show(cancel, screen.offersCancel)
        sensitive(cancel, !session.busy)
        show(setUp, screen.done)
        sensitive(setUp, !session.busy)
        let notice = session.notice(on: screen)
        setText(answer, notice?.text ?? "")
        if notice?.isError == true { gtk_widget_add_css_class(answer, "error") } else { gtk_widget_remove_css_class(answer, "error") }
        show(answer, notice != nil)
        // A button that goes takes the focus with it; it stays in the dialog (Escape and Tab keep working).
        if presented, cc_focus_within(widget, widget) == 0 { gtk_widget_grab_focus(close) }
    }

    private func send(_ request: DaemonRequest) {
        guard let request = session.send(request) else { return }
        render()
        window.send(request) { [weak self] outcome in
            guard let self else { return }
            session.answered(outcome)
            render()
        }
    }
}
