// GTK 4 and libadwaita for the `corn-control` window, with small wrappers for what Swift can't call: variadic
// functions and the type-check macros.
#include <adwaita.h>

/// The accessible name of a widget (what a screen reader says and AT-SPI's `name`). A button names itself after its
/// label through `labelled-by`, which would win over the name, so that relation goes.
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

/// A drop target for text, to take (and refuse) drops on a field.
static inline GtkEventController *cc_text_drop_target(void) {
    return GTK_EVENT_CONTROLLER(gtk_drop_target_new(G_TYPE_STRING, GDK_ACTION_COPY | GDK_ACTION_MOVE));
}
