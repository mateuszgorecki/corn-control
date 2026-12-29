#!/usr/bin/env python3
"""Part of the VM test (Linux/vm-guest.sh): starts a Gecko browser headless with a new profile and Marionette, asks it
which enterprise policies are active (Services.policies in the chrome context; about:policies as a fallback) and checks
the key paths given. Needs no network. Run as a normal user.

Usage: vm-policies.py BROWSER KEY.PATH...   e.g. vm-policies.py firefox DNSOverHTTPS.Enabled=false Proxy.Mode=none
A path checks that the key is active; `path=value` also its value (JSON, or a plain string). Exit 0 = all there.
"""
import json, os, shutil, socket, subprocess, sys, tempfile, time

browser, wanted = sys.argv[1], sys.argv[2:]
port = 2829
profile = tempfile.mkdtemp(prefix="corn-control-vm-profile-")
# Marionette's own port, so a browser of the session on the default 2828 can't answer instead.
with open(os.path.join(profile, "user.js"), "w") as f:
    f.write(f'user_pref("marionette.port", {port});\n')
proc = subprocess.Popen([browser, "--headless", "--marionette", "--remote-allow-system-access", "--no-remote",
                         "--profile", profile, "about:blank"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def connect():
    for _ in range(120):
        try:
            return socket.create_connection(("127.0.0.1", port), timeout=30)
        except OSError:
            time.sleep(0.5)
    raise SystemExit(f"note: {browser} opened no Marionette port")


def receive(sock):
    length = b""
    while not length.endswith(b":"):
        c = sock.recv(1)
        if not c:
            raise SystemExit("note: Marionette closed the connection")
        length += c
    size = int(length[:-1])
    data = b""
    while len(data) < size:
        data += sock.recv(size - len(data))
    return json.loads(data)


ids = iter(range(1, 1000))


def send(sock, name, params):
    msg = json.dumps([0, next(ids), name, params]).encode()
    sock.sendall(str(len(msg)).encode() + b":" + msg)
    reply = receive(sock)
    if reply[2]:
        raise RuntimeError(reply[2].get("message", reply[2]))
    return reply[3]


active, text = None, None
try:
    sock = connect()
    receive(sock)  # the greeting
    send(sock, "WebDriver:NewSession", {"capabilities": {}})
    try:
        send(sock, "Marionette:SetContext", {"value": "chrome"})
        r = send(sock, "WebDriver:ExecuteScript", {"script": "return [Services.policies.status, Services.policies.getActivePolicies()];", "args": []})
        status, active = r["value"]
        print(f"note: {browser}: policy engine status {status} (1 = active)")
    except RuntimeError as e:
        print(f"note: {browser}: no chrome context ({e}); reading about:policies")
        send(sock, "Marionette:SetContext", {"value": "content"})
        send(sock, "WebDriver:Navigate", {"url": "about:policies"})
        text = send(sock, "WebDriver:ExecuteScript", {"script": "return document.body.innerText;", "args": []})["value"]
    try:
        send(sock, "Marionette:Quit", {"flags": ["eForceQuit"]})
    except Exception:
        pass
finally:
    try:
        proc.wait(timeout=20)
    except subprocess.TimeoutExpired:
        proc.kill()
    shutil.rmtree(profile, ignore_errors=True)

missing = []
for w in wanted:
    path, _, value = w.partition("=")
    if active is None:
        # Only the policy's name can be seen in the page.
        if path.split(".")[0] not in (text or ""):
            missing.append(w)
        continue
    node = active
    for key in path.split("."):
        node = node.get(key) if isinstance(node, dict) else None
        if node is None:
            break
    if node is None:
        missing.append(w)
    elif value:
        try:
            expected = json.loads(value)
        except ValueError:
            expected = value
        if node != expected and not (isinstance(node, list) and expected in node):
            missing.append(f"{w} (is {json.dumps(node)})")
if missing:
    print(f"note: {browser}: not active: {', '.join(missing)}")
    if active is not None:
        print("note: active: " + json.dumps(active, sort_keys=True)[:1500])
sys.exit(1 if missing else 0)
