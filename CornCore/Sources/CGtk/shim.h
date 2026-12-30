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

/// Which of the buttons of a box of them (a choice row, which can't take the focus itself) holds `focus`: its index
/// among the box's children, -1 when `target` is no box or `focus` is not inside it.
static inline int cc_focused_child(GtkWidget *target, GtkWidget *focus) {
    if (!GTK_IS_BOX(target)) return -1;
    GtkWidget *w = focus;
    while (w != NULL && gtk_widget_get_parent(w) != target) w = gtk_widget_get_parent(w);
    if (w == NULL) return -1;
    int index = 0;
    for (GtkWidget *c = gtk_widget_get_first_child(target); c != NULL && c != w; c = gtk_widget_get_next_sibling(c)) index++;
    return index;
}

/// Puts the focus into `target` as `cc_focus` does, or into its child at `child` when that is 0 or more (a box's
/// button, `cc_focused_child`): grabbing a box itself does nothing.
static inline void cc_focus_child(GtkWidget *target, int child, int cursor) {
    if (child >= 0) {
        GtkWidget *c = gtk_widget_get_first_child(target);
        for (int i = 0; c != NULL && i < child; i++) c = gtk_widget_get_next_sibling(c);
        if (c != NULL) target = c;
    }
    cc_focus(target, cursor);
}

typedef struct {
    GtkWidget *scroll;
    double position;
    gulong handler;
} CcScrollBack;

static void cc_scroll_back_free(gpointer data, GClosure *closure) {
    CcScrollBack *back = data;
    g_object_unref(back->scroll);
    g_free(back);
}

static void cc_scroll_back_run(GdkFrameClock *clock, gpointer data) {
    CcScrollBack *back = data;
    GtkAdjustment *adjustment = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(back->scroll));
    double value = back->position;
    GtkWidget *content = gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(back->scroll));
    if (GTK_IS_VIEWPORT(content)) content = gtk_viewport_get_child(GTK_VIEWPORT(content));
    GtkRoot *root = gtk_widget_get_root(back->scroll);
    GtkWidget *focus = root ? gtk_root_get_focus(root) : NULL;
    graphene_rect_t bounds;
    if (content != NULL && focus != NULL && gtk_widget_is_ancestor(focus, content)
        && gtk_widget_compute_bounds(focus, content, &bounds)) {
        double page = gtk_adjustment_get_page_size(adjustment);
        double top = bounds.origin.y, bottom = bounds.origin.y + bounds.size.height;
        if (bottom > value + page) value = bottom - page;
        if (top < value) value = top;
    }
    gtk_adjustment_set_value(adjustment, value);
    g_signal_handler_disconnect(clock, back->handler);
}

/// Scrolls `scroll` back to `position` once the content built anew has its size (after the next layout, so the
/// position isn't cut to the old content's length), and then as little further as brings the window's focus into
/// view when it is inside: a control that got the focus back stays visible.
static inline void cc_scroll_back(GtkWidget *scroll, double position) {
    GdkFrameClock *clock = gtk_widget_get_frame_clock(scroll);
    if (clock == NULL) {
        gtk_adjustment_set_value(gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scroll)), position);
        return;
    }
    CcScrollBack *back = g_new0(CcScrollBack, 1);
    back->scroll = g_object_ref(scroll);
    back->position = position;
    back->handler = g_signal_connect_data(clock, "layout", G_CALLBACK(cc_scroll_back_run), back, cc_scroll_back_free,
                                          G_CONNECT_AFTER);
    gtk_widget_queue_allocate(scroll);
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
