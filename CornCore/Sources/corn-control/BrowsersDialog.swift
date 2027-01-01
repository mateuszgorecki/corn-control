import CGtk
import CornCore
import CornWindow
import Foundation

/// The browsers the agent can't read because they were started without `--force-renderer-accessibility`: one click adds
/// the switch to the user's own file of the browser, another takes it out again; a browser without such a file gets the
/// commands to copy. Draws `AccessibilitySwitch`; it changes no file without a click.
final class BrowsersDialog {
    let widget: Widget
    private unowned let window: MainWindow
    private let files: SwitchFiles
    private let content: Widget
    private let answer: Widget
    private var problem: String?
    private var shown: Shown?
    /// A button of the list as built now.
    private var first: Widget?

    private struct Shown: Equatable {
        var offers: [AccessibilitySwitch]
        var added: [String]
    }

    init(window: MainWindow, files: SwitchFiles) {
        self.window = window
        self.files = files
        widget = w(adw_dialog_new()!)
        adw_dialog_set_title(c(widget), "Browsers")
        adw_dialog_set_content_width(c(widget), 620)
        adw_dialog_set_content_height(c(widget), 420)
        cc_accessible_label(widget, "Browsers")

        content = box(true, spacing: 18)
        answer = label("", ["error"])
        cc_accessible_description(answer, "Why the file wasn't changed")
        let all = box(true, spacing: 12, [label("Chromium browsers show their pages to corn-control only when they are started with "
            + "\(AccessibilitySwitch.word).", ["dim-label"]), content, answer])
        margins(all, 18)
        let scroll = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_child(c(scroll), all)
        gtk_scrolled_window_set_policy(c(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_widget_set_vexpand(scroll, 1)
        let toolbar = adw_toolbar_view_new()!
        adw_toolbar_view_add_top_bar(c(toolbar), adw_header_bar_new())
        adw_toolbar_view_set_content(c(toolbar), scroll)
        adw_dialog_set_child(c(widget), toolbar)
    }

    func present(over parent: Widget, closed: @escaping () -> Void) {
        on(widget, "closed", closed)
        render()
        adw_dialog_present(c(widget), parent)
    }

    func render() {
        let offers = window.switchOffers
        let added = AccessibilitySwitch.added(folder: files.folder, read: files.read)
        let now = Shown(offers: offers, added: added.map(\.path))
        if now != shown {
            shown = now
            removeChildren(content)
            first = nil
            for o in offers {
                var parts = [label(o.name, ["heading"]), label(o.explanation)]
                switch o.offer {
                case let .add(path):
                    let add = button("_Add the Switch", name: "Add the switch for \(o.name)") { [weak self] in self?.change { $0.add(to: path) } }
                    gtk_widget_set_halign(add, GTK_ALIGN_START)
                    parts.append(add)
                    first = first ?? add
                case .restart:
                    break
                case let .instructions(text):
                    let steps = label(text, ["monospace"])
                    gtk_label_set_selectable(c(steps), 1)
                    gtk_label_set_wrap_mode(c(steps), PANGO_WRAP_WORD_CHAR)
                    let copy = copyButton(text, name: "Copy the steps for \(o.name)")
                    gtk_widget_set_halign(copy, GTK_ALIGN_START)
                    parts += [steps, copy]
                    first = first ?? copy
                }
                append(content, box(true, spacing: 6, parts))
            }
            if offers.isEmpty { append(content, label("No running browser lacks it.")) }
            for (name, path) in added {
                let text = label("\(path) starts \(name) with the switch. Undo takes its line out, also one you wrote yourself.")
                gtk_widget_set_hexpand(text, 1)
                let undo = button("_Undo", name: "Take the switch for \(name) out") { [weak self] in self?.change { $0.remove(from: path) } }
                gtk_widget_set_valign(undo, GTK_ALIGN_CENTER)
                append(content, box(false, spacing: 12, [text, undo]))
                first = first ?? undo
            }
        }
        setText(answer, problem ?? "")
        show(answer, problem != nil)
    }

    private func change(_ change: (SwitchFiles) -> String?) {
        problem = change(files)
        window.render()
        // The button pressed went with the rows; the focus stays in the dialog (Escape and Tab keep working).
        if let first, cc_focus_within(widget, widget) == 0 { gtk_widget_grab_focus(first) }
    }
}

/// A button that copies `text` to the clipboard.
func copyButton(_ text: String, name: String) -> Widget {
    let copy = button("_Copy", name: name) { gdk_clipboard_set_text(gdk_display_get_clipboard(gdk_display_get_default()), text) }
    gtk_widget_set_valign(copy, GTK_ALIGN_CENTER)
    return copy
}
