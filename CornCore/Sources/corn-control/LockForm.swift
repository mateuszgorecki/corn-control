import CGtk
import CornCore
import CornWindow
import Foundation

/// What the lock part of an editor (block or filter) reads and changes. `edit` must hold the editor weakly (a signal
/// may come after it closed); the others run only from its `sync()` and may hold it unowned.
struct LockForm {
    let draft: () -> LockDraft
    /// Changes the lock; `shape` rebuilds the form (the change shows other fields).
    let edit: (_ shape: Bool, _ change: @escaping (inout LockDraft) -> Void) -> Void
    let offers: ((inout LockDraft) -> Void) -> Bool
    let textKinds: () -> [TextKind]
    let windowKinds: () -> [LockWindow.Kind]
    let offersDay: (Int) -> Bool
    /// Keeps a control that can hold the focus under a key that survives a rebuild.
    let keep: (String, Widget) -> Widget
    /// Adds a redraw of one control from the session.
    let sync: (@escaping () -> Void) -> Void

    /// The lock's controls: its kind, the kind's settings, and the lock window.
    func controls() -> [Widget] {
        let form = self
        let lock = draft()
        let kind = ChoiceRow(name: "Lock", choices: [("None", LockDraft.Kind.none), ("Random text", .randomText), ("Delay", .delay)]) { k in
            form.edit(true) { $0.kind = k }
        }
        _ = keep("lock.kind", kind.widget)
        sync { kind.update(selected: form.draft().kind) { k in form.offers { $0.kind = k } } }
        var children: [Widget] = [box(false, spacing: 12, [label("Lock", wrap: false), kind.widget])]
        switch lock.kind {
        case .none:
            break
        case .randomText:
            let length = entry(lock.textLength, name: "Text length", chars: 5) { t in form.edit(false) { $0.textLength = t } }
            let textKind = Choice<TextKind>(name: "Length in", title: { $0 == .characters ? "characters" : "words" }) { k in
                form.edit(false) { $0.textKind = k }
            }
            sync { textKind.update(form.textKinds(), selected: form.draft().textKind) }
            let hidden = LabeledSwitch("Hide what I type") { on in form.edit(false) { $0.hidden = on } }
            let clear = LabeledSwitch("Clear the input on a wrong entry") { on in form.edit(false) { $0.clearOnError = on } }
            _ = keep("lock.hidden", hidden.toggle)
            _ = keep("lock.clear", clear.toggle)
            sync {
                hidden.update(form.draft().hidden, offered: form.offers { $0.hidden.toggle() })
                clear.update(form.draft().clearOnError, offered: form.offers { $0.clearOnError.toggle() })
            }
            children += [box(false, spacing: 8, [keep("lock.length", length), keep("lock.textKind", textKind.widget)]), hidden.widget, clear.widget]
        case .delay:
            let minutes = entry(lock.delayMinutes, name: "Delay minutes", chars: 6) { t in form.edit(false) { $0.delayMinutes = t } }
            children.append(box(false, spacing: 8, [label("Wait", wrap: false), keep("lock.delay", minutes),
                                                     label("minutes after asking to unlock", wrap: false)]))
        }
        let window = LabeledSwitch("Lock window") { on in form.edit(true) { $0.hasLockWindow = on } }
        _ = keep("lock.window", window.toggle)
        sync { window.update(form.draft().hasLockWindow, offered: form.offers { $0.hasLockWindow.toggle() }) }
        children.append(window.widget)
        if lock.hasLockWindow {
            let windowKind = Choice<LockWindow.Kind>(name: "Unlocking is",
                                                     title: { $0 == .lockedDuring ? "impossible during" : "only possible during" }) { k in
                form.edit(false) { $0.window.kind = k }
            }
            sync { windowKind.update(form.windowKinds(), selected: form.draft().window.kind) }
            let from = entry(lock.window.from, name: "Lock window from", chars: 6) { t in form.edit(false) { $0.window.from = t } }
            let to = entry(lock.window.to, name: "Lock window to", chars: 6) { t in form.edit(false) { $0.window.to = t } }
            let days = box(false, spacing: 0)
            gtk_widget_add_css_class(days, "linked")
            for d in 0 ..< 7 {
                let toggle = gtk_toggle_button_new_with_label(Describe.dayNames[d])!
                cc_accessible_label(toggle, "Lock window on \(DayNames.full[d])")
                var quiet = false
                onPointer(toggle, "notify::active") { _ in
                    guard !quiet else { return }
                    let on = gtk_toggle_button_get_active(c(toggle)) != 0
                    form.edit(false) { l in if on { l.window.days.insert(d) } else { l.window.days.remove(d) } }
                }
                sync {
                    let on = form.draft().window.days.contains(d)
                    quiet = true
                    if (gtk_toggle_button_get_active(c(toggle)) != 0) != on { gtk_toggle_button_set_active(c(toggle), on ? 1 : 0) }
                    quiet = false
                    sensitive(toggle, form.offersDay(d))
                }
                append(days, keep("lock.window.day.\(d)", toggle))
            }
            children += [box(false, spacing: 8, [label("Unlocking is", wrap: false), keep("lock.window.kind", windowKind.widget)]),
                         box(false, spacing: 8, [keep("lock.window.from", from), label("to", wrap: false), keep("lock.window.to", to)]),
                         days]
        }
        return children
    }
}
