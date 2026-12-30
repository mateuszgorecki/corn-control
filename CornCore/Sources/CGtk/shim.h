// GTK 4 and libadwaita for the `corn-control` window, with small wrappers for what Swift can't call: variadic
// functions and the type-check macros.
#include <adwaita.h>
#include <stdio.h>
#include <string.h>

/// The accessible name of a widget (what a screen reader says and AT-SPI's `name`). A button names itself after its
/// label through `labelled-by`, which would win over the name, so that relation goes.
/* With `CORN_SIGNAL_LOG=FILE`, a connection is written there as "type<TAB>signal<TAB>shape<TAB>n_params<TAB>return":
 * the type that defines the signal (as GObject knows it), for Linux/check-signals.py to check against the GIR data. */
static inline void cc_log_signal(gpointer instance, const char *signal, const char *shape) {
    static FILE *log = NULL;
    static gboolean opened = FALSE;
    if (!opened) {
        opened = TRUE;
        const char *path = g_getenv("CORN_SIGNAL_LOG");
        if (path && *path) log = fopen(path, "a");
    }
    if (!log) return;
    char *name = g_strdup(signal);
    char *detail = strstr(name, "::");
    if (detail) *detail = 0;
    guint id = g_signal_lookup(name, G_TYPE_FROM_INSTANCE(instance));
    if (id == 0) {
        fprintf(log, "%s\t%s\t%s\t-\t-\n", G_OBJECT_TYPE_NAME(instance), name, shape);
    } else {
        GSignalQuery q;
        g_signal_query(id, &q);
        fprintf(log, "%s\t%s\t%s\t%u\t%s\n", g_type_name(q.itype), name, shape, q.n_params, g_type_name(q.return_type));
    }
    fflush(log);
    g_free(name);
}

static inline void cc_accessible_label(GtkWidget *widget, const char *label) {
    gtk_accessible_reset_relation(GTK_ACCESSIBLE(widget), GTK_ACCESSIBLE_RELATION_LABELLED_BY);
    gtk_accessible_update_property(GTK_ACCESSIBLE(widget), GTK_ACCESSIBLE_PROPERTY_LABEL, label, -1);
}

/// The accessible description of a widget.
static inline void cc_accessible_description(GtkWidget *widget, const char *text) {
    gtk_accessible_update_property(GTK_ACCESSIBLE(widget), GTK_ACCESSIBLE_PROPERTY_DESCRIPTION, text, -1);
}

/// Takes every drop target off `widget` (the text field's own, through which a drop inserts text).
static inline void cc_remove_drop_targets(GtkWidget *widget) {
    GListModel *controllers = gtk_widget_observe_controllers(widget);
    GPtrArray *found = g_ptr_array_new();
    for (guint i = 0; i < g_list_model_get_n_items(controllers); i++) {
        GtkEventController *c = g_list_model_get_item(controllers, i);
        if (GTK_IS_DROP_TARGET(c) || GTK_IS_DROP_TARGET_ASYNC(c)) g_ptr_array_add(found, c);
        g_object_unref(c);
    }
    g_object_unref(controllers);
    for (guint i = 0; i < found->len; i++) gtk_widget_remove_controller(widget, g_ptr_array_index(found, i));
    g_ptr_array_free(found, TRUE);
}

/// A GtkText's settings for typing a challenge: no undo (it could bring back a cleared text), no emoji chooser, no
/// spell checking or completion.
static inline void cc_plain_typing(GtkWidget *text) {
    g_object_set(text, "enable-undo", FALSE, "enable-emoji-completion", FALSE, "propagate-text-width", FALSE, NULL);
    gtk_text_set_input_hints(GTK_TEXT(text), GTK_INPUT_HINT_NO_SPELLCHECK | GTK_INPUT_HINT_NO_EMOJI);
}

/// Adds application-wide CSS.
static inline void cc_set_css(const char *css) {
    GtkCssProvider *provider = gtk_css_provider_new();
    gtk_css_provider_load_from_string(provider, css);
    gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(provider),
                                               GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_object_unref(provider);
}

/// Where the text cursor is in `widget` (a text field's inner text or a text view), -1 for any other widget.
static inline int cc_cursor(GtkWidget *widget) {
    if (GTK_IS_EDITABLE(widget)) return gtk_editable_get_position(GTK_EDITABLE(widget));
    if (GTK_IS_TEXT_VIEW(widget)) {
        GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(widget));
        GtkTextIter at;
        gtk_text_buffer_get_iter_at_mark(buffer, &at, gtk_text_buffer_get_insert(buffer));
        return gtk_text_iter_get_offset(&at);
    }
    return -1;
}

/// Puts the focus into `widget` (into the text view a scrolled window holds) without selecting its text, with the
/// cursor at `cursor` when it is 0 or more: what typing went into before the widget was built anew goes on there.
static inline void cc_focus(GtkWidget *widget, int cursor) {
    if (GTK_IS_SCROLLED_WINDOW(widget) && GTK_IS_TEXT_VIEW(gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(widget))))
        widget = gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(widget));
    if (GTK_IS_ENTRY(widget)) {
        gtk_entry_grab_focus_without_selecting(GTK_ENTRY(widget));
        if (cursor >= 0) gtk_editable_set_position(GTK_EDITABLE(widget), cursor);
    } else if (GTK_IS_TEXT_VIEW(widget)) {
        gtk_widget_grab_focus(widget);
        if (cursor >= 0) {
            GtkTextBuffer *buffer = gtk_text_view_get_buffer(GTK_TEXT_VIEW(widget));
            GtkTextIter at;
            gtk_text_buffer_get_iter_at_offset(buffer, &at, cursor);
            gtk_text_buffer_place_cursor(buffer, &at);
        }
    } else {
        gtk_widget_grab_focus(widget);
    }
}

/// Whether the focus of `widget`'s window is `target` or inside it.
static inline gboolean cc_focus_within(GtkWidget *widget, GtkWidget *target) {
    GtkRoot *root = gtk_widget_get_root(widget);
    GtkWidget *focus = root ? gtk_root_get_focus(root) : NULL;
    return focus != NULL && (focus == target || gtk_widget_is_ancestor(focus, target));
}

/// A drop target for text, to take (and refuse) drops on a field.
static inline GtkEventController *cc_text_drop_target(void) {
    return GTK_EVENT_CONTROLLER(gtk_drop_target_new(G_TYPE_STRING, GDK_ACTION_COPY | GDK_ACTION_MOVE));
}

/// A drawing area that assistive technology reads as an image: its accessible name and description carry what it
/// shows.
static inline GtkWidget *cc_chart_area(void) {
    return g_object_new(GTK_TYPE_DRAWING_AREA, "accessible-role", GTK_ACCESSIBLE_ROLE_IMG, NULL);
}

/// A drawing area that assistive technology skips (a legend's colour swatch next to its label).
static inline GtkWidget *cc_swatch_area(void) {
    return g_object_new(GTK_TYPE_DRAWING_AREA, "accessible-role", GTK_ACCESSIBLE_ROLE_PRESENTATION, NULL);
}

/// A Pango layout of `text` for `widget`, at `scale` of its font (1 for the normal size).
static inline PangoLayout *cc_layout(GtkWidget *widget, const char *text, double scale) {
    PangoLayout *layout = gtk_widget_create_pango_layout(widget, text);
    PangoAttrList *attrs = pango_attr_list_new();
    pango_attr_list_insert(attrs, pango_attr_scale_new(scale));
    pango_layout_set_attributes(layout, attrs);
    pango_attr_list_unref(attrs);
    return layout;
}
