import CGtk
import CornCore
import CornWindow
import Foundation

/// Lists the installed applications (their `.desktop` entries, with icon and name) and hands back the one chosen;
/// `apps` narrows the list (the not-a-browser list offers only apps it doesn't hold yet).
enum AppChooser {
    static func present(over parent: Widget, title: String = "Add App", apps offered: [DesktopApp]? = nil,
                        chosen: @escaping (DesktopApp) -> Void) {
        let apps = offered ?? DesktopApps.installed()
        let dialog = w(adw_dialog_new()!)
        adw_dialog_set_title(c(dialog), title)
        adw_dialog_set_content_width(c(dialog), 480)
        adw_dialog_set_content_height(c(dialog), 560)
        cc_accessible_label(dialog, title)

        let search = gtk_search_entry_new()!
        cc_accessible_label(search, "Search apps")
        let list = gtk_list_box_new()!
        gtk_list_box_set_selection_mode(c(list), GTK_SELECTION_NONE)
        gtk_widget_add_css_class(list, "boxed-list")
        cc_accessible_label(list, "Installed apps")
        let scroll = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_child(c(scroll), list)
        gtk_scrolled_window_set_policy(c(scroll), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_widget_set_vexpand(scroll, 1)
        let empty = label(apps.isEmpty ? "No apps were found; add the executable or its folder instead." : "No app matches.",
                          ["dim-label"])

        var shown: [DesktopApp] = []
        func fill(_ query: String) {
            while let child = gtk_widget_get_first_child(list) { gtk_list_box_remove(c(list), child) }
            let q = query.trimmingCharacters(in: .whitespaces).lowercased()
            shown = q.isEmpty ? apps : apps.filter { $0.name.lowercased().contains(q) || $0.executable.lowercased().contains(q) }
            for app in shown {
                let icon: Widget
                if let name = app.icon, name.hasPrefix("/") {
                    icon = gtk_image_new_from_file(name)
                } else {
                    icon = gtk_image_new_from_icon_name(app.icon ?? "application-x-executable")
                }
                gtk_image_set_pixel_size(c(icon), 32)
                let text = box(true, spacing: 2, [label(app.name, wrap: false), label(app.caption, [app.closesNothing == nil ? "dim-label" : "warning", "caption"], wrap: false)])
                let content = box(false, spacing: 12, [icon, text])
                for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] {
                    side(content, 8)
                }
                let row = gtk_list_box_row_new()!
                gtk_list_box_row_set_child(c(row), content)
                cc_accessible_label(row, app.name)
                gtk_list_box_append(c(list), row)
            }
            show(empty, shown.isEmpty)
        }
        fill("")
        on(search, "search-changed") { fill(entryText(search)) }
        onPointer(list, "row-activated") { row in
            guard let row else { return }
            let i = Int(gtk_list_box_row_get_index(c(row)))
            guard i >= 0, i < shown.count else { return }
            let app = shown[i]
            adw_dialog_close(c(dialog))
            chosen(app)
        }
        on(search, "activate") {
            guard let first = shown.first else { return }
            adw_dialog_close(c(dialog))
            chosen(first)
        }

        let content = box(true, spacing: 12, [search, empty, scroll])
        for side in [gtk_widget_set_margin_top, gtk_widget_set_margin_bottom, gtk_widget_set_margin_start, gtk_widget_set_margin_end] {
            side(content, 12)
        }
        let toolbar = adw_toolbar_view_new()!
        adw_toolbar_view_add_top_bar(c(toolbar), adw_header_bar_new())
        adw_toolbar_view_set_content(c(toolbar), content)
        adw_dialog_set_child(c(dialog), toolbar)
        adw_dialog_set_focus(c(dialog), search)
        adw_dialog_present(c(dialog), parent)
    }
}
