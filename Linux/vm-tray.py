#!/usr/bin/env python3
"""The tray icon's side of the window's VM check (Linux/vm-window.sh), run as the owner on the session bus.

    vm-tray.py item PID            prints the bus name of the StatusNotifierItem that process PID owns
    vm-tray.py registered          prints the items the StatusNotifierWatcher has registered, one per line
    vm-tray.py menu ITEM           as a host (owner of an org.kde.StatusNotifierHost-… name): prints the menu's labels
    vm-tray.py icon ITEM           as a host: prints the item's IconName
    vm-tray.py open ITEM           as a host: clicks "Open corn-control" (dbusmenu Event, as a bar sends it)
    vm-tray.py stranger ITEM       as a plain connection: asks for the menu and prints the error it gets
    vm-tray.py find-icon PPM       prints "x y" of the icon (its green) in the top 200 rows of a screenshot (PPM)
    vm-tray.py watcher             a stand-in StatusNotifierWatcher, for when no bar can run; stays until killed

Exit 0 = done; 1 = not found or refused.
"""
import os, sys

from gi.repository import Gio, GLib

BUS, BUS_PATH = "org.freedesktop.DBus", "/org/freedesktop/DBus"
WATCHER, WATCHER_PATH = "org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher"


def bus():
    return Gio.bus_get_sync(Gio.BusType.SESSION, None)


def call(conn, dest, path, iface, member, args=None, reply=None):
    return conn.call_sync(dest, path, iface, member, args, GLib.VariantType(reply) if reply else None,
                          Gio.DBusCallFlags.NONE, 5000, None).unpack()


def private():
    """A connection of its own (so a host name it takes isn't the shared connection's)."""
    address = Gio.dbus_address_get_for_bus_sync(Gio.BusType.SESSION, None)
    flags = Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION
    return Gio.DBusConnection.new_for_address_sync(address, flags, None, None)


def host():
    conn = private()
    name = f"org.kde.StatusNotifierHost-{os.getpid()}"
    call(conn, BUS, BUS_PATH, BUS, "RequestName", GLib.Variant("(su)", (name, 4)), "(u)")
    return conn


def labels(layout):
    _, props, children = layout
    out = [props["label"]] if "label" in props else (["---"] if props.get("type") == "separator" else [])
    for child in children:
        out += labels(child)
    return out


def main():
    cmd = sys.argv[1]
    if cmd == "item":
        conn = bus()
        for name in call(conn, BUS, BUS_PATH, BUS, "ListNames", None, "(as)")[0]:
            if name.startswith("org.kde.StatusNotifierItem-"):
                pid = call(conn, BUS, BUS_PATH, BUS, "GetConnectionUnixProcessID", GLib.Variant("(s)", (name,)), "(u)")[0]
                if str(pid) == sys.argv[2]:
                    print(name)
                    return 0
        return 1
    if cmd == "registered":
        items = call(bus(), WATCHER, WATCHER_PATH, "org.freedesktop.DBus.Properties", "Get",
                     GLib.Variant("(ss)", (WATCHER, "RegisteredStatusNotifierItems")), "(v)")[0]
        print("\n".join(items))
        return 0
    if cmd == "menu":
        _, layout = call(host(), sys.argv[2], "/MenuBar", "com.canonical.dbusmenu", "GetLayout",
                         GLib.Variant("(iias)", (0, -1, [])), "(u(ia{sv}av))")
        print("\n".join(labels(layout)))
        return 0
    if cmd == "icon":
        print(call(host(), sys.argv[2], "/StatusNotifierItem", "org.freedesktop.DBus.Properties", "Get",
                   GLib.Variant("(ss)", ("org.kde.StatusNotifierItem", "IconName")), "(v)")[0])
        return 0
    if cmd == "open":
        call(host(), sys.argv[2], "/MenuBar", "com.canonical.dbusmenu", "Event",
             GLib.Variant("(isvu)", (1, "clicked", GLib.Variant("i", 0), 0)))
        return 0
    if cmd == "stranger":
        try:
            call(private(), sys.argv[2], "/MenuBar", "com.canonical.dbusmenu", "GetLayout", GLib.Variant("(iias)", (0, -1, [])))
        except GLib.Error as e:
            print(Gio.dbus_error_get_remote_error(e) or e.message)
            return 0
        print("answered")
        return 1
    if cmd == "find-icon":
        return find_icon(sys.argv[2])
    if cmd == "watcher":
        return watcher()
    print(__doc__)
    return 2


def find_icon(path):
    data = open(path, "rb").read()
    # P6 header: magic, width, height, max, then RGB bytes.
    fields, pos = [], 0
    while len(fields) < 4:
        while data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b"#":
            pos = data.index(b"\n", pos)
            continue
        end = pos
        while not data[end:end + 1].isspace():
            end += 1
        fields.append(data[pos:end])
        pos = end
    pos += 1
    width, height = int(fields[1]), int(fields[2])
    xs, ys = [], []
    for y in range(min(200, height)):
        row = pos + y * width * 3
        for x in range(width):
            r, g, b = data[row + 3 * x:row + 3 * x + 3]
            # The icon's green (#2e7d32); the offline icon is grey and isn't looked for.
            if abs(r - 0x2e) < 24 and abs(g - 0x7d) < 24 and abs(b - 0x32) < 24:
                xs.append(x)
                ys.append(y)
    if len(xs) < 4:
        return 1
    xs.sort()
    ys.sort()
    print(xs[len(xs) // 2], ys[len(ys) // 2])
    return 0


XML = """<node><interface name="org.kde.StatusNotifierWatcher">
<method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
<method name="RegisterStatusNotifierHost"><arg type="s" direction="in"/></method>
<property name="RegisteredStatusNotifierItems" type="as" access="read"/>
<property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
<property name="ProtocolVersion" type="i" access="read"/>
<signal name="StatusNotifierItemRegistered"><arg type="s"/></signal>
</interface></node>"""


def watcher():
    conn = bus()
    items = []

    def method(conn, sender, path, iface, member, params, invocation):
        if member == "RegisterStatusNotifierItem":
            service = params.unpack()[0]
            items.append(service if service.startswith(":") or "." in service else sender + service)
            conn.emit_signal(None, WATCHER_PATH, WATCHER, "StatusNotifierItemRegistered", GLib.Variant("(s)", (items[-1],)))
        invocation.return_value(None)

    def prop(conn, sender, path, iface, name):
        return {"RegisteredStatusNotifierItems": GLib.Variant("as", items),
                "IsStatusNotifierHostRegistered": GLib.Variant("b", True),
                "ProtocolVersion": GLib.Variant("i", 0)}[name]

    conn.register_object(WATCHER_PATH, Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0], method, prop, None)
    call(conn, BUS, BUS_PATH, BUS, "RequestName", GLib.Variant("(su)", (WATCHER, 4)), "(u)")
    GLib.MainLoop().run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
