#!/usr/bin/env python3
"""Checks every signal the window connected against the GIR data: the callback shape of each helper in
CornCore/Sources/corn-control/Gtk.swift (`on`, `onBool`, `onPointer`, …) must be the signal's arguments and return
value as GIR describes them for the type that defines the signal. Run by Linux/window-test.sh after the live test.

    check-signals.py LOG GIRDIR SOURCES

LOG is what the window wrote with CORN_SIGNAL_LOG (`type<TAB>signal<TAB>helper<TAB>n_params<TAB>return`, one line per
connection, the defining type as GObject knows it); GIRDIR holds Gtk-4.0.gir, Adw-1.gir and the rest; SOURCES is the
window's source folder: every (signal, helper) connected there must be in LOG, so a connection the live test never
reached fails too. Exit 0 = all match.
"""
import os, re, sys
import xml.etree.ElementTree as ET

NS = {"g": "http://www.gtk.org/introspection/core/1.0", "glib": "http://www.gtk.org/introspection/glib/1.0",
      "c": "http://www.gtk.org/introspection/c/1.0"}
SCALARS = {"gint", "guint", "gint64", "guint64", "glong", "gulong", "gdouble", "gfloat", "gboolean", "gchar", "guchar"}

# What each helper's C callback takes after the instance (and before the user data), and what it returns.
POINTER = "pointer"
SHAPES = {
    "on": ([], "none"),
    "onBool": ([], "gboolean"),
    "onPointer": ([POINTER], "none"),
    "onStateSet": (["gboolean"], "gboolean"),
    "onPressed": (["gint", "gdouble", "gdouble"], "none"),
    "onDrop": (["GObject.Value", "gdouble", "gdouble"], "gboolean"),
    "onQueryTooltip": (["gint", "gint", "gboolean", "Gtk.Tooltip"], "gboolean"),
}
# Helpers whose signal is fixed in Gtk.swift.
FIXED = {"onStateSet": "state-set", "onPressed": "pressed", "onDrop": "drop", "onQueryTooltip": "query-tooltip"}


def gir_types(folder):
    """type name (glib:type-name) -> (namespace, element)."""
    types = {}
    for name in os.listdir(folder):
        if not name.endswith(".gir"):
            continue
        root = ET.parse(os.path.join(folder, name)).getroot()
        for ns in root.findall("g:namespace", NS):
            for kind in ("class", "interface"):
                for el in ns.findall(f"g:{kind}", NS):
                    tname = el.get(f"{{{NS['glib']}}}type-name")
                    if tname:
                        types[tname] = (ns.get("name"), el)
    return types


def type_of(el, ns):
    """A parameter's or return value's type, qualified with its namespace when it is one of the namespace's own."""
    t = el.find("g:type", NS)
    if t is None:
        return "array" if el.find("g:array", NS) is not None else "?"
    name = t.get("name")
    if name in SCALARS or name in ("none", "utf8", "gpointer") or "." in name:
        return name
    return f"{ns}.{name}"


def signal(types, tname, sname):
    ns, el = types[tname]
    for s in el.findall("glib:signal", NS):
        if s.get("name") == sname:
            params = s.find("g:parameters", NS)
            args = [type_of(p, ns) for p in (params.findall("g:parameter", NS) if params is not None else [])]
            return args, type_of(s.find("g:return-value", NS), ns)
    return None


def matches(want, have):
    want_args, want_ret = want
    have_args, have_ret = have
    if want_ret != have_ret or len(want_args) != len(have_args):
        return False
    return all(w == h or (w == POINTER and h not in SCALARS) for w, h in zip(want_args, have_args))


def main(log, girdir, sources):
    types = gir_types(girdir)
    seen, failures = {}, []
    for line in open(log, encoding="utf-8"):
        parts = line.rstrip("\n").split("\t")
        if len(parts) != 5:
            continue
        seen.setdefault(tuple(parts), 0)
        seen[tuple(parts)] += 1
    rows = []
    for (tname, sname, shape, n, ret), count in sorted(seen.items()):
        if n == "-":
            failures.append(f"{tname}::{sname} ({shape}): GObject knows no such signal")
            continue
        if tname not in types:
            failures.append(f"{tname}::{sname} ({shape}): no GIR data for {tname}")
            continue
        have = signal(types, tname, sname)
        if have is None:
            failures.append(f"{tname}::{sname} ({shape}): not in the GIR data of {tname}")
            continue
        ok = matches(SHAPES[shape], have) and int(n) == len(have[0])
        rows.append(f"{'ok  ' if ok else 'FAIL'} {tname}::{sname}  {shape}  ({', '.join(have[0]) or 'no arguments'}) -> {have[1]}  ×{count}")
        if not ok:
            failures.append(f"{tname}::{sname}: {shape} takes {SHAPES[shape]}, GIR says {have}")
    # Every connection in the sources was reached.
    connected = set()
    call = re.compile(r'\b(on|onBool|onPointer)\(\s*[^,()"]+(?:\([^()]*\))?!?\s*,\s*"([^"]+)"')
    fixed = re.compile(r'\b(onStateSet|onPressed|onDrop|onQueryTooltip)\(')
    for name in sorted(os.listdir(sources)):
        if not name.endswith(".swift") or name == "Gtk.swift":
            continue
        text = open(os.path.join(sources, name), encoding="utf-8").read()
        for m in call.finditer(text):
            connected.add((m.group(2).split("::")[0], m.group(1), name))
        for m in fixed.finditer(text):
            connected.add((FIXED[m.group(1)], m.group(1), name))
    reached = {(s, shape) for (_, s, shape, _, _) in seen}
    for sname, shape, name in sorted(connected):
        if (sname, shape) not in reached:
            failures.append(f"{name}: {shape}(…, \"{sname}\") is never connected in the live test")
    print("\n".join(rows))
    print(f"check-signals: {len(rows)} signal connections checked against the GIR data, "
          f"{len({(s, h) for s, h, _ in connected})} kinds connected in the sources, {len(failures)} problems")
    for f in failures:
        print("FAIL: " + f)
    return 1 if failures or not rows else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:4]))
