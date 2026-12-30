import CGtk
import Foundation

// Thin helpers over GTK's C API: pointer casts between its types, signals with Swift closures, the main loop's
// idle and timeout callbacks, and a few widget builders. Everything here runs on GTK's main thread.

typealias Ptr = UnsafeMutableRawPointer
typealias Widget = UnsafeMutablePointer<GtkWidget>

/// Something GTK hands out: a typed pointer to a public struct, or an opaque pointer to a final type.
protocol GPointer { var raw: Ptr { get } }
/// Something GTK takes: built from any of them.
protocol GTarget { static func from(_ raw: Ptr) -> Self }

extension UnsafeMutablePointer: GPointer, GTarget {
    var raw: Ptr { Ptr(self) }
    static func from(_ raw: Ptr) -> Self { raw.assumingMemoryBound(to: Pointee.self) }
}

extension OpaquePointer: GPointer, GTarget {
    var raw: Ptr { Ptr(self) }
    static func from(_ raw: Ptr) -> Self { OpaquePointer(raw) }
}

extension UnsafeMutableRawPointer: GPointer, GTarget {
    var raw: Ptr { self }
    static func from(_ raw: Ptr) -> Self { raw }
}

/// `p` as the pointer type the called function wants (GTK's `GTK_BOX (w)` and the like).
@inline(__always) func c<T: GTarget>(_ p: some GPointer) -> T { T.from(p.raw) }

/// `p` as a widget.
@inline(__always) func w(_ p: some GPointer) -> Widget { Widget.from(p.raw) }

// MARK: Signals

private final class Box<F> {
    let f: F
    init(_ f: F) { self.f = f }
}

private let release: @convention(c) (Ptr?, UnsafeMutablePointer<GClosure>?) -> Void = { data, _ in
    guard let data else { return }
    Unmanaged<AnyObject>.fromOpaque(data).release()
}

@discardableResult
private func connect<F>(_ object: some GPointer, _ signal: String, _ f: F, _ callback: GCallback, shape: String) -> UInt {
    cc_log_signal(object.raw, signal, shape)
    let data = Unmanaged.passRetained(Box(f) as AnyObject).toOpaque()
    return g_signal_connect_data(c(object), signal, callback, data, release, GConnectFlags(rawValue: 0))
}

private func box<F>(_ data: Ptr?) -> F { (Unmanaged<AnyObject>.fromOpaque(data!).takeUnretainedValue() as! Box<F>).f }

/// A signal with no arguments and no return value (`clicked`, `changed`, `activate`, `destroy`, ...).
@discardableResult
func on(_ object: some GPointer, _ signal: String, _ f: @escaping () -> Void) -> UInt {
    let cb: @convention(c) (Ptr?, Ptr?) -> Void = { _, data in (box(data) as () -> Void)() }
    return connect(object, signal, f, unsafeBitCast(cb, to: GCallback.self), shape: "on")
}

/// A signal with no arguments that returns a boolean (`close-request`: true stops the window closing).
@discardableResult
func onBool(_ object: some GPointer, _ signal: String, _ f: @escaping () -> Bool) -> UInt {
    let cb: @convention(c) (Ptr?, Ptr?) -> gboolean = { _, data in (box(data) as () -> Bool)() ? 1 : 0 }
    return connect(object, signal, f, unsafeBitCast(cb, to: GCallback.self), shape: "onBool")
}

/// A signal with one pointer argument (`notify::…`, `row-activated`, `response`, `pressed` of a gesture's sequence…).
@discardableResult
func onPointer(_ object: some GPointer, _ signal: String, _ f: @escaping (Ptr?) -> Void) -> UInt {
    let cb: @convention(c) (Ptr?, Ptr?, Ptr?) -> Void = { _, argument, data in (box(data) as (Ptr?) -> Void)(argument) }
    return connect(object, signal, f, unsafeBitCast(cb, to: GCallback.self), shape: "onPointer")
}

/// GtkSwitch's `state-set`: the new state; return true to keep the old state shown until the daemon answers.
@discardableResult
func onStateSet(_ object: some GPointer, _ f: @escaping (Bool) -> Bool) -> UInt {
    let cb: @convention(c) (Ptr?, gboolean, Ptr?) -> gboolean = { _, state, data in (box(data) as (Bool) -> Bool)(state != 0) ? 1 : 0 }
    return connect(object, "state-set", f, unsafeBitCast(cb, to: GCallback.self), shape: "onStateSet")
}

/// GtkGestureClick's `pressed`: the gesture itself.
@discardableResult
func onPressed(_ gesture: some GPointer, _ f: @escaping (Ptr) -> Void) -> UInt {
    let cb: @convention(c) (Ptr?, Int32, Double, Double, Ptr?) -> Void = { gesture, _, _, _, data in
        (box(data) as (Ptr) -> Void)(gesture!)
    }
    return connect(gesture, "pressed", f, unsafeBitCast(cb, to: GCallback.self), shape: "onPressed")
}

/// GtkDropTarget's `drop`: return whether the drop was taken.
@discardableResult
func onDrop(_ target: some GPointer, _ f: @escaping () -> Bool) -> UInt {
    let cb: @convention(c) (Ptr?, Ptr?, Double, Double, Ptr?) -> gboolean = { _, _, _, _, data in (box(data) as () -> Bool)() ? 1 : 0 }
    return connect(target, "drop", f, unsafeBitCast(cb, to: GCallback.self), shape: "onDrop")
}

/// A widget's `query-tooltip`: where the pointer is (or whether the keyboard asks), and the tooltip to fill; return
/// whether to show it.
@discardableResult
func onQueryTooltip(_ widget: some GPointer, _ f: @escaping (Int32, Int32, Bool, OpaquePointer) -> Bool) -> UInt {
    let cb: @convention(c) (Ptr?, Int32, Int32, gboolean, OpaquePointer?, Ptr?) -> gboolean = { _, x, y, keyboard, tooltip, data in
        guard let tooltip else { return 0 }
        return (box(data) as (Int32, Int32, Bool, OpaquePointer) -> Bool)(x, y, keyboard != 0, tooltip) ? 1 : 0
    }
    return connect(widget, "query-tooltip", f, unsafeBitCast(cb, to: GCallback.self), shape: "onQueryTooltip")
}

/// A drawing area's draw function: the cairo context, the width and the height.
func drawWith(_ area: Widget, _ f: @escaping (OpaquePointer, Int32, Int32) -> Void) {
    let data = Unmanaged.passRetained(Box(f) as AnyObject).toOpaque()
    let cb: @convention(c) (UnsafeMutablePointer<GtkDrawingArea>?, OpaquePointer?, Int32, Int32, Ptr?) -> Void = { _, cr, width, height, data in
        guard let cr else { return }
        (box(data) as (OpaquePointer, Int32, Int32) -> Void)(cr, width, height)
    }
    let destroy: @convention(c) (Ptr?) -> Void = { data in Unmanaged<AnyObject>.fromOpaque(data!).release() }
    gtk_drawing_area_set_draw_func(c(area), cb, data, destroy)
}

/// Stops the emission of `signal` on `object` from inside its handler (the default handler doesn't run).
func stopEmission(_ object: some GPointer, _ signal: String) { g_signal_stop_emission_by_name(c(object), signal) }

// MARK: Main loop

/// Runs `f` on GTK's main thread at the next turn of its main loop (from any thread). `aheadOfInput` runs it before
/// the input events already queued (`G_PRIORITY_HIGH`; GDK's events have the default priority).
func onMain(aheadOfInput: Bool = false, _ f: @escaping () -> Void) {
    let data = Unmanaged.passRetained(Box(f) as AnyObject).toOpaque()
    let cb: @convention(c) (Ptr?) -> gboolean = { data in
        (box(data) as () -> Void)()
        return 0
    }
    let destroy: @convention(c) (Ptr?) -> Void = { data in Unmanaged<AnyObject>.fromOpaque(data!).release() }
    g_idle_add_full(aheadOfInput ? -100 : 0, cb, data, destroy)
}

/// What decides whether `widget` can take the focus now, for the log.
func focusState(_ widget: Widget) -> String {
    let yes = { (b: gboolean) in b != 0 ? "yes" : "no" }
    return "mapped \(yes(gtk_widget_get_mapped(widget))), visible \(yes(gtk_widget_is_visible(widget))), "
        + "sensitive \(yes(gtk_widget_is_sensitive(widget))), rooted \(gtk_widget_get_root(widget) != nil ? "yes" : "no"); "
        + "the focus is on \(gtk_widget_get_root(widget).flatMap { gtk_root_get_focus($0) }.map { String(cString: gtk_widget_get_name($0)) } ?? "nothing")"
}

/// A line for the window's log (standard error).
func note(_ line: String) {
    FileHandle.standardError.write(Data("corn-control: \(line)\n".utf8))
}

/// Calls `f` every `milliseconds` on the main loop while it returns true; returns the source's id.
@discardableResult
func every(milliseconds: UInt32, _ f: @escaping () -> Bool) -> UInt32 {
    let data = Unmanaged.passRetained(Box(f) as AnyObject).toOpaque()
    let cb: @convention(c) (Ptr?) -> gboolean = { data in (box(data) as () -> Bool)() ? 1 : 0 }
    let destroy: @convention(c) (Ptr?) -> Void = { data in Unmanaged<AnyObject>.fromOpaque(data!).release() }
    return g_timeout_add_full(0, milliseconds, cb, data, destroy)
}

/// A `GAsyncReadyCallback` to a Swift closure, with the result.
func asyncReady(_ f: @escaping (Ptr?, OpaquePointer?) -> Void) -> (GAsyncReadyCallback, Ptr) {
    let data = Unmanaged.passRetained(Box(f) as AnyObject).toOpaque()
    let cb: GAsyncReadyCallback = { source, result, data in
        let unmanaged = Unmanaged<AnyObject>.fromOpaque(data!)
        (unmanaged.takeUnretainedValue() as! Box<(Ptr?, OpaquePointer?) -> Void>).f(source.map { Ptr($0) }, result)
        unmanaged.release()
    }
    return (cb, data)
}

// MARK: Builders

/// A label; `classes` are CSS classes (`dim-label`, `heading`, `caption`, `error`, `warning`, `monospace`).
func label(_ text: String, _ classes: [String] = [], wrap: Bool = true, xalign: Float = 0) -> Widget {
    let l = gtk_label_new(text)!
    gtk_label_set_wrap(c(l), wrap ? 1 : 0)
    gtk_label_set_xalign(c(l), xalign)
    for name in classes { gtk_widget_add_css_class(l, name) }
    return l
}

func setText(_ label: Widget, _ text: String) {
    if String(cString: gtk_label_get_text(c(label))) != text { gtk_label_set_text(c(label), text) }
}

/// A button with `title`; `name` is its accessible name when the title alone doesn't say what it acts on.
func button(_ title: String, name: String? = nil, _ classes: [String] = [], _ action: @escaping () -> Void) -> Widget {
    let b = gtk_button_new_with_mnemonic(title)!
    for cls in classes { gtk_widget_add_css_class(b, cls) }
    if let name { cc_accessible_label(b, name) }
    on(b, "clicked", action)
    return b
}

func box(_ vertical: Bool, spacing: Int32 = 6, _ children: [Widget] = []) -> Widget {
    let b = gtk_box_new(vertical ? GTK_ORIENTATION_VERTICAL : GTK_ORIENTATION_HORIZONTAL, spacing)!
    for child in children { gtk_box_append(c(b), child) }
    return b
}

func append(_ box: Widget, _ child: Widget) { gtk_box_append(c(box), child) }

func removeChildren(_ box: Widget) {
    while let child = gtk_widget_get_first_child(box) { gtk_box_remove(c(box), child) }
}

func show(_ widget: Widget, _ visible: Bool) {
    if (gtk_widget_get_visible(widget) != 0) != visible { gtk_widget_set_visible(widget, visible ? 1 : 0) }
}

func sensitive(_ widget: Widget, _ on: Bool) {
    if (gtk_widget_get_sensitive(widget) != 0) != on { gtk_widget_set_sensitive(widget, on ? 1 : 0) }
}

func entryText(_ editable: some GPointer) -> String { String(cString: gtk_editable_get_text(c(editable))) }

func setEntryText(_ editable: some GPointer, _ text: String) {
    if entryText(editable) != text { gtk_editable_set_text(c(editable), text) }
}

/// A one-line text field of `chars` characters with an accessible name.
func entry(_ text: String, name: String, chars: Int32 = 0, _ changed: @escaping (String) -> Void) -> Widget {
    let e = gtk_entry_new()!
    gtk_editable_set_text(c(e), text)
    if chars > 0 {
        gtk_editable_set_width_chars(c(e), chars)
        gtk_editable_set_max_width_chars(c(e), chars)
    }
    cc_accessible_label(e, name)
    on(e, "changed") { changed(entryText(e)) }
    return e
}

/// A string choice: a drop-down whose items can change without losing what is chosen.
final class Choice<Value: Equatable> {
    let widget: Widget
    private let model: OpaquePointer
    private(set) var values: [Value] = []
    private let title: (Value) -> String
    private var quiet = false

    init(name: String, title: @escaping (Value) -> String, _ chosen: @escaping (Value) -> Void) {
        self.title = title
        model = gtk_string_list_new(nil)
        widget = gtk_drop_down_new(c(model), nil)
        cc_accessible_label(widget, name)
        onPointer(widget, "notify::selected") { [weak self] _ in
            guard let self, !quiet else { return }
            let i = Int(gtk_drop_down_get_selected(c(widget)))
            if i < values.count { chosen(values[i]) }
        }
    }

    /// Shows `values` with `selected` chosen; the model changes only when the values do.
    func update(_ values: [Value], selected: Value) {
        quiet = true
        defer { quiet = false }
        if values != self.values {
            self.values = values
            let titles = values.map(title)
            withCStrings(titles) { gtk_string_list_splice(c(model), 0, g_list_model_get_n_items(c(model)), $0) }
        }
        if let i = values.firstIndex(of: selected), Int(gtk_drop_down_get_selected(c(widget))) != i {
            gtk_drop_down_set_selected(c(widget), UInt32(i))
        }
    }
}

/// Calls `f` with `strings` as a NULL-terminated C array.
func withCStrings<R>(_ strings: [String], _ f: (UnsafePointer<UnsafePointer<CChar>?>) -> R) -> R {
    let copies = strings.map { strdup($0) }
    defer { copies.forEach { free($0) } }
    let array: [UnsafePointer<CChar>?] = copies.map { UnsafePointer($0) } + [nil]
    return array.withUnsafeBufferPointer { f($0.baseAddress!) }
}

/// A row of toggle buttons of which one is chosen, like the macOS window's choice rows: a choice that isn't offered
/// is greyed out (the chosen one never is).
final class ChoiceRow<Value: Equatable> {
    let widget: Widget
    private var buttons: [(Value, Widget)] = []
    private var quiet = false

    init(name: String, choices: [(String, Value)], _ chosen: @escaping (Value) -> Void) {
        widget = box(false, spacing: 0)
        gtk_widget_add_css_class(widget, "linked")
        cc_accessible_label(widget, name)
        var first: Widget?
        for (title, value) in choices {
            let b = gtk_toggle_button_new_with_label(title)!
            cc_accessible_label(b, "\(name): \(title)")
            if let first { gtk_toggle_button_set_group(c(b), c(first)) } else { first = b }
            onPointer(b, "notify::active") { [weak self] _ in
                guard let self, !quiet, gtk_toggle_button_get_active(c(b)) != 0 else { return }
                chosen(value)
            }
            append(widget, b)
            buttons.append((value, b))
        }
    }

    func update(selected: Value, offered: (Value) -> Bool) {
        quiet = true
        defer { quiet = false }
        for (value, b) in buttons {
            let on = value == selected
            if (gtk_toggle_button_get_active(c(b)) != 0) != on { gtk_toggle_button_set_active(c(b), on ? 1 : 0) }
            sensitive(b, on || offered(value))
        }
    }
}

/// A switch with a label in front, as a row.
final class LabeledSwitch {
    let widget: Widget
    let toggle: Widget
    private var quiet = false

    init(_ title: String, _ changed: @escaping (Bool) -> Void) {
        toggle = gtk_switch_new()!
        gtk_widget_set_valign(toggle, GTK_ALIGN_CENTER)
        cc_accessible_label(toggle, title)
        let l = label(title)
        gtk_widget_set_hexpand(l, 1)
        widget = box(false, spacing: 12, [l, toggle])
        onPointer(toggle, "notify::active") { [weak self] _ in
            guard let self, !quiet else { return }
            changed(gtk_switch_get_active(c(toggle)) != 0)
        }
    }

    func update(_ on: Bool, offered: Bool) {
        quiet = true
        defer { quiet = false }
        if (gtk_switch_get_active(c(toggle)) != 0) != on { gtk_switch_set_active(c(toggle), on ? 1 : 0) }
        sensitive(toggle, offered)
    }
}
