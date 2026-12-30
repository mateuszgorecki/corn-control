#!/usr/bin/env bash
# The guest side of the window's VM check (Linux/vm-test.sh --window): runs as root in a CachyOS live session.
# Installs Hyprland, GTK 4 and libadwaita, the daemon and the window `corn-control`, starts a Hyprland session on tty1
# (software rendering), opens the window once with a few synthetic blocks and prints how long it took to show and
# how much memory it uses; a second start must raise the first, and Ctrl+W must end the process.
# Ends with `PHASEW passed=N failed=M`.
#
# The packages need the internet. GTK pulls a newer GStreamer than the ISO has, so its plugins are upgraded with it.
set -uo pipefail
payload=http://10.0.2.2:8099
owner=liveuser
uid=$(id -u "$owner")
passed=0
failed=0
ok() { passed=$((passed + 1)); echo "ok: $*"; }
fail() { failed=$((failed + 1)); echo "FAIL: $*"; }
step() { echo "step: $*"; }
note() { echo "note: $*"; }
check() { local what=$1; shift; if "$@"; then ok "$what"; else fail "$what"; fi; }
within() { local end=$((SECONDS + $1)); shift; while ! "$@"; do [ $SECONDS -ge $end ] && return 1; sleep 0.05; done; }
finish() { echo "PHASEW passed=$passed failed=$failed"; }

runtime=/run/user/$uid
signature() { ls -t "$runtime/hypr/" 2>/dev/null | head -1; }
as_owner() {
  runuser -u "$owner" -- env XDG_RUNTIME_DIR="$runtime" HYPRLAND_INSTANCE_SIGNATURE="$(signature)" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus" WAYLAND_DISPLAY=wayland-1 "$@"
}
# Starts a program from Hyprland, as a keybinding would: it gets Hyprland's environment.
launch() { as_owner hyprctl dispatch "hl.dsp.exec_cmd(\"$1\")" >/dev/null; }
clients() { as_owner hyprctl -j clients 2>/dev/null; }
# The windows as "pid<TAB>class<TAB>title" lines.
windows() {
  clients | python3 -c 'import json, sys
for c in json.load(sys.stdin): print(str(c["pid"]) + "\t" + c["class"] + "\t" + c["title"])' 2>/dev/null
}
window_count() { windows | awk -F'\t' '$2 == "pl.mateusz.corncontrol"' | wc -l; }
has_window() { [ "$(window_count)" -ge 1 ]; }
address_of() { clients | python3 -c 'import json, sys
print(next(c["address"] for c in json.load(sys.stdin) if c["class"] == "pl.mateusz.corncontrol"))' 2>/dev/null; }
ms() { date +%s%3N; }

step "packages (internet)"
if ! command -v Hyprland >/dev/null || ! pacman -Q gtk4 libadwaita >/dev/null 2>&1; then
  if pacman -Sy --noconfirm --needed hyprland gtk4 libadwaita adwaita-fonts gst-plugins-base gst-plugins-good >/root/pacman.log 2>&1; then
    ok "Hyprland, GTK 4 and libadwaita installed (internet)"
  else
    fail "Hyprland, GTK 4 and libadwaita installed (internet)"; tail -5 /root/pacman.log; finish; exit 1
  fi
else
  ok "Hyprland, GTK 4 and libadwaita installed (internet)"
fi
note "$(pacman -Q hyprland gtk4 libadwaita | tr '\n' ' ')"

step "daemon and window"
for f in corn-controld cornctl corn-control corn-controld.service pl.mateusz.corncontrol.desktop pl.mateusz.corncontrol.svg; do
  curl -fsS "$payload/$f" -o "/root/$f" || fail "download $f"
done
install -m 755 /root/corn-controld /root/cornctl /root/corn-control /usr/local/bin/
install -m 644 /root/corn-controld.service /etc/systemd/system/
install -Dm 644 /root/pl.mateusz.corncontrol.desktop /usr/local/share/applications/pl.mateusz.corncontrol.desktop
install -Dm 644 /root/pl.mateusz.corncontrol.svg /usr/local/share/icons/hicolor/scalable/apps/pl.mateusz.corncontrol.svg
corn-controld --set-owner "$owner" >/dev/null
systemctl daemon-reload
systemctl enable --now corn-controld >/dev/null 2>&1
check "the daemon answers the owner" within 30 bash -c "runuser -u $owner -- cornctl status >/dev/null 2>&1"
missing=$(ldd /usr/local/bin/corn-control | grep 'not found')
if [ -z "$missing" ]; then ok "the window's libraries are all there"; else fail "the window's libraries are all there"; note "$missing"; fi

# Synthetic blocks: a plain one, a scheduled one with an allowance, a locked one.
cat >"/home/$owner/window-blocks.json" <<'EOF'
{"version": 1, "blocks": [
  {"id": "00000000-0000-4000-8000-0000000000c1", "name": "Social", "enabled": true, "mode": "continuous",
   "web": ["social.test", "video.test"], "exceptions": [], "segments": [], "continuousBreak": {"none": {}}, "lock": {"none": {}}, "apps": []},
  {"id": "00000000-0000-4000-8000-0000000000c2", "name": "Evenings", "enabled": true, "mode": "scheduled",
   "web": ["games.test"], "exceptions": [], "continuousBreak": {"none": {}}, "lock": {"delay": {"minutes": 15}}, "apps": [],
   "segments": [{"start": 1080, "end": 1380, "breakRule": {"allowance": {"minutes": 30, "reset": "day"}}}]},
  {"id": "00000000-0000-4000-8000-0000000000c3", "name": "Shopping", "enabled": true, "mode": "continuous",
   "web": ["shop.test"], "exceptions": [], "segments": [], "continuousBreak": {"none": {}}, "apps": [],
   "lock": {"randomText": {"length": 30, "kind": "characters", "hidden": false, "clearOnError": true}}}
]}
EOF
chown "$owner:" "/home/$owner/window-blocks.json"
if runuser -u "$owner" -- cornctl import --from "/home/$owner/window-blocks.json" >/root/import.log 2>&1; then
  ok "synthetic blocks imported"
else
  fail "synthetic blocks imported"; sed 's/^/note: /' /root/import.log
fi

step "Hyprland session on tty1"
if [ -z "$(signature)" ] || ! as_owner hyprctl version >/dev/null 2>&1; then
  systemctl stop plasmalogin.service sddm.service 2>/dev/null
  sleep 2
  chvt 1
  systemd-run --quiet --unit=corn-test-hyprland -p User="$owner" -p PAMName=login -p TTYPath=/dev/tty1 \
    -p StandardInput=tty -p StandardOutput=journal -p StandardError=journal -p TTYReset=yes -p TTYVHangup=yes \
    -p Environment=XDG_SESSION_TYPE=wayland -p Environment=XDG_CURRENT_DESKTOP=Hyprland /usr/bin/Hyprland
fi
check "Hyprland runs and answers on its socket" within 60 bash -c "[ -n \"\$(ls $runtime/hypr 2>/dev/null)\" ] && runuser -u $owner -- env XDG_RUNTIME_DIR=$runtime HYPRLAND_INSTANCE_SIGNATURE=\$(ls -t $runtime/hypr | head -1) hyprctl version >/dev/null 2>&1"
note "$(as_owner hyprctl version 2>/dev/null | head -1)"
pkill -u "$owner" -x hyprland-welcome
sleep 2

step "the window"
start=$(ms)
launch "corn-control"
if within 30 has_window; then
  shown=$(ms)
  ok "the window opens"
  echo "note: START the window showed $((shown - start)) ms after it was started"
else
  fail "the window opens"
  journalctl -b --no-pager -o cat -u corn-test-hyprland -n 20 | sed 's/^/note: /'
  finish; exit 1
fi
pid=$(pgrep -u "$owner" -xo corn-control)
note "window: $(windows | awk -F'\t' '$2 == "pl.mateusz.corncontrol"')"
# Settled: the first answers from the daemon are in and drawn.
sleep 5
echo "note: MEMORY $(awk '/^(VmRSS|VmHWM|RssAnon|RssFile)/ {printf "%s %s kB  ", $1, $2}' "/proc/$pid/status")"
check "the window is still running" kill -0 "$pid"

step "a second start"
launch "corn-control"
sleep 4
check "a second start leaves one window" test "$(window_count)" = 1
check "and one process" test "$(pgrep -u "$owner" -xc corn-control)" = 1

step "closing"
as_owner hyprctl dispatch "hl.dsp.send_shortcut({mods=\"CTRL\", key=\"W\", window=\"address:$(address_of)\"})" >/dev/null
check "Ctrl+W closes the window and ends the process" within 15 bash -c "! kill -0 $pid 2>/dev/null"
check "nothing of the window is left running" bash -c "! pgrep -u $owner -x corn-control >/dev/null"
finish
