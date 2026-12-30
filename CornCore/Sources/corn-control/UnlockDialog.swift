import CGtk
import CornCore
import CornWindow
import Foundation

/// Asks the daemon to unlock one block or filter and walks through what it wants: type a random text (pasting refused every
/// way GTK offers), or wait out a delay with a countdown. Draws `UnlockSession`; the daemon decides. Signal handlers
/// hold the dialog weakly: GTK may emit a signal after `closed`, when the window has let it go.
final class UnlockDialog {
    let widget: Widget
    private unowned let window: MainWindow
    private var session: UnlockSession
    private let target: LockTarget

    private let lockLine: Widget
    private let starting: Widget
    private let challengeBox: Widget
    private let challenge: Widget
    private let input: Widget
    private let typedCount: Widget
    private let submit: Widget
    private let stateLine: Widget
    private let answer: Widget
    private var quiet = false

    init(target: LockTarget, window: MainWindow) {
        self.target = target
        self.window = window
        session = UnlockSession(target: target)
        let name = window.state.subject(target)?.name ?? "block"

        widget = w(adw_dialog_new()!)
        adw_dialog_set_title(c(widget), "Unlock \(name)")
        adw_dialog_set_content_width(c(widget), 520)
        cc_accessible_label(widget, "Unlock \(name)")

        lockLine = label("", ["dim-label"])
        let spinner = gtk_spinner_new()!
        gtk_spinner_start(c(spinner))
        starting = box(false, spacing: 8, [spinner, label("Asking corn-controld…")])

        challenge = label("", ["monospace"])
        // The challenge can't be selected, so it can't be copied either.
        gtk_label_set_selectable(c(challenge), 0)
        gtk_label_set_wrap_mode(c(challenge), PANGO_WRAP_WORD_CHAR)
        // A label is named by its own text (what a screen reader should read); the description says what it is.
        cc_accessible_description(challenge, "Text to type")
        for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] {
            side(challenge, 10)
        }
        let scroll = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_child(c(scroll), challenge)
        gtk_scrolled_window_set_policy(c(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_propagate_natural_height(c(scroll), 1)
        // A long challenge scrolls inside a bounded region, so the field and buttons stay on a 768-pixel screen.
        gtk_scrolled_window_set_max_content_height(c(scroll), 220)
        gtk_widget_add_css_class(scroll, "card")

        input = gtk_entry_new()
        cc_accessible_label(input, "Typed text")
        gtk_entry_set_activates_default(c(input), 0)
        typedCount = label("", ["dim-label", "caption"])
        submit = gtk_button_new_with_mnemonic("_Unlock")
        gtk_widget_add_css_class(submit, "suggested-action")
        gtk_widget_set_halign(submit, GTK_ALIGN_END)
        cc_accessible_label(submit, "Unlock")
        challengeBox = box(true, spacing: 8, [label("Type this text exactly (pasting is disabled):"), scroll, input, typedCount, submit])

        stateLine = label("", ["title-4", "numeric"])
        answer = label("")
        cc_accessible_description(answer, "Answer")
        let close = button("_Close", name: "Close") { [weak self] in if let self { adw_dialog_close(c(widget)) } }
        gtk_widget_set_halign(close, GTK_ALIGN_END)

        let content = box(true, spacing: 12, [lockLine, starting, challengeBox, stateLine, answer, close])
        for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] {
            side(content, 18)
        }
        let toolbar = adw_toolbar_view_new()!
        adw_toolbar_view_add_top_bar(c(toolbar), adw_header_bar_new())
        adw_toolbar_view_set_content(c(toolbar), content)
        adw_dialog_set_child(c(widget), toolbar)

        Self.refusePaste(input) { [weak self] in
            guard let self else { return }
            session.pasteRefused()
            gtk_widget_error_bell(input)
            render()
        }
        on(input, "changed") { [weak self] in
            guard let self, !quiet else { return }
            session.input = entryText(input)
            render()
        }
        on(input, "activate") { [weak self] in self?.send() }
        on(submit, "clicked") { [weak self] in self?.send() }
    }

    /// Refuses every way GTK has of putting text into `entry` other than typing: the clipboard (Ctrl+V,
    /// Shift+Insert, the context menu's Paste: all go through `paste-clipboard`), the primary selection (a middle
    /// click), and drag and drop. Key presses and input methods insert as usual.
    static func refusePaste(_ entry: Widget, refused: @escaping () -> Void) {
        let text = gtk_editable_get_delegate(c(entry))!
        cc_plain_typing(w(text))
        on(text, "paste-clipboard") {
            stopEmission(text, "paste-clipboard")
            refused()
        }
        let middle = gtk_gesture_click_new()!
        gtk_gesture_single_set_button(c(middle), 2)
        gtk_event_controller_set_propagation_phase(c(middle), GTK_PHASE_CAPTURE)
        onPressed(middle) { gesture in
            gtk_gesture_set_state(c(gesture), GTK_EVENT_SEQUENCE_CLAIMED)
            refused()
        }
        gtk_widget_add_controller(entry, c(middle))
        cc_remove_drop_targets(w(text))
        let drop = cc_text_drop_target()!
        onDrop(drop) {
            refused()
            return false
        }
        gtk_widget_add_controller(entry, drop)
    }

    func present(over parent: Widget, closed: @escaping () -> Void) {
        on(widget, "closed", closed)
        render()
        adw_dialog_present(c(widget), parent)
        session.busy = true
        window.send(session.startRequest) { [weak self] outcome in
            guard let self else { return }
            session.startAnswered(outcome)
            render()
            if session.challenge != nil { gtk_widget_grab_focus(input) }
        }
    }

    private func send() {
        guard let request = session.submitRequest else { return }
        session.busy = true
        render()
        window.send(request) { [weak self] outcome in
            guard let self else { return }
            session.submitAnswered(outcome, lock: window.state.subject(target)?.lock)
            render()
        }
    }

    func render() {
        let subject = window.state.subject(target)
        let lock = subject?.lock
        setText(lockLine, UnlockSession.lockLine(subject) ?? "")
        show(lockLine, subject != nil)
        show(starting, session.startingLine != nil)

        show(challengeBox, session.challenge != nil)
        if let text = session.challenge { setText(challenge, text) }
        gtk_entry_set_visibility(c(input), UnlockSession.hidden(lock) ? 0 : 1)
        if entryText(input) != session.input {
            quiet = true
            setEntryText(input, session.input)
            quiet = false
        }
        let count = session.typedCount(lock)
        setText(typedCount, count ?? "")
        show(typedCount, count != nil)
        sensitive(submit, session.canSubmit)

        let line = session.stateLine(name: subject?.name ?? "it", status: subject?.status, now: window.now)
        setText(stateLine, line ?? "")
        show(stateLine, line != nil)

        if let a = session.answer {
            setText(answer, a.text)
            if a.isError { gtk_widget_add_css_class(answer, "error") } else { gtk_widget_remove_css_class(answer, "error") }
        }
        show(answer, session.answer != nil)
    }
}
