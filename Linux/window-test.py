"""Drives the real `corn-control` window over AT-SPI with real key presses and clicks (xdotool) against a dev daemon,
and checks each change with `cornctl`. Run by `Linux/window-test.sh` inside its container; synthetic data only."""

import datetime
import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi  # noqa: E402

BIN = os.environ["BIN"]
DEV = os.path.expanduser("~/dev")
SHOTS = "/shots" if os.path.isdir("/shots") else None
LOGS = {"daemon": "/tmp/daemon.log", "window": "/tmp/window.log"}
passed = 0
daemon = None
window = None


def ok(what):
    global passed
    passed += 1
    print(f"ok: {what}", flush=True)


def fail(what):
    print(f"FAIL: {what}", file=sys.stderr, flush=True)
    for name, path in LOGS.items():
        try:
            with open(path) as f:
                print(f"--- {name} log ---\n{f.read()[-3000:]}", file=sys.stderr)
        except OSError:
            pass
    try:
        root = application()
        if root is not None:
            root.clear_cache()
            print("--- AT-SPI tree (role: name, showing) ---", file=sys.stderr)
            for n in walk(root):
                print(f"{n.get_role_name()}: {n.get_name()!r}{'' if showing(n) else ' (hidden)'}", file=sys.stderr)
    except Exception as error:
        print(f"no AT-SPI tree: {error}", file=sys.stderr)
    shot("failure")
    sys.exit(1)


def run(*args, check=True):
    out = subprocess.run([str(a) for a in args], capture_output=True, text=True)
    if check and out.returncode != 0:
        fail(f"{' '.join(map(str, args))}: {out.stdout}{out.stderr}")
    return out


def cornctl(*args):
    return run(f"{BIN}/cornctl", "--dev", DEV, *args, check=False)


def until(predicate, what, timeout=10.0):
    end = time.time() + timeout
    while True:
        value = predicate()
        if value:
            return value
        if time.time() > end:
            fail(f"waited {timeout:.0f} s for {what}")
        time.sleep(0.1)


def shot(name):
    if SHOTS:
        run("import", "-window", "root", f"{SHOTS}/{name}.png", check=False)


# MARK: Daemon and window


def start_daemon(*arguments):
    global daemon
    os.makedirs(DEV, exist_ok=True)
    daemon = subprocess.Popen([f"{BIN}/corn-controld", "--dev", DEV, *map(str, arguments)], stdout=open(LOGS["daemon"], "a"), stderr=subprocess.STDOUT)
    until(lambda: cornctl("status").returncode == 0, "the dev daemon to answer")


def stop_daemon():
    daemon.terminate()
    daemon.wait(10)


def start_window(**env):
    global window
    window = subprocess.Popen([f"{BIN}/corn-control", "--dev", DEV], env={**os.environ, **env},
                              stdout=open(LOGS["window"], "a"), stderr=subprocess.STDOUT)
    started = time.time()
    until(lambda: find_now(lambda n: n.get_role_name() == "frame" and n.get_name() == "corn-control"), "the window over AT-SPI", 20)
    xid = until(lambda: run("xdotool", "search", "--onlyvisible", "--pid", window.pid, "--name", "corn-control", check=False).stdout.split(), "the X window")[0]
    run("xdotool", "windowmove", xid, 0, 0)
    run("xdotool", "windowsize", xid, 1366, 768)
    time.sleep(0.5)
    return time.time() - started


def window_origin():
    xid = run("xdotool", "search", "--onlyvisible", "--pid", window.pid, "--name", "corn-control").stdout.split()[0]
    geometry = dict(line.split("=") for line in run("xdotool", "getwindowgeometry", "--shell", xid).stdout.split())
    return int(geometry["X"]), int(geometry["Y"])


# MARK: AT-SPI


def application():
    desktop = Atspi.get_desktop(0)
    for i in range(desktop.get_child_count()):
        a = desktop.get_child_at_index(i)
        try:
            if a is not None and a.get_process_id() == window.pid:
                return a
        except Exception:  # an application that went away meanwhile
            continue
    return None


def walk(node, depth=0):
    if node is None or depth > 60:
        return
    yield node
    try:
        count = node.get_child_count()
    except Exception:
        return
    for i in range(count):
        try:
            child = node.get_child_at_index(i)
        except Exception:
            continue
        yield from walk(child, depth + 1)


def showing(node):
    try:
        return node.get_state_set().contains(Atspi.StateType.SHOWING)
    except Exception:
        return False


def enabled(node):
    return node.get_state_set().contains(Atspi.StateType.SENSITIVE)


def find_now(predicate, root=None):
    root = root or application()
    if root is None:
        return None
    root.clear_cache()
    for node in walk(root):
        try:
            if predicate(node):
                return node
        except Exception:
            continue
    return None


def find(name, role=None, root=None, timeout=10.0):
    return until(lambda: find_now(lambda n: n.get_name() == name and (role is None or n.get_role_name() == role) and showing(n), root),
                 f"{role or 'control'} named {name!r}", timeout)


def described(description, root=None, timeout=10.0):
    return until(lambda: find_now(lambda n: n.get_description() == description and showing(n), root),
                 f"a control described as {description!r}", timeout)


def gone(name, root=None, timeout=10.0):
    until(lambda: not find_now(lambda n: n.get_name() == name and showing(n), root), f"{name!r} to go", timeout)


def text(node):
    for n in walk(node):
        try:
            count = Atspi.Text.get_character_count(n)
            return Atspi.Text.get_text(n, 0, count)
        except Exception:
            continue
    return node.get_name()


def labels():
    """Every showing text in the window."""
    root = application()
    root.clear_cache()
    found = []
    for n in walk(root):
        try:  # a widget the window rebuilds meanwhile is gone from the bus: skip it
            if n.get_role_name() == "label" and showing(n):
                found.append(text(n))
        except Exception:
            continue
    return found


def press(node):
    """Activates a control as a click does: its first AT-SPI action, a real click for a toggle button (GTK offers it
    no action)."""
    if node.get_role_name() == "toggle button":
        click(node)
    else:
        Atspi.Action.do_action(node, 0)


def extents(node):
    return Atspi.Component.get_extents(node, Atspi.CoordType.WINDOW)


def reveal(node):
    """Scrolls the scroll pane around `node` (the mouse wheel over it) until `node` is inside it."""
    pane = node.get_parent()
    while pane is not None and pane.get_role_name() not in ("scroll pane", "frame"):
        pane = pane.get_parent()
    if pane is None or pane.get_role_name() != "scroll pane":
        return
    for _ in range(60):
        box, e = extents(pane), extents(node)
        if e.y >= box.y and e.y + e.height <= box.y + box.height:
            return
        x, y = window_origin()
        run("xdotool", "mousemove", x + box.x + box.width // 2, y + box.y + box.height // 2, "click", 5 if e.y > box.y else 4)
        time.sleep(0.05)


def center(node):
    e = Atspi.Component.get_extents(node, Atspi.CoordType.WINDOW)
    x, y = window_origin()
    return x + e.x + e.width // 2, y + e.y + e.height // 2


def click(node, button=1):
    reveal(node)
    x, y = center(node)
    run("xdotool", "mousemove", x, y, "click", button)


def in_view(node):
    """Whether `node` lies wholly inside the scroll pane around it (true without one)."""
    pane = node.get_parent()
    while pane is not None and pane.get_role_name() not in ("scroll pane", "frame"):
        pane = pane.get_parent()
    if pane is None or pane.get_role_name() != "scroll pane":
        return True
    box, e = extents(pane), extents(node)
    return e.height > 0 and box.y <= e.y and e.y + e.height <= box.y + box.height


def choice_keeps_focus(name, then, editor, what):
    """Clicks the choice row's button `name` for real, which rebuilds the form: the focus must be back on that button
    in the same turn of the main loop (no focus note but a dropped first grab), and the button must stay in view.
    AT-SPI doesn't always show a focused state on a control built anew, so the keyboard proves it: Tab and Space
    choose the next button, `then`, only from `name`; a click on `name` chooses it again."""

    def chosen(label):
        """The button `label`, once it shows as chosen (GTK gives a toggle button PRESSED), read afresh."""
        application().clear_cache()
        states = (Atspi.StateType.PRESSED, Atspi.StateType.CHECKED)
        return find_now(lambda n: n.get_name() == label and showing(n) and any(n.get_state_set().contains(s) for s in states),
                        editor)

    before = focus_notes()
    click(find(name, root=editor))
    button = until(lambda: chosen(name), f"{name!r} to be chosen after a click on it", 5)
    time.sleep(0.3)
    if not in_view(button):
        fail(f"{name!r} is out of view after the rebuild: {extents(button).y}+{extents(button).height}")
    key("Tab")
    key("space")
    until(lambda: chosen(then), f"Tab and Space after the click on {name!r} to choose {then!r} (the focus stayed on "
          f"{name!r}): {focus_lines()}", 5)
    notes = focus_notes()
    if any(notes[k] > before[k] for k in ("missed at once", "put back ahead of input", "missed ahead of input")):
        fail(f"the focus left the lock kind after a rebuild: {focus_lines()}")
    click(find(name, root=editor))
    until(lambda: chosen(name), f"{name!r} to be chosen again", 5)
    ok(f"{what}: a click on {name!r} keeps the focus on it, in view, through the rebuild")

def key(*keys):
    run("xdotool", "key", "--clearmodifiers", *keys)


def type_text(s):
    """Types `s` key by key. Letters the keyboard lacks (Polish ones) get more time each: xdotool maps a spare key to
    each, and a window that reads the key before the new map would miss the letter."""
    run("xdotool", "type", "--delay", "40" if s.isascii() else "150", s)
    time.sleep(0.3)


def focus(node):
    click(node)
    time.sleep(0.2)


def row_lines():
    return [line for line in labels() if line]


# MARK: Steps


def config(blocks, filters=None):
    """Imports `blocks` (and `filters`; without them the daemon keeps its filters)."""
    path = os.path.expanduser("~/config.json")
    data = {"version": 1, "blocks": blocks}
    if filters is not None:
        data["filters"] = filters
    with open(path, "w") as f:
        json.dump(data, f)
    out = cornctl("import", "--from", path)
    if out.returncode != 0:
        fail(f"import: {out.stdout}{out.stderr}")


def block_json(n, name, **fields):
    block = {"id": f"00000000-0000-4000-8000-00000000000{n}", "name": name, "enabled": True, "mode": "continuous",
             "web": [], "exceptions": [], "apps": [], "segments": [], "continuousBreak": {"none": {}}, "lock": {"none": {}}}
    block.update(fields)
    return block


def filter_json(n, name, **fields):
    f = {"id": f"00000000-0000-4000-9000-00000000000{n}", "name": name, "enabled": True, "sources": [], "allowlist": [],
         "extraDomains": [], "lock": {"none": {}}}
    f.update(fields)
    return f


def unlock_dialog(name):
    press(find(f"Unlock {name}", root=find_now(lambda n: n.get_role_name() == "frame")))
    dialog = find(f"Unlock {name}", role="dialog")
    entry = find("Typed text", root=dialog)
    challenge = until(lambda: text(described("Text to type", root=dialog)).strip(), "the challenge text")
    return dialog, entry, challenge


def close_dialog(dialog):
    key("Escape")
    until(lambda: not showing(dialog) or not find_now(lambda n: n.get_role_name() == "dialog" and showing(n)), "the dialog to close")
    time.sleep(0.3)


def answer(dialog):
    node = find_now(lambda n: n.get_description() == "Answer" and showing(n), dialog)
    return text(node) if node else ""


def control(name, root=None, timeout=10.0):
    """A showing control named `name` that isn't a label (a switch's label carries the switch's name too)."""
    return until(lambda: find_now(lambda n: n.get_name() == name and n.get_role_name() != "label" and showing(n), root),
                 f"a control named {name!r}", timeout)


def says(prefix):
    return [line for line in labels() if line.startswith(prefix)]


def editor_answer(editor):
    node = find_now(lambda n: n.get_description() == "The daemon's answer" and showing(n) and text(n), editor)
    return text(node) if node else None


def no_dialog():
    return not find_now(lambda n: n.get_role_name() in ("dialog", "alert") and showing(n))


def paste_route(name, route):
    """Opens the unlock dialog, tries `route`, and checks nothing went in and the paste was refused."""
    dialog, entry, challenge = unlock_dialog("Focus")
    run("bash", "-c", f"printf %s {challenge} | xclip -selection clipboard -i >/dev/null 2>&1; printf %s {challenge} | xclip -selection primary -i >/dev/null 2>&1")
    focus(entry)
    route(entry, dialog)
    time.sleep(0.8)
    got = text(entry)
    if got:
        fail(f"{name}: the field took {got!r}")
    said = answer(dialog)
    if said != "Pasting is disabled; type the text.":
        fail(f"{name}: the dialog said {said!r}")
    close_dialog(dialog)
    ok(f"{name} is refused")


def main():
    start_daemon()
    seconds = start_window()
    ok(f"the window opens ({seconds:.1f} s) and shows the empty list")
    find("No blocks")
    agent = until(lambda: [line for line in labels() if line.startswith("The agent isn't reporting use")], "the agent line")
    ok(f"the agent line shows: {agent[0][:60]}…")

    # Keyboard: Ctrl+N opens the editor, Escape closes it.
    focus(find("New Block"))
    key("Escape")
    key("ctrl+n")
    find("New Block", role="dialog")
    key("Escape")
    until(lambda: not find_now(lambda n: n.get_role_name() == "dialog" and showing(n)), "the editor to close")
    ok("Ctrl+N opens the editor and Escape closes it")

    # Create a block.
    press(find("New Block", role="button"))
    editor = find("New Block", role="dialog")
    focus(control("Name", root=editor))
    type_text("Focus")
    focus(find("Sites to add", root=editor))
    type_text("example.test")
    press(find("Add sites", root=editor))
    find("example.test", root=editor)
    press(find("Create", root=editor))
    until(lambda: not find_now(lambda n: n.get_role_name() == "dialog" and showing(n)), "the editor to close")
    listed = until(lambda: "example.test" in cornctl("list").stdout and cornctl("list").stdout, "cornctl to list the new block")
    if "Focus" not in listed:
        fail(f"cornctl list: {listed}")
    find("Switch Focus")
    ok("a block is created in the window, and cornctl lists it")

    # A Polish name typed key by key.
    press(find("New Block", role="button"))
    editor = find("New Block", role="dialog")
    focus(control("Name", root=editor))
    type_text("Gęś żółć")
    press(find("Create", root=editor))
    until(lambda: "Gęś żółć" in cornctl("list").stdout, "cornctl to list the Polish name")
    ok("Polish letters are typed into a name")
    script_app_asks()

    # Edit it: one more site and a random-text lock.
    press(find("Edit Focus"))
    editor = find("Edit Block", role="dialog")
    focus(find("Sites to add", root=editor))
    type_text("second.test")
    press(find("Add sites", root=editor))
    find("Remove site second.test", root=editor)
    time.sleep(0.5)  # the form is rebuilt for the new row; look up the toggle in the new one
    choice_keeps_focus("Lock: Random text", "Lock: Delay", editor, "the block editor")
    length = find("Text length", root=editor)
    focus(length)
    key("ctrl+a")
    type_text("12")
    press(find("Save", root=editor))
    until(lambda: not find_now(lambda n: n.get_role_name() == "dialog" and showing(n)), "the editor to close")
    listed = until(lambda: "random text 12" in cornctl("list").stdout and cornctl("list").stdout, "cornctl to list the lock")
    if "second.test" not in listed:
        fail(f"cornctl list after the edit: {listed}")
    ok("the block is edited and locked with random text, as cornctl lists it")

    # Locked and on: the switch can't turn it off; the editor offers only stricter edits.
    switch = until(lambda: (lambda s: s if not enabled(s) else None)(find("Switch Focus")), "the switch to lock")
    press(find("Edit Focus"))
    editor = find("Edit Block", role="dialog")
    if enabled(find("Remove site example.test", root=editor)) or enabled(find("Delete Block", root=editor)):
        fail("a locked block offers a loosening edit")
    if not [line for line in labels() if line.startswith("Locked — you can only make this block stricter")]:
        fail("the editor doesn't say the block is locked")
    key("Escape")
    until(lambda: not find_now(lambda n: n.get_role_name() == "dialog" and showing(n)), "the editor to close")
    ok("a locked block can't be switched off or loosened in the window")

    # Every paste route into the challenge field is refused.
    paste_route("Ctrl+V", lambda entry, dialog: key("ctrl+v"))
    paste_route("Shift+Insert", lambda entry, dialog: key("shift+Insert"))
    paste_route("a middle click", lambda entry, dialog: click(entry, 2))

    def context_menu(entry, dialog):
        # GTK doesn't put the context menu's items on the accessibility bus. The menu opens with its first item that
        # can be used, Paste, selected (Cut, Copy, Delete and Select All are off in an empty field): Return takes it.
        # Had it taken another item, the check below would see no refusal.
        click(entry, 3)
        time.sleep(0.8)
        shot("context-menu")
        key("Return")

    paste_route("the context menu's Paste", context_menu)

    def drag(entry, dialog):
        source = subprocess.Popen(["python3", "-I", "/src/Linux/window-test-drag.py"], stdout=subprocess.PIPE, text=True)
        try:
            xid = until(lambda: run("xdotool", "search", "--name", "corn-control drag source", check=False).stdout.split(), "the drag source")[0]
            run("xdotool", "windowmove", xid, 1100, 660)
            time.sleep(0.8)
            x, y = center(entry)
            run("xdotool", "mousemove", 1160, 690, "mousedown", 1)
            for step in range(1, 21):
                run("xdotool", "mousemove", 1160 + (x - 1160) * step // 20, 690 + (y - 690) * step // 20)
                time.sleep(0.05)
            time.sleep(0.3)
            run("xdotool", "mouseup", 1)
            time.sleep(0.5)
        finally:
            source.terminate()
            source.wait(5)

    paste_route("drag and drop", drag)

    # Typed: a wrong text with Polish letters goes in key by key and is refused; the right one unlocks.
    dialog, entry, challenge = unlock_dialog("Focus")
    focus(entry)
    type_text("zażółć")
    # The last key may still be on its way on a busy machine.
    end = time.time() + 5
    while text(entry) != "zażółć" and time.time() < end:
        time.sleep(0.1)
    if text(entry) != "zażółć":
        fail(f"typed Polish letters read {text(entry)!r}")
    key("Return")
    refused = until(lambda: (lambda said: said if said.startswith("Refused") else None)(answer(dialog)), "the refusal")
    if text(entry):
        fail("the field wasn't cleared after a wrong entry")
    if "unlocked" in cornctl("status").stdout:
        fail("a wrong text unlocked the block")
    ok(f"a wrong text is refused ({refused}) and Polish letters are typed")
    challenge = text(described("Text to type", root=dialog)).strip()
    focus(entry)
    type_text(challenge)
    press(find("Unlock", role="button", root=dialog))
    until(lambda: "unlocked" in cornctl("status").stdout, "cornctl to show the block unlocked")
    until(lambda: not answer(dialog).startswith("Refused") and answer(dialog), "the dialog's answer")
    close_dialog(dialog)
    find("Lock Focus again")
    ok("the block is unlocked by typing the text, as cornctl shows")

    # Lock again from the list.
    press(find("Lock Focus again"))
    until(lambda: "unlocked" not in cornctl("status").stdout, "cornctl to show the block locked again")
    find("Unlock Focus")
    ok("Lock again locks it, as cornctl shows")

    # A save on its way: the form takes no input; a failed answer gives it back with the draft. The daemon is
    # stopped, so the save waits until the window's request times out.
    press(find("New Block", role="button"))
    editor = find("New Block", role="dialog")
    focus(control("Name", root=editor))
    type_text("Pending")
    daemon.send_signal(signal.SIGSTOP)
    time.sleep(0.5)
    press(find("Create", root=editor))
    time.sleep(0.3)
    if enabled(find("Create", root=editor)):
        fail("Create stayed on while the save was on its way")
    focus(control("Name", root=editor))
    type_text("X")
    if text(control("Name", root=editor)) != "Pending":
        fail(f"the form took input while the save was on its way: {text(control('Name', root=editor))!r}")
    said = until(lambda: editor_answer(editor), "the failed save's answer", 30)
    key("End")
    type_text("!")
    if text(control("Name", root=editor)) != "Pending!":
        fail(f"after the failed save the name reads {text(control('Name', root=editor))!r}, not 'Pending!' (the draft, typed on)")
    ok(f"the form takes no input while a save is on its way; a failed answer ({said[:50]}) gives the draft back")

    # Escape on a changed draft asks; Discard throws it away.
    key("Escape")
    press(find("Discard", role="button", root=find("Discard changes?", role="alert")))
    until(no_dialog, "the editor to close")

    # The daemon goes away and comes back: the window says so and recovers by itself.
    daemon.kill()
    daemon.wait(10)
    until(lambda: [line for line in labels() if "can't be reached" in line], "the window to say the daemon is gone")
    start_daemon()
    until(lambda: not [line for line in labels() if "can't be reached" in line], "the window to recover")
    if "Pending" in cornctl("list").stdout:
        fail("the save that timed out was taken")
    ok("the window says when the daemon is gone and recovers by itself")

    editor_draft()

    # Unlock again and delete it, confirmed.
    dialog, entry, challenge = unlock_dialog("Focus")
    focus(entry)
    type_text(challenge)
    key("Return")
    until(lambda: "unlocked" in cornctl("status").stdout, "the second unlock")
    close_dialog(dialog)
    press(find("Edit Focus"))
    editor = find("Edit Block", role="dialog")
    delete = until(lambda: (lambda d: d if enabled(d) else None)(find("Delete Block", root=editor)), "Delete to be offered")
    press(delete)
    press(find("Delete", role="button", root=find("Delete Focus?", role="alert")))
    until(lambda: "Focus" not in cornctl("list").stdout.replace("Gęś żółć", ""), "cornctl to list no Focus")
    gone("Switch Focus")
    ok("the block is deleted after a confirmation, as cornctl shows")

    not_browsers()
    segment_focus()
    filters()
    statistics()
    import_from_mac()
    browser_switch()

    # One instance: a second launch raises the first and ends.
    second = subprocess.Popen([f"{BIN}/corn-control", "--dev", DEV], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        second.wait(10)
    except subprocess.TimeoutExpired:
        second.kill()
        fail("a second launch kept running")
    if window.poll() is not None:
        fail("the first window ended")
    ok("a second launch hands over to the first window and ends")

    screenshots()
    uninstall()

    # Closing the window with an editor's changes unsaved asks as Cancel does; Discard closes it and the process ends.
    press(find("New Block", role="button"))
    editor = find("New Block", role="dialog")
    focus(control("Name", root=editor))
    type_text("Unsaved")
    key("ctrl+w")
    press(find("Keep Editing", role="button", root=find("Discard changes?", role="alert")))
    until(lambda: not find_now(lambda n: n.get_role_name() == "alert" and showing(n)), "the question to go")
    if window.poll() is not None or text(control("Name", root=editor)) != "Unsaved":
        fail("Keep Editing didn't keep the window and the editor's draft")
    key("ctrl+w")
    press(find("Discard", role="button", root=find("Discard changes?", role="alert")))
    try:
        window.wait(10)
    except subprocess.TimeoutExpired:
        fail("the process kept running after its window closed")
    if "Unsaved" in cornctl("list").stdout:
        fail("a discarded draft was saved")
    ok("closing the window with unsaved changes asks first; Discard closes it and the process ends")
    stop_daemon()
    print(f"note: the window's focus notes over the run: {focus_notes()}: {focus_lines()}", flush=True)
    print(f"window test: {passed} checks passed", flush=True)


def focus_notes():
    """How often the window noted a focus that didn't stay through a rebuild of an editor's form: the first grab
    dropped, not taken at once at all, put back ahead of input, not taken then either."""
    try:
        with open(LOGS["window"]) as f:
            lines = f.read().splitlines()
    except OSError:
        lines = []
    kinds = {"first grab dropped": "dropped the first grab", "missed at once": "didn't take the focus at once",
             "put back ahead of input": "is put back ahead of input",
             "missed ahead of input": "ahead of input either"}
    return {kind: sum(marker in line for line in lines) for kind, marker in kinds.items()}


def focus_lines():
    """The window's `focus:` notes, each with how often it came."""
    try:
        with open(LOGS["window"]) as f:
            lines = [line.strip() for line in f if "corn-control: focus:" in line]
    except OSError:
        lines = []
    return "; ".join(f"{lines.count(line)}× {line.removeprefix('corn-control: focus: ')}" for line in sorted(set(lines))) or "none"


def flips(rounds):
    """The editor's live lock-flip step (`editor_draft`) `rounds` times on a seeded locked block, each round's result
    and the window's focus notes printed; a failed round starts the window anew. Exits 1 when any round failed."""
    start_daemon()
    config([block_json(1, "Focus", web=["example.test"],
                       lock={"randomText": {"length": 8, "kind": "characters", "hidden": False, "clearOnError": True}})])
    start_window()
    find("Switch Focus")
    failed = 0
    for n in range(1, rounds + 1):
        before = focus_notes()
        started = time.time()
        try:
            editor_draft()
            result = "passed"
        except SystemExit:
            failed += 1
            result = "FAILED"
            window.kill()
            window.wait(10)
            start_window()
            if "unlocked" in cornctl("status").stdout:
                cornctl("lock", "Focus")
        after = focus_notes()
        print(f"flip round {n}/{rounds}: {result} in {time.time() - started:.0f} s; focus notes "
              f"{ {k: after[k] - before[k] for k in after} }", flush=True)
    print(f"flip rounds: {rounds - failed} passed, {failed} failed; focus notes over all rounds: {focus_notes()}: {focus_lines()}",
          flush=True)
    stop_daemon()
    sys.exit(1 if failed else 0)


def section(n, name):
    """Shows section `n` (Ctrl+1, Ctrl+2, Ctrl+3) and checks its tab is the one selected."""
    key(f"ctrl+{n}")
    until(lambda: find_now(lambda t: t.get_name() == name and t.get_role_name() in ("toggle button", "page tab", "radio button")
                           and t.get_state_set().contains(Atspi.StateType.CHECKED if t.get_role_name() != "page tab" else Atspi.StateType.SELECTED)),
          f"the {name} section")
    time.sleep(0.3)


def filters():
    """Create, edit, lock, refuse, unlock and delete a filter in the Filters section, each step checked with cornctl."""
    section(2, "Filters")
    ok("Ctrl+2 shows the Filters section")
    press(find("New Filter", role="button"))
    editor = find("New Filter", role="dialog")
    focus(control("Name", root=editor))
    type_text("Ads")
    focus(find("Extra domains to add", root=editor))
    type_text("ads.test")
    press(find("Add extra domains", root=editor))
    find("Remove extra domain ads.test", root=editor)
    time.sleep(0.5)
    press(find("Create", root=editor))
    until(no_dialog, "the filter editor to close")
    listed = until(lambda: (lambda out: out if "Ads: on" in out else None)(cornctl("filters").stdout), "cornctl to list the new filter")
    if "extra domains: ads.test" not in listed:
        fail(f"cornctl filters: {listed}")
    find("Switch Ads")
    ok("a filter is created in the window, and cornctl lists it")

    # Edit: an allowed domain and a random-text lock.
    press(find("Edit Ads"))
    editor = find("Edit Filter", role="dialog")
    focus(find("Allowed domains to add", root=editor))
    type_text("ok.test")
    press(find("Add allowed domains", root=editor))
    find("Remove allowed domain ok.test", root=editor)
    time.sleep(0.5)
    choice_keeps_focus("Lock: Random text", "Lock: Delay", editor, "the filter editor")
    focus(find("Text length", root=editor))
    key("ctrl+a")
    type_text("12")
    press(find("Save", root=editor))
    until(no_dialog, "the filter editor to close")
    until(lambda: "Ads: on · locked" in cornctl("filters").stdout, "cornctl to list the filter locked")
    find("Unlock Ads")
    # Allowing a domain loosens the filter: the daemon holds it back, and the row says when it applies.
    waiting = until(lambda: says("Loosening change applies at"), "the row to show the waiting loosening change")
    if "random text 12 characters" not in " ".join(says("0 lists · 1 allowed · 1 extra domain")):
        fail(f"the filter's summary doesn't show the edit: {labels()}")
    ok(f"the filter is edited and locked with random text, as cornctl lists it; the row says {waiting[0]!r}")

    # Locked: the switch can't turn it off; the editor offers only stricter edits.
    until(lambda: (lambda s: s if not enabled(s) else None)(find("Switch Ads")), "the filter's switch to lock")
    press(find("Edit Ads"))
    editor = find("Edit Filter", role="dialog")
    if enabled(find("Remove extra domain ads.test", root=editor)):
        fail("a locked filter offers removing an extra domain")
    if not says("Locked — you can only make this filter stricter"):
        fail("the filter editor doesn't say the filter is locked")
    if enabled(find("Allowed domains to add", root=editor)):
        fail("a locked filter takes a new allowed domain")
    key("Escape")
    until(no_dialog, "the filter editor to close")
    ok("a locked filter can't be switched off or loosened in the window")

    # A wrong text is refused; the right one unlocks.
    dialog, entry, challenge = unlock_dialog("Ads")
    focus(entry)
    type_text("wrong text")
    key("Return")
    refused = until(lambda: (lambda said: said if said.startswith("Refused") else None)(answer(dialog)), "the filter unlock's refusal")
    if "unlocked" in cornctl("filters").stdout:
        fail("a wrong text unlocked the filter")
    ok(f"a wrong text is refused for the filter ({refused})")
    challenge = text(described("Text to type", root=dialog)).strip()
    focus(entry)
    type_text(challenge)
    key("Return")
    until(lambda: "unlocked" in cornctl("filters").stdout, "cornctl to show the filter unlocked")
    close_dialog(dialog)
    find("Lock Ads again")
    ok("the filter is unlocked by typing the text, as cornctl shows")

    # Off, then deleted after a confirmation.
    press(until(lambda: (lambda s: s if enabled(s) else None)(find("Switch Ads")), "the filter's switch to be offered"))
    until(lambda: "Ads: off" in cornctl("filters").stdout, "cornctl to show the filter off")
    press(find("Edit Ads"))
    editor = find("Edit Filter", role="dialog")
    press(until(lambda: (lambda d: d if enabled(d) else None)(find("Delete Filter", root=editor)), "Delete Filter to be offered"))
    press(find("Delete", role="button", root=find("Delete Ads?", role="alert")))
    until(lambda: "Ads:" not in cornctl("filters").stdout, "cornctl to list no Ads")
    gone("Switch Ads")
    ok("the filter is switched off and deleted after a confirmation, as cornctl shows")
    section(1, "Blocks")


def script_app_asks():
    """An entry started by a script that isn't one of the few known apps' adds no rule, even when the script only
    `exec`s a program of its own: the chooser marks it, and choosing it says that a rule would close nothing and offers
    a running app or the executable."""
    home = os.path.expanduser("~")
    os.makedirs(f"{home}/scriptapp", exist_ok=True)
    shutil.copy("/usr/bin/true", f"{home}/scriptapp/scriptapp")
    script = f"{home}/.local/bin/corn-scriptapp"
    os.makedirs(os.path.dirname(script), exist_ok=True)
    with open(script, "w") as f:
        f.write(f'#!/bin/sh\nexec {home}/scriptapp/scriptapp "$@"\n')
    os.chmod(script, 0o755)
    apps = os.path.expanduser("~/.local/share/applications")
    os.makedirs(apps, exist_ok=True)
    with open(f"{apps}/corn-scriptapp.desktop", "w") as f:
        f.write(f"[Desktop Entry]\nType=Application\nName=Script App\nExec={script} %U\n")
    press(find("Edit Gęś żółć"))
    editor = find("Edit Block", role="dialog")
    press(find("Add App", role="button", root=editor))
    chooser = find("Add App", role="dialog")
    focus(find("Search apps", root=chooser))
    type_text("Script App")
    row = find("Script App", role="list item", root=chooser)
    caption = f"{script}: a rule would close nothing, "
    if not [line for line in labels() if line.startswith(caption)]:
        fail(f"the chooser doesn't mark the script's entry: {[line for line in labels() if 'corn-scriptapp' in line]}")
    click(row)
    problem = until(lambda: says("Script App starts through a script, so a rule for it would close nothing"),
                    "the editor to say the script's rule would close nothing")
    if "Add Running App" not in problem[0]:
        fail(f"the editor doesn't offer a running app: {problem[0]}")
    if find_now(lambda n: (n.get_name() or "").startswith("Remove app") and showing(n), editor):
        fail("the script's entry added a rule")
    key("Escape")
    until(lambda: not find_now(lambda n: n.get_role_name() == "dialog" and showing(n)), "the editor to close")
    if "scriptapp" in cornctl("list").stdout:
        fail(f"cornctl lists a rule for the script app: {cornctl('list').stdout}")
    ok("an app started by a script it doesn't know adds no rule: the chooser and the editor say so and offer the rest")


def not_browsers():
    """Add a typed entry and an app chosen from the installed ones to the not-a-browser list, then remove them."""
    apps = os.path.expanduser("~/.local/share/applications")
    os.makedirs(apps, exist_ok=True)
    with open(f"{apps}/example-viewer.desktop", "w") as f:
        f.write("[Desktop Entry]\nType=Application\nName=Example Viewer\nExec=/usr/bin/true %U\nIcon=image-x-generic\n")
    press(find("Not Browsers", role="button"))
    dialog = find("Not Browsers", role="dialog")
    focus(find("App to add", root=dialog))
    type_text("/opt/example/tool")
    press(find("Add typed app", root=dialog))
    until(lambda: "/opt/example/tool" in cornctl("not-browsers").stdout, "cornctl to list the typed entry")
    find("Remove /opt/example/tool", root=dialog)
    if text(find("App to add", root=dialog)):
        fail("the field kept the entry that was added")
    ok("a typed app is added to the not-a-browser list, as cornctl lists it")

    press(find("Choose an installed app", root=dialog))
    chooser = find("Choose App", role="dialog")
    focus(find("Search apps", root=chooser))
    type_text("Example Viewer")
    row = find("Example Viewer", role="list item", root=chooser)
    click(row)
    real = os.path.realpath("/usr/bin/true")
    until(lambda: real in cornctl("not-browsers").stdout, "cornctl to list the chosen app's executable")
    item = find(f"Remove {real}", root=dialog)
    if not [line for line in labels() if line == "Example Viewer"]:
        fail("the chosen app's entry doesn't name the app")
    ok(f"an installed app is chosen and stored as its executable ({real}), as cornctl lists it")

    press(item)
    until(lambda: real not in cornctl("not-browsers").stdout, "cornctl to drop the chosen app")
    press(find("Remove /opt/example/tool", root=dialog))
    until(lambda: "no apps are marked" in cornctl("not-browsers").stdout, "cornctl to list no not-browsers")
    find("No apps are on the list.", root=dialog)
    close_dialog(dialog)
    ok("both entries are removed from the not-a-browser list, as cornctl shows")


def menu(mnemonic, title):
    """Opens the main menu with F10 and chooses an item by its underlined letter (GTK keeps a menu's items off the
    accessibility bus); returns the dialog named `title`."""
    key("76")  # F10 by its key code: by name xdotool presses Alt with it on this keyboard map
    time.sleep(0.5)
    shot("menu")
    key(mnemonic)
    return find(title, role="dialog")


def choose_file(name, dialog):
    """Picks the file `name` of the home folder in GTK's file chooser, a window of its own."""
    press(find("Choose File", root=dialog))
    title = "Choose a configuration file"

    def chooser():
        return run("xdotool", "search", "--onlyvisible", "--name", title, check=False).stdout.split()

    until(chooser, "the file chooser")
    time.sleep(0.5)
    click(find("Home", role="label"))
    click(find(name, role="label"))
    time.sleep(0.3)
    press(find("Open", role="button"))
    until(lambda: not chooser(), "the file chooser to close")


def import_from_mac():
    """A file from a Mac: refused while a block is locked, then imported, and the app its rule stands for chosen, in the
    import dialog and in the editor."""
    apps = os.path.expanduser("~/.local/share/applications")
    os.makedirs(apps, exist_ok=True)
    with open(f"{apps}/example-viewer.desktop", "w") as f:
        f.write("[Desktop Entry]\nType=Application\nName=Example Viewer\nExec=/usr/bin/true %U\nIcon=image-x-generic\n")
    program = os.path.realpath("/usr/bin/true")
    # What was set up before is put back for the steps that follow.
    stop_daemon()
    os.rename(DEV, f"{DEV}-before")
    start_daemon()
    config([block_json(6, "Guarded", web=["guarded.test"], lock={"delay": {"minutes": 60}})], filters=[filter_json(6, "Extra")])
    chat = {"bundle": {"id": "com.example.chat", "path": "/Applications/Example Chat.app"}}
    path = os.path.expanduser("~/mac.json")
    with open(path, "w") as f:
        json.dump({"version": 1, "blocks": [block_json(7, "From Mac", web=["mac.test"], apps=[chat], lock={"delay": {"minutes": 60}})],
                   "filters": [filter_json(7, "Mac Filter", extraDomains=["ads.test"])], "notBrowsers": ["com.example.viewer"]}, f)

    dialog = menu("i", "Import Configuration")
    if enabled(find("Import", role="button", root=dialog)):
        fail("Import is on before a file is chosen")
    choose_file("mac.json", dialog)
    refused = until(lambda: says("Refused: "), "the daemon to refuse the import over a locked block")
    if "Guarded" not in refused[0] or enabled(find("Import", role="button", root=dialog)) or "From Mac" in cornctl("list").stdout:
        fail(f"the import over a locked block: {refused[0]}")
    press(find("Close", role="button", root=dialog))  # the file chooser took the keyboard focus, which no window manager gives back
    until(no_dialog, "the dialog to close")
    ok(f"an import that would remove a locked block is refused in the window: {refused[0]}")

    stop_daemon()
    shutil.rmtree(DEV)
    start_daemon()
    find("No blocks")
    dialog = menu("i", "Import Configuration")
    notes = os.path.expanduser("~/notes.json")
    with open(notes, "w") as f:
        f.write("not a configuration")
    choose_file("notes.json", dialog)
    until(lambda: says("notes.json can't be imported: "), "the window to say the file is no configuration")
    choose_file("mac.json", dialog)
    until(lambda: says("Blocks: 1 (new: From Mac)."), "the summary")
    if not says("2 app entries of another system do nothing here") or not says("DNS isn't filtered on this computer: Mac Filter is on"):
        fail(f"the summary: {row_lines()}")
    if "From Mac" in cornctl("list").stdout:
        fail("the file was imported before Import was pressed")
    button = until(lambda: (lambda b: b if enabled(b) else None)(find("Import", role="button", root=dialog)), "Import to be offered")
    shot("import-summary")
    press(button)
    until(lambda: says("Imported mac.json."), "the import")
    if "From Mac" not in cornctl("list").stdout or "com.example.viewer" not in cornctl("not-browsers").stdout:
        fail(f"cornctl list: {cornctl('list').stdout}")
    press(until(lambda: find_now(lambda n: (n.get_name() or "").startswith("Choose the app for ") and n.get_name().endswith(" in From Mac"), dialog),
                "the rule's Choose App"))
    chooser = find("Choose App", role="dialog")
    focus(find("Search apps", root=chooser))
    type_text("Example Viewer")
    click(find("Example Viewer", role="list item", root=chooser))
    until(lambda: says("From Mac: Example Viewer added"), "the chosen app beside the rule")
    rules = json.loads(cornctl("export").stdout)["blocks"][0]["apps"]
    if rules != [chat, {"binary": {"path": program}}]:
        fail(f"the block's app rules: {rules}")
    shot("import-done")
    close_dialog(dialog)
    ok("a file from a Mac is read, summed up and imported; its app rule is kept and the app chosen here is added beside it")

    # The same offer in the editor and in the not-a-browser list, where the locked block has the daemon refuse it.
    press(find("Edit From Mac"))
    editor = find("Edit Block", role="dialog")
    press(until(lambda: find_now(lambda n: (n.get_name() or "").startswith("Choose the app for "), editor), "the editor's Choose App"))
    press(find("Close", role="button", root=find("Choose App", role="dialog")))
    gone("Choose App")
    press(find("Cancel", root=editor))
    until(no_dialog, "the editor to close")
    press(find("Not Browsers", role="button"))
    dialog = find("Not Browsers", role="dialog")
    press(find("Choose the app for com.example.viewer", root=dialog))
    chooser = find("Choose App", role="dialog")
    focus(find("Search apps", root=chooser))
    type_text("Example Viewer")
    click(find("Example Viewer", role="list item", root=chooser))
    until(lambda: says("Refused: "), "the refusal of a not-a-browser entry")
    close_dialog(dialog)
    ok("the editor and the not-a-browser list offer the app too; a locked block refuses the entry, as the daemon words it")

    stop_daemon()
    shutil.rmtree(DEV)
    os.rename(f"{DEV}-before", DEV)
    start_daemon()
    until(lambda: not find_now(lambda n: n.get_name() == "Switch From Mac" and showing(n)), "the window to show what was there before")


def report(browsers):
    """A usage report to the daemon as the agent sends it, with `browsers` as the ones it sees."""
    now = time.time() - 978307200  # Foundation's dates count from 2001
    body = json.dumps({"reportUsage": {"_0": {"seconds": [], "at": now, "enforcing": True, "browsers": [], "seen": browsers}}}).encode()
    with socket.socket(socket.AF_UNIX) as s:
        s.connect(f"{DEV}/daemon.sock")
        s.sendall(struct.pack(">I", len(body)) + body)
        size = struct.unpack(">I", s.recv(4, socket.MSG_WAITALL))[0]
        answer = json.loads(s.recv(size, socket.MSG_WAITALL))
    if "snapshot" not in answer:
        fail(f"the daemon's answer to the report: {answer}")


def browser_switch():
    """A browser the agent reports unreadable for want of its start switch: one click adds the line to the user's file,
    another takes it out; Ardia, which has no such file, gets the commands to copy. `window-test.sh` puts programs that
    only wait where the two browsers' packages put theirs."""
    why = "unreadable: started without --force-renderer-accessibility"
    running = [subprocess.Popen([p, "-c", "read line"], stdin=subprocess.PIPE) for p in ("/usr/lib/chromium/chromium", "/usr/lib/ardia/ardia")]
    flags = os.path.expanduser("~/.config/chromium-flags.conf")
    os.makedirs(os.path.dirname(flags), exist_ok=True)
    before = "# mine\n--ozone-platform=wayland"
    with open(flags, "w") as f:
        f.write(before)
    try:
        report([{"name": name, "pid": p.pid, "reading": why, "unreadable": True} for name, p in zip(("chromium", "ardia"), running)])
        until(lambda: says("Chromium and Ardia can't be read: they were started without"), "the line about the browsers")
        press(find("Fix…", role="button"))
        dialog = find("Browsers", role="dialog")
        steps = until(lambda: says("mkdir -p ~/.local/share/applications"), "the commands for Ardia")[0]
        press(find("Copy the steps for Ardia", root=dialog))
        until(lambda: run("xclip", "-selection", "clipboard", "-o", check=False).stdout == steps, "the commands in the clipboard")
        if open(flags).read() != before:
            fail("the file was changed without a click")
        shot("browsers")
        press(find("Add the switch for Chromium", root=dialog))
        until(lambda: says(f"The switch is in {flags}."), "the window to say the switch is in the file")
        if open(flags).read() != before + "\n--force-renderer-accessibility\n":
            fail(f"the file after Add: {open(flags).read()!r}")
        if not says(f"{flags} starts Chromium with the switch. Undo takes its line out, also one you wrote yourself."):
            fail("the dialog doesn't say what Undo takes out")
        press(find("Take the switch for Chromium out", root=dialog))
        find("Add the switch for Chromium", root=dialog)
        if open(flags).read() != before + "\n":
            fail(f"the file after Undo: {open(flags).read()!r}")
        close_dialog(dialog)
        report([])
        until(lambda: not says("Chromium and Ardia can't be read"), "the line to go")
        menu("b", "Browsers")
        find("No running browser lacks it.")
        close_dialog(find("Browsers", role="dialog"))
        ok("the switch of an unreadable browser is added to the user's file by a click and taken out by another; Ardia gets commands")
    finally:
        for p in running:
            p.kill()
            p.wait()


def uninstall():
    """Refused under a locked block, waiting out Protection's cooldown, cancelled, done, and set up again."""
    protection = filter_json(8, "Shield", resolver={"upstream": "example", "bootstrap": ["192.0.2.1"], "safeSearch": False})

    def fresh(block, *arguments):
        stop_daemon()
        shutil.rmtree(DEV)
        start_daemon(*arguments)
        config([block], filters=[protection])
        find(f"Switch {block['name']}")
        return menu("u", "Uninstall corn-control")

    def press_uninstall(dialog):
        """Once it is on: the window may still show the last daemon's Held for a moment."""
        press(until(lambda: find_now(lambda n: n.get_name() == "Uninstall" and n.get_role_name() == "button" and showing(n) and enabled(n), dialog),
                    "Uninstall to be on"))

    dialog = fresh(block_json(8, "Held", web=["held.test"], lock={"delay": {"minutes": 60}}))
    why = until(lambda: says("Not possible now: Held is active and locked"), "the refusal")[0]
    if enabled(find("Uninstall", role="button", root=dialog)):
        fail("Uninstall is offered while a locked block is active")
    close_dialog(dialog)
    ok(f"uninstalling is off while a locked block is active: {why}")

    dialog = fresh(block_json(8, "Held", web=["held.test"]))
    press_uninstall(dialog)
    until(lambda: says("Protection goes away at "), "the cooldown")
    shot("uninstall-waiting")
    press(find("Cancel Uninstalling", root=dialog))
    until(lambda: says("uninstalling cancelled"), "the cancelled uninstall")
    find("Uninstall", role="button", root=dialog)
    if "held.test" not in cornctl("list").stdout or "uninstalling" in cornctl("status").stdout:
        fail(f"after the cancel: {cornctl('status').stdout}")
    close_dialog(dialog)
    ok("an uninstall waits out Protection's cooldown, shows when it ends, and can be cancelled")

    dialog = fresh(block_json(8, "Held", web=["held.test"]), "--cooldown", 2)
    press_uninstall(dialog)
    until(lambda: says("corn-control is uninstalled: "), "the finished uninstall", 30)
    if not says("sudo pacman -R corn-control") or "uninstalled at" not in cornctl("status").stdout:
        fail(f"after the uninstall: {row_lines()}; {cornctl('status').stdout}")
    shot("uninstall-done")
    press(find("Set Up Again", root=dialog))
    until(lambda: says("set up again"), "the daemon to be set up again")
    if "uninstalled" in cornctl("status").stdout:
        fail(f"after Set Up Again: {cornctl('status').stdout}")
    close_dialog(dialog)
    ok("the uninstall ends with the package's command, and Set Up Again starts the daemon's setup anew")


def segment_focus():
    """A segment's time field keeps the focus and the cursor through a lock flip that rebuilds the form."""
    config([
        block_json(1, "Gęś żółć"),
        block_json(5, "Evening", mode="scheduled", web=["late.test"],
                   segments=[{"start": 18 * 60, "end": 22 * 60, "breakRule": {"none": {}}}],
                   lock={"randomText": {"length": 8, "kind": "characters", "hidden": False, "clearOnError": True}}),
    ])
    find("Switch Evening")
    dialog, entry, challenge = unlock_dialog("Evening")
    focus(entry)
    type_text(challenge)
    key("Return")
    until(lambda: "unlocked" in cornctl("status").stdout, "Evening to unlock")
    close_dialog(dialog)
    press(find("Edit Evening"))
    editor = find("Edit Block", role="dialog")
    until(lambda: says("Unlocked — you can loosen"), "the editor to say Evening is unlocked")
    field = find("Segment 1 to", root=editor)
    focus(field)
    key("ctrl+a")
    type_text("23:0")
    out = cornctl("lock", "Evening")
    if out.returncode != 0:
        fail(f"cornctl lock Evening: {out.stdout}{out.stderr}")
    until(lambda: says("Locked — you can only make this block stricter"), "the editor to follow the lock")
    time.sleep(0.5)
    type_text("0")
    got = text(find("Segment 1 to", root=editor))
    if got != "23:00":
        fail(f"the segment's time field reads {got!r} after the lock flip, not '23:00'")
    press(find("Save", root=editor))
    until(no_dialog, "the editor to close")
    until(lambda: "23:00" in cornctl("list").stdout, "cornctl to list the longer segment")
    ok("a segment's time field keeps the focus through a lock flip, and the stricter edit is saved")
    # Unlocked again, so the next import may replace it.
    dialog, entry, challenge = unlock_dialog("Evening")
    focus(entry)
    type_text(challenge)
    key("Return")
    until(lambda: "unlocked" in cornctl("status").stdout, "Evening to unlock again")
    close_dialog(dialog)


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc)


def stats_file(today):
    """Synthetic statistics: Social 3 site stops today (two at 09, one at 14, 12 min of allowance), Evenings 2 app
    stops yesterday at 19."""
    yesterday = today - datetime.timedelta(days=1)
    social, evenings = "00000000-0000-4000-8000-000000000001", "00000000-0000-4000-8000-000000000002"

    def hours(**at):
        return [at.get(f"h{h}", 0) for h in range(24)]

    def at(day, h, m):
        return datetime.datetime(day.year, day.month, day.day, h, m, tzinfo=datetime.timezone.utc).timestamp()

    days = [
        {"day": yesterday.strftime("%Y-%m-%d"), "block": evenings, "siteStops": 0, "appStops": 2, "allowanceSeconds": 0,
         "hours": hours(h19=2), "sites": {}, "apps": {"/usr/lib/example/game": 2}},
        {"day": today.strftime("%Y-%m-%d"), "block": social, "siteStops": 3, "appStops": 0, "allowanceSeconds": 720,
         "hours": hours(h9=2, h14=1), "sites": {"social.test": 2, "video.test": 1}, "apps": {}},
    ]
    recent = [
        {"id": "00000000-0000-4000-a000-000000000001", "at": at(yesterday, 19, 5), "block": evenings, "kind": "app", "target": "/usr/lib/example/game"},
        {"id": "00000000-0000-4000-a000-000000000002", "at": at(yesterday, 19, 40), "block": evenings, "kind": "app", "target": "/usr/lib/example/game"},
        {"id": "00000000-0000-4000-a000-000000000003", "at": at(today, 9, 10), "block": social, "kind": "site", "target": "social.test"},
        {"id": "00000000-0000-4000-a000-000000000004", "at": at(today, 9, 40), "block": social, "kind": "site", "target": "video.test"},
        {"id": "00000000-0000-4000-a000-000000000005", "at": at(today, 14, 5), "block": social, "kind": "site", "target": "social.test"},
    ]
    return {"days": days, "recent": recent, "seen": [r["id"] for r in recent]}


def synthetic():
    """The blocks and filters of the statistics check and the screenshots."""
    config([
        block_json(1, "Social", web=["social.test", "video.test", "news.test"], lock={"randomText": {"length": 24, "kind": "characters", "hidden": False, "clearOnError": True}}),
        block_json(2, "Evenings", mode="scheduled", web=["games.test"], apps=[{"binary": {"path": "/usr/lib/example/game"}}],
                   segments=[{"start": d * 1440 + 18 * 60, "end": d * 1440 + 23 * 60, "breakRule": {"allowance": {"minutes": 30, "reset": "day"}}} for d in range(5)],
                   lock={"delay": {"minutes": 15}}),
        block_json(3, "Shopping", enabled=False, web=["shop.test"]),
        block_json(4, "Nights", mode="scheduled", web=["*.test"], segments=[{"start": 6 * 1440 + 23 * 60, "end": 7 * 60, "breakRule": {"none": {}}}],
                   lockWindow={"kind": "lockedDuring", "startMinute": 22 * 60, "endMinute": 6 * 60, "days": list(range(7))}),
    ], [
        filter_json(1, "Ads", sources=[{"url": "https://lists.example/ads.txt", "format": "hosts"}], allowlist=["ok.test"],
                    extraDomains=["tracker.test"], lock={"randomText": {"length": 16, "kind": "characters", "hidden": False, "clearOnError": True}}),
        filter_json(2, "Gambling", sources=[{"url": "https://lists.example/gambling.txt", "format": "domains"}], lock={"delay": {"minutes": 30}}),
        filter_json(3, "Social media", enabled=False, extraDomains=["social.test", "video.test"]),
    ])


def statistics():
    """Statistics of synthetic numbers show the expected values as text, for 7 days and for today."""
    stop_daemon()
    with open(os.path.join(DEV, "stats.json"), "w") as f:
        json.dump(stats_file(utc_now()), f)
    start_daemon()
    synthetic()
    until(lambda: find_now(lambda n: n.get_name() == "Switch Social" and showing(n)), "the synthetic blocks")
    section(3, "Statistics")
    ok("Ctrl+3 shows the Statistics section")
    today = utc_now()
    yesterday = today - datetime.timedelta(days=1)
    name = lambda d: f"{d.strftime('%a')} {d.day} {d.strftime('%b')}"
    chart = find("Stopped attempts per day", role="image", timeout=15)
    wanted = f"{name(yesterday)}: 2 stops (Evenings 2); {name(today)}: 3 stops (Social 3)"
    if chart.get_description() != wanted:
        fail(f"the daily chart reads {chart.get_description()!r}, not {wanted!r}")
    hourly = find("Stopped attempts by hour of the day", role="image")
    wanted = "09:00–09:59: 2 stops (Social 2); 14:00–14:59: 1 stop (Social 1); 19:00–19:59: 2 stops (Evenings 2)"
    if hourly.get_description() != wanted:
        fail(f"the hourly chart reads {hourly.get_description()!r}, not {wanted!r}")
    for line in ["3 stops · 3 sites · 0 apps · 12 min of allowance", "2 stops · 0 sites · 2 apps", "Top sites: social.test 2, video.test 1",
                 "Top apps: /usr/lib/example/game 2"]:
        until(lambda: line in labels(), f"the statistics to say {line!r}")
    ok("the 7-day statistics of synthetic numbers show the expected values, as text too")

    press(find("Period: Today", role="toggle button"))
    until(lambda: "0 stops · 0 sites · 0 apps" in labels() and "Today's stops" in labels(), "the statistics for today")
    hourly = find("Stopped attempts by hour of the day", role="image")
    wanted = "09:00–09:59: 2 stops (Social 2); 14:00–14:59: 1 stop (Social 1)"
    if hourly.get_description() != wanted:
        fail(f"today's hourly chart reads {hourly.get_description()!r}, not {wanted!r}")
    group = find_now(lambda n: (n.get_name() or "").startswith("Social · 3") and showing(n))
    if group is None:
        fail(f"today's stops have no group 'Social · 3 · …': {labels()}")
    press(find("Period: 7 days", role="toggle button"))
    find("Stopped attempts per day", role="image")
    section(1, "Blocks")
    ok("today's statistics show today's numbers and the stops grouped by block")


def editor_draft():
    """An open editor keeps its draft: typed for longer than two refreshes while cornctl locks the block, through
    the banner's "Unlock…" and "Lock again", with the focus and the text cursor where they were after each lock flip
    rebuilds the form; Cancel and Escape ask before throwing it away. Each lock flip must give the focus back at once,
    as the window's notes show."""
    notes_before = focus_notes()
    dialog, entry, challenge = unlock_dialog("Focus")
    focus(entry)
    type_text(challenge)
    key("Return")
    until(lambda: "unlocked" in cornctl("status").stdout, "the unlock before the editor's draft")
    close_dialog(dialog)

    press(find("Edit Focus"))
    editor = find("Edit Block", role="dialog")
    until(lambda: says("Unlocked — you can loosen"), "the editor to say the block is unlocked")
    focus(control("Name", root=editor))
    key("End")
    locked_at = []
    locker = threading.Timer(1.5, lambda: locked_at.append((cornctl("lock", "Focus"), time.time())))
    locker.start()
    started = time.time()
    run("xdotool", "type", "--delay", "1000", " deep work")
    typed_for = time.time() - started
    locker.join()
    if typed_for < 4.5:
        fail(f"the typing took {typed_for:.1f} s, not longer than two refreshes")
    if locked_at[0][0].returncode != 0:
        fail(f"cornctl lock: {locked_at[0][0].stdout}{locked_at[0][0].stderr}")
    if locked_at[0][1] > started + typed_for:
        fail("cornctl locked the block only after the typing")
    until(lambda: says("Locked — you can only make this block stricter"), "the editor to follow the lock")
    time.sleep(0.5)
    # Typed on without a click: the rebuilt form gave the focus and the cursor back, the text not selected.
    type_text(" block")
    name = text(control("Name", root=editor))
    if name != "Focus deep work block":
        fail(f"the name reads {name!r} after typing through the lock, not 'Focus deep work block'")
    ok(f"typed for {typed_for:.1f} s while cornctl locked the block: the draft, focus and cursor stay")

    # The banner's "Unlock…" opens the unlock dialog over the editor; the draft stays.
    press(find("Unlock…", role="button", root=editor))
    dialog = find("Unlock Focus", role="dialog")
    challenge = until(lambda: text(described("Text to type", root=dialog)).strip(), "the challenge text")
    focus(find("Typed text", root=dialog))
    type_text(challenge)
    key("Return")
    until(lambda: "unlocked" in cornctl("status").stdout, "cornctl to show the block unlocked from the editor")
    close_dialog(dialog)
    until(lambda: says("Unlocked — you can loosen"), "the editor to follow the unlock")
    if text(control("Name", root=editor)) != "Focus deep work block":
        fail(f"the banner's unlock lost the draft: {text(control('Name', root=editor))!r}")
    ok("the banner's Unlock… unlocks the block from the editor, as cornctl shows, and the draft stays")

    # The banner's "Lock again", with the focus in a lock window field: the flip gives it back there.
    click(control("Lock window", root=editor))
    field = find("Lock window from", root=editor)
    focus(field)
    key("ctrl+a")
    type_text("21:0")
    press(find("Lock again", role="button", root=editor))
    until(lambda: "unlocked" not in cornctl("status").stdout, "cornctl to show the block locked from the editor")
    until(lambda: says("Locked — you can only make this block stricter"), "the editor to follow the lock")
    time.sleep(0.5)
    type_text("0")
    got = text(find("Lock window from", root=editor))
    if got != "21:00":
        fail(f"the lock window field reads {got!r} after the flip, not '21:00'")
    if text(control("Name", root=editor)) != "Focus deep work block":
        fail(f"Lock again lost the draft: {text(control('Name', root=editor))!r}")
    ok("the banner's Lock again locks the block, as cornctl shows; the draft and the lock window field's focus stay")
    notes = focus_notes()
    if any(notes[k] > notes_before[k] for k in ("missed at once", "put back ahead of input", "missed ahead of input")):
        fail(f"a lock flip left the focus out of its control after the rebuild: {focus_lines()}")
    ok("each lock flip gave the focus back in the same turn of the main loop that rebuilt the form")

    # Escape asks: Keep Editing keeps the draft; Cancel asks again and Discard throws it away.
    key("Escape")
    press(find("Keep Editing", role="button", root=find("Discard changes?", role="alert")))
    until(lambda: not find_now(lambda n: n.get_role_name() == "alert" and showing(n)), "the question to go")
    if not showing(editor) or text(control("Name", root=editor)) != "Focus deep work block":
        fail("Keep Editing didn't keep the editor and its draft")
    press(find("Cancel", role="button", root=editor))
    press(find("Discard", role="button", root=find("Discard changes?", role="alert")))
    until(no_dialog, "the editor to close")
    if "deep work" in cornctl("list").stdout:
        fail("a discarded draft was saved")
    ok("Escape and Cancel ask before a changed draft is thrown away")


def screenshots():
    """The lists, the editors, the unlock dialog and the statistics at 1366×768, light and dark, with synthetic
    blocks, filters and numbers; each scheme from a window opened anew, so no earlier answer is left on screen."""
    if not SHOTS:
        return
    global window
    for scheme in ["light", "dark"]:
        key("ctrl+w")
        window.wait(10)
        start_window(**({"ADW_DEBUG_COLOR_SCHEME": "prefer-dark"} if scheme == "dark" else {}))
        until(lambda: find_now(lambda n: n.get_name() == "Switch Social" and showing(n)), "the synthetic blocks")
        time.sleep(1)
        shot(f"list-{scheme}")
        press(find("Edit Social"))
        find("Edit Block", role="dialog")
        time.sleep(1)
        shot(f"editor-{scheme}")
        key("Escape")
        until(no_dialog, "the editor to close")
        dialog, entry, challenge = unlock_dialog("Social")
        focus(entry)
        type_text(challenge[:9])
        time.sleep(0.5)
        shot(f"unlock-{scheme}")
        close_dialog(dialog)
        section(2, "Filters")
        find("Switch Gambling")
        time.sleep(1)
        shot(f"filters-{scheme}")
        press(find("Edit Ads"))
        find("Edit Filter", role="dialog")
        time.sleep(1)
        shot(f"filter-editor-{scheme}")
        key("Escape")
        until(no_dialog, "the filter editor to close")
        section(3, "Statistics")
        find("Stopped attempts per day", role="image", timeout=15)
        time.sleep(1)
        shot(f"statistics-{scheme}")
        section(1, "Blocks")
    ok("screenshots of the lists, the editors, the unlock dialog and the statistics, light and dark")


if __name__ == "__main__":
    try:
        flips(int(os.environ["FLIPS"])) if os.environ.get("FLIPS") else main()
    except Exception:
        import traceback
        traceback.print_exc()
        fail(f"an exception; the window {'runs' if window is None or window.poll() is None else f'ended with {window.returncode}'}")
    finally:
        for p in [window, daemon]:
            if p is not None and p.poll() is None:
                p.terminate()
