"""Drives the real `corn-control` window over AT-SPI with real key presses and clicks (xdotool) against a dev daemon,
and checks each change with `cornctl`. Run by `Linux/window-test.sh` inside its container; synthetic data only."""

import json
import os
import signal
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


def start_daemon():
    global daemon
    os.makedirs(DEV, exist_ok=True)
    daemon = subprocess.Popen([f"{BIN}/corn-controld", "--dev", DEV], stdout=open(LOGS["daemon"], "a"), stderr=subprocess.STDOUT)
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
    return [text(n) for n in walk(root) if n.get_role_name() == "label" and showing(n)]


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


def config(blocks):
    path = os.path.expanduser("~/config.json")
    with open(path, "w") as f:
        json.dump({"version": 1, "filters": [], "blocks": blocks}, f)
    out = cornctl("import", "--from", path)
    if out.returncode != 0:
        fail(f"import: {out.stdout}{out.stderr}")


def block_json(n, name, **fields):
    block = {"id": f"00000000-0000-4000-8000-00000000000{n}", "name": name, "enabled": True, "mode": "continuous",
             "web": [], "exceptions": [], "apps": [], "segments": [], "continuousBreak": {"none": {}}, "lock": {"none": {}}}
    block.update(fields)
    return block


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

    # Edit it: one more site and a random-text lock.
    press(find("Edit Focus"))
    editor = find("Edit Block", role="dialog")
    focus(find("Sites to add", root=editor))
    type_text("second.test")
    press(find("Add sites", root=editor))
    find("Remove site second.test", root=editor)
    time.sleep(0.5)  # the form is rebuilt for the new row; look up the toggle in the new one
    press(find("Lock: Random text", root=editor))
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

    # Closing the window ends the process.
    find("New Block", role="button")
    key("ctrl+w")
    try:
        window.wait(10)
    except subprocess.TimeoutExpired:
        fail("the process kept running after its window closed")
    ok("closing the window ends the process")
    stop_daemon()
    print(f"window test: {passed} checks passed", flush=True)


def editor_draft():
    """An open editor keeps its draft: typed for longer than two refreshes while cornctl locks the block, through
    the banner's "Unlock…" and "Lock again", with the focus and the text cursor where they were after each lock flip
    rebuilds the form; Cancel and Escape ask before throwing it away."""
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
    """The list, the editor and the unlock dialog at 1366×768, light and dark, with synthetic blocks."""
    if not SHOTS:
        return
    week = 7 * 24 * 60
    config([
        block_json(1, "Social", web=["social.test", "video.test", "news.test"], lock={"randomText": {"length": 24, "kind": "characters", "hidden": False, "clearOnError": True}}),
        block_json(2, "Evenings", mode="scheduled", web=["games.test"], apps=[{"binary": {"path": "/usr/lib/example/game"}}],
                   segments=[{"start": d * 1440 + 18 * 60, "end": d * 1440 + 23 * 60, "breakRule": {"allowance": {"minutes": 30, "reset": "day"}}} for d in range(5)],
                   lock={"delay": {"minutes": 15}}),
        block_json(3, "Shopping", enabled=False, web=["shop.test"]),
        block_json(4, "Nights", mode="scheduled", web=["*.test"], segments=[{"start": 6 * 1440 + 23 * 60, "end": 7 * 60, "breakRule": {"none": {}}}],
                   lockWindow={"kind": "lockedDuring", "startMinute": 22 * 60, "endMinute": 6 * 60, "days": list(range(7))}),
    ])
    for scheme in ["light", "dark"]:
        global window
        if scheme == "dark":
            key("ctrl+w")
            window.wait(10)
            start_window(ADW_DEBUG_COLOR_SCHEME="prefer-dark")
        until(lambda: find_now(lambda n: n.get_name() == "Switch Social" and showing(n)), "the synthetic blocks")
        time.sleep(1)
        shot(f"list-{scheme}")
        press(find("Edit Social"))
        find("Edit Block", role="dialog")
        time.sleep(1)
        shot(f"editor-{scheme}")
        key("Escape")
        time.sleep(0.5)
        dialog, entry, challenge = unlock_dialog("Social")
        focus(entry)
        type_text(challenge[:9])
        time.sleep(0.5)
        shot(f"unlock-{scheme}")
        close_dialog(dialog)
    ok("screenshots of the list, the editor and the unlock dialog, light and dark")


if __name__ == "__main__":
    try:
        main()
    finally:
        for p in [window, daemon]:
            if p is not None and p.poll() is None:
                p.terminate()
