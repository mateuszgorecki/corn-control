"""A small window that offers text by drag and drop, for `Linux/window-test.py`'s drag-and-drop check."""

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
from gi.repository import Gdk, Gtk  # noqa: E402

app = Gtk.Application(application_id="pl.mateusz.corncontrol.DragSource")


def activate(app):
    win = Gtk.ApplicationWindow(application=app, title="corn-control drag source")
    win.set_default_size(160, 60)
    label = Gtk.Label(label="drag this text")
    source = Gtk.DragSource(actions=Gdk.DragAction.COPY)
    source.connect("prepare", lambda *_: Gdk.ContentProvider.new_for_value("dragged-text"))
    label.add_controller(source)
    win.set_child(label)
    win.present()


app.connect("activate", activate)
app.run([])
