#!/usr/bin/env python3
"""Drives the VM test (see Linux/vm-test.sh): boots the live ISO with UEFI in QEMU/KVM, adds the serial console and the
persistent overlay to the kernel line by editing the GRUB entry through QEMU's monitor, logs in as root on the serial
console and runs Linux/vm-guest.sh: phase 1 (install, checks, a setup that a forced reboot interrupts), then phase 2
after the reboot (recovery, kill -9 during setup, uninstall).

With MODE `agent` it runs Linux/vm-agent.sh instead, one phase (A) without a reboot: the agent in a Hyprland session.
With MODE `window` it runs Linux/vm-window.sh, one phase (W): the window opened once in a Hyprland session, and the
agent's tray icon on a status bar; the screen is 1366×768, and a guest line `shot: NAME.png` saves a screenshot to OUT
(`shot: NAME.ppm`: to the payload's shots/, for the guest to fetch).
With MODE `package` it runs Linux/vm-package.sh, eight phases with a reboot after each but the last, on QEMU's
SandyBridge processor (AVX, no AVX2).

Usage: vm-test.py ISO WORK OUT [MODE]   WORK holds overlay.img and payload/ (served to the guest on 10.0.2.2:8099); OUT
gets console.log. Exit 0 = every phase passed every check.
"""
import codecs, http.server, os, re, socket, socketserver, subprocess, sys, threading, time
from functools import partial

iso, work, out = sys.argv[1], sys.argv[2], sys.argv[3]
mode = sys.argv[4] if len(sys.argv) > 4 else "dns"
OVMF_CODE = "/usr/share/edk2/x64/OVMF_CODE.4m.fd"
OVMF_VARS = "/usr/share/edk2/x64/OVMF_VARS.4m.fd"
SER, MON = f"{work}/ser.sock", f"{work}/mon.sock"
KERNEL_EXTRA = " console=ttyS0,115200 cow_label=CORNVM"

# The payload, reachable from the guest as 10.0.2.2:8099 (QEMU's user network maps it to this container's loopback).
class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


handler = partial(Quiet, directory=f"{work}/payload")
server = socketserver.TCPServer(("127.0.0.1", 8099), handler)
threading.Thread(target=server.serve_forever, daemon=True).start()

subprocess.run(["cp", OVMF_VARS, f"{work}/vars.fd"], check=True)
qemu = subprocess.Popen([
    "qemu-system-x86_64", "-enable-kvm", "-cpu", "SandyBridge" if mode == "package" else "host", "-smp", "4", "-m", "4096", "-machine", "q35",
    "-drive", f"if=pflash,format=raw,readonly=on,file={OVMF_CODE}",
    "-drive", f"if=pflash,format=raw,file={work}/vars.fd",
    "-drive", f"file={work}/overlay.img,format=raw,if=virtio",
    "-drive", f"file={iso},media=cdrom,readonly=on",
    "-nic", "user,model=virtio-net-pci", "-display", "none",
    # The X220's screen, for the window's screenshots.
    *(["-vga", "none", "-device", "VGA,edid=on,xres=1366,yres=768"] if mode == "window" else ["-vga", "std"]),
    "-serial", f"unix:{SER},server,nowait", "-monitor", f"unix:{MON},server,nowait",
])
for _ in range(100):
    if os.path.exists(SER) and os.path.exists(MON):
        break
    time.sleep(0.2)
ser = socket.socket(socket.AF_UNIX); ser.connect(SER); ser.settimeout(1)
mon = socket.socket(socket.AF_UNIX); mon.connect(MON); mon.settimeout(1)
log = open(f"{out}/console.log", "w", errors="replace")
buf = ""
decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
NOISE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)?|[\x00-\x08\x0b-\x1f]")
printed = 0


def read(seconds=0.5):
    """Reads the console; prints the guest script's result lines as they come."""
    global buf, printed
    end = time.time() + seconds
    while time.time() < end:
        try:
            d = ser.recv(65536)
        except socket.timeout:
            continue
        if not d:
            break
        t = decoder.decode(d)
        log.write(t); log.flush()
        buf += t
    lines = NOISE.sub("", buf.replace("\r", "")).split("\n")
    for line in lines[printed:-1]:
        if re.match(r"^(ok|FAIL|step|note|PHASE\d)", line):
            print(line, flush=True)
        # The window's test asks for screenshots (the compositor offers no capture protocol): QEMU's own, a PNG into
        # OUT, or a PPM into the payload for the guest to fetch (`/shots/NAME.ppm`).
        m = re.match(r"^shot: ([a-z0-9-]+)\.(png|ppm)\s*$", line)
        if m:
            name, kind = m.groups()
            target = os.path.join(out, f"{name}.png") if kind == "png" else os.path.join(work, "payload", "shots", f"{name}.ppm")
            os.makedirs(os.path.dirname(target), exist_ok=True)
            mon.send(f"screendump {target} -f {kind}\n".encode())
            time.sleep(1)
            try:
                mon.recv(65536)
            except socket.timeout:
                pass
        # The agent's test asks for input the compositor takes as the user's: QEMU's mouse and keyboard.
        if re.match(r"^input: mouse\s*$", line):
            for command in ("mouse_move 40 30", "mouse_move -40 -30", "sendkey shift"):
                mon.send(f"{command}\n".encode())
                time.sleep(0.2)
            try:
                mon.recv(65536)
            except socket.timeout:
                pass
    printed = max(printed, len(lines) - 1)


def wait(pattern, limit, fresh=False):
    global buf, printed
    if fresh:
        buf, printed = "", 0
    end = time.time() + limit
    while time.time() < end:
        read(0.5)
        m = re.search(pattern, NOISE.sub("", buf.replace("\r", "")))
        if m:
            return m
    raise SystemExit(f"TIMEOUT waiting for /{pattern}/; last output:\n{buf[-1500:]}")


def key(k):
    mon.send(f"sendkey {k}\n".encode()); time.sleep(0.3)
    try:
        mon.recv(65536)
    except socket.timeout:
        pass


KEYS = {" ": "spc", "=": "equal", ",": "comma", ".": "dot", "-": "minus", "_": "shift-minus"}


def type_keys(text):
    for c in text:
        key(f"shift-{c.lower()}" if c.isupper() else KEYS.get(c, c))


def send(text):
    ser.send(text.encode())


def boot():
    """From the GRUB menu to a root shell on the serial console."""
    print("waiting for GRUB…", flush=True)
    wait(r"CachyOS", 180, fresh=True)
    time.sleep(1)
    key("e")
    time.sleep(1.5)
    for _ in range(3):  # setparams, empty line, set gfxpayload, then the `linux` line
        key("down")
    key("end")
    type_keys(KERNEL_EXTRA)
    time.sleep(0.5)
    key("ctrl-x")
    print("booting the live session…", flush=True)
    wait(r"login: ", 500)
    send("root\n")
    wait(r"(Password: |#\s*$)", 30)
    if "Password" in buf[-200:]:
        send("\n")
    wait(r"#\s*$", 30)
    time.sleep(1)
    send("stty -echo cs8 -parenb -istrip cols 250; export LANG=C.UTF-8 PS1='# ' TERM=dumb\n")
    read(1)


def run_phase(n, limit, script="vm-guest.sh"):
    send(f"curl -fsS http://10.0.2.2:8099/{script} -o /root/{script} && bash /root/{script} phase{n} 2>&1 | "
         f"tee /root/phase{n}.log\n")
    return wait(rf"PHASE{n} passed=(\d+) failed=(\d+)", limit, fresh=True)


results = []
phases = {"dns": 2, "package": 8}.get(mode, 1)
try:
    boot()
    if mode == "agent":
        m = run_phase("A", 3600, "vm-agent.sh")
        results.append((int(m.group(1)), int(m.group(2))))
    elif mode == "window":
        m = run_phase("W", 3000, "vm-window.sh")
        results.append((int(m.group(1)), int(m.group(2))))
    elif mode == "package":
        for n in range(1, phases + 1):
            if n > 1:
                boot()
            m = run_phase(n, 3600, "vm-package.sh")
            results.append((int(m.group(1)), int(m.group(2))))
            if n == 1 and "ok: the test's packages installed" not in NOISE.sub("", buf.replace("\r", "")):
                raise SystemExit("phase 1 stopped early")
    else:
        m = run_phase(1, 3600)
        results.append((int(m.group(1)), int(m.group(2))))
        # Phase 1 ends with a forced reboot in the middle of a setup, unless it stopped early.
        if "ok: setup reached its first drop-in" not in NOISE.sub("", buf.replace("\r", "")):
            raise SystemExit("phase 1 stopped before the reboot")
        boot()
        m = run_phase(2, 3600)
        results.append((int(m.group(1)), int(m.group(2))))
    send("poweroff\n"); read(5)
finally:
    qemu.terminate()
    try:
        qemu.wait(15)
    except subprocess.TimeoutExpired:
        qemu.kill()
    server.shutdown()

passed = sum(p for p, _ in results)
failed = sum(f for _, f in results)
print(f"\nvm-test: {passed} checks passed, {failed} failed, {len(results)}/{phases} phases ran", flush=True)
sys.exit(0 if len(results) == phases and failed == 0 else 1)
