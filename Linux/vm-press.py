#!/usr/bin/env python3
"""Presses a button of the open corn-control window over the accessibility bus, for Linux/vm-window.sh; run as the owner.

    vm-press.py NAME [SECONDS]     the button with the accessible name NAME, waiting for it up to SECONDS (20)

Exit 0 = pressed; 1 = no such button: prints the names of the ones there.
"""
import sys, time

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi


def walk(node, depth=0):
    if node is None or depth > 60:
        return
    yield node
    for i in range(node.get_child_count()):
        yield from walk(node.get_child_at_index(i), depth + 1)


def buttons():
    desktop = Atspi.get_desktop(0)
    for i in range(desktop.get_child_count()):
        app = desktop.get_child_at_index(i)
        try:
            with open(f"/proc/{app.get_process_id()}/comm") as f:
                if f.read().strip() != "corn-control":
                    continue
            app.clear_cache()
            for node in walk(app):
                if node.get_role_name() == "button" and node.get_state_set().contains(Atspi.StateType.SHOWING):
                    yield node
        except Exception:  # an application or a widget that went meanwhile
            continue


wanted, limit = sys.argv[1], float(sys.argv[2]) if len(sys.argv) > 2 else 20
end = time.time() + limit
while True:
    there = list(buttons())
    for button in there:
        if button.get_name() == wanted and button.do_action(0):
            sys.exit(0)
    if time.time() > end:
        print("the buttons there: " + ", ".join(repr(b.get_name()) for b in there))
        sys.exit(1)
    time.sleep(0.3)
