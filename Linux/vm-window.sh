#!/usr/bin/env bash
# The guest side of the window's VM check (Linux/vm-test.sh --window): runs as root in a CachyOS live session.
# Installs Hyprland, GTK 4 and libadwaita, the daemon and the window `corn-control`, starts a Hyprland session on tty1
# (software rendering), opens the window once with a few synthetic blocks and prints how long it took to show and
# how much memory it uses; a second start must raise the first, and Ctrl+W must end the process. Then the agent's
# tray icon on waybar (a synthetic configuration with its `tray` module; if waybar can't run, a stand-in watcher from
# Linux/vm-tray.py takes its place and the run fails, as waybar's checks are skipped): registered with the watcher,
# its menu lists an active block, it refuses another connection, waybar asks for the menu on a right click, "Open
# corn-control" chosen in it opens one window, a click on the icon opens it too, and the icon comes back after the
# agent restarts and after waybar restarts; screenshots of waybar's menu, dark and light, go to OUT. Then a real
# Chromium that the agent can't read: "Fix…" in the window adds the switch to the user's file, and Chromium started
# again is read. Last a shorter run under Noctalia, when it can be installed: the icon registers with it and it reads the menu. Ends with `PHASEW passed=N failed=M`.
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
# pacman -S with one more try: a mirror sometimes answers an error for a single file.
install_packages() {
  local sync=-S
  [ "$1" = -y ] && { sync=-Sy; shift; }
  pacman "$sync" --noconfirm --needed "$@" || { sleep 10; pacman -Syy --noconfirm --needed "$@"; }
}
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
  if install_packages -y hyprland gtk4 libadwaita adwaita-fonts gst-plugins-base gst-plugins-good >/root/pacman.log 2>&1; then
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
  note "corn-controld: $(systemctl show corn-controld -p ActiveState,MainPID,NRestarts,ExecMainStatus,ActiveEnterTimestamp | tr '\n' ' ')"
  journalctl -b --no-pager -o short-monotonic -u corn-controld -n 60 | sed 's/^/note: corn-controld: /'
  journalctl -b --no-pager -o short-monotonic -k -n 10 --grep 'corn|segfault|oom' 2>/dev/null | sed 's/^/note: kernel: /' || true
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
step "the tray icon"
note "screen: $(as_owner hyprctl monitors 2>/dev/null | grep -m1 -oE '[0-9]+x[0-9]+@[0-9.]+')"
user_ctl() { systemctl --user -M "$owner@" "$@"; }
agent_pid() { user_ctl show -p MainPID --value corn-control-agent.service; }
tray() { as_owner python3 /usr/local/share/corn-vm/vm-tray.py "$@"; }
# A screenshot from QEMU (the compositor offers no capture protocol): shot NAME saves OUT/NAME.png; grab NAME fetches
# NAME.ppm to /tmp.
shot() { echo "shot: $1.png"; sleep 3; note "screenshot $1.png"; }
grab() { echo "shot: $1.ppm"; rm -f "/tmp/$1.ppm"; within 20 curl -fsS "$payload/shots/$1.ppm" -o "/tmp/$1.ppm"; }
for f in corn-control-agent corn-control-agent.service 60-corn-control.conf pl.mateusz.corncontrol-offline.svg vm-tray.py vm-press.py; do
  curl -fsS "$payload/$f" -o "/root/$f" || fail "download $f"
done
# Where the owner can read it (/root can't be).
install -Dm 644 /root/vm-tray.py /usr/local/share/corn-vm/vm-tray.py
install -m 755 /root/corn-control-agent /usr/local/bin/
install -d /etc/systemd/user /etc/environment.d
install -m 644 /root/corn-control-agent.service /etc/systemd/user/
install -m 644 /root/60-corn-control.conf /etc/environment.d/
install -Dm 644 /root/pl.mateusz.corncontrol-offline.svg /usr/local/share/icons/hicolor/scalable/apps/pl.mateusz.corncontrol-offline.svg
if install_packages python-gobject ydotool waybar librsvg >>/root/pacman.log 2>&1; then
  ok "python-gobject, ydotool and waybar installed (internet)"
else
  fail "python-gobject, ydotool and waybar installed (internet)"; tail -5 /root/pacman.log
fi
# The bar of the X220 is waybar; without it a stand-in watcher (Linux/vm-tray.py) takes its place. Noctalia gets a
# shorter run of its own afterwards, when it can be installed.
bar=waybar
# Waybar's checks skipped for the stand-in fail the run: a green run proves them on waybar.
if pacman -Q waybar >/dev/null 2>&1; then
  note "waybar from the repositories: $(pacman -Q waybar)"
else
  bar=stand-in; fail "waybar runs the tray (not installed: its checks are skipped, a stand-in watcher takes its place)"
fi
# A bar with the tray, in the theme asked for ($1: dark or light).
start_bar() {
  case "$bar" in
    waybar)
      local c="/home/$owner/.config/waybar" bg=#1e1e1e fg=#eeeeee gtk=Adwaita:dark
      [ "$1" = light ] && bg=#f4f4f4 fg=#202020 gtk=Adwaita
      install -d -o "$owner" -g "$owner" "$c"
      printf '{"layer": "top", "position": "top", "height": 30, "modules-right": ["tray", "clock"], "tray": {"icon-size": 21, "spacing": 8}}\n' >"$c/config.jsonc"
      printf '* { font-family: sans-serif; font-size: 13px; }\nwindow#waybar { background: %s; color: %s; }\n#tray, #clock { padding: 0 8px; }\n' "$bg" "$fg" >"$c/style.css"
      chown "$owner:" "$c/config.jsonc" "$c/style.css"
      # Through a script, so its log is kept (/tmp/corn-waybar.log).
      printf '#!/bin/sh\nexec env GTK_THEME=%s waybar -l debug >/tmp/corn-waybar.log 2>&1\n' "$gtk" >/usr/local/share/corn-vm/waybar.sh
      chmod 755 /usr/local/share/corn-vm/waybar.sh
      launch "/usr/local/share/corn-vm/waybar.sh"
      ;;
    noctalia)
      install -d -o "$owner" -g "$owner" "/home/$owner/.config/noctalia"
      printf '[bar.default]\nend = [ "tray", "clock" ]\n[theme]\nmode = "%s"\n' "$1" >"/home/$owner/.config/noctalia/config.toml"
      chown "$owner:" "/home/$owner/.config/noctalia/config.toml"
      launch "noctalia"
      ;;
    *) launch "python3 /usr/local/share/corn-vm/vm-tray.py watcher" ;;
  esac
}
stop_bar() {
  case "$bar" in
    waybar|noctalia) pkill -u "$owner" -x "$bar" ;;
    *) pkill -u "$owner" -f "vm-tray.py watcher" ;;
  esac
  within 10 bash -c "! runuser -u $owner -- env DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus busctl --user status org.kde.StatusNotifierWatcher >/dev/null 2>&1"
}
watcher_up() { as_owner busctl --user status org.kde.StatusNotifierWatcher >/dev/null 2>&1; }
watcher_comm() { as_owner busctl --user status org.kde.StatusNotifierWatcher 2>/dev/null | sed -n 's/^Comm=//p' | head -1; }

# The live session may have left a watcher of its own desktop (it is D-Bus activated): it goes, so the agent starts
# with none and the bar's comes late.
if watcher_up; then
  wpid=$(as_owner busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetConnectionUnixProcessID s org.kde.StatusNotifierWatcher | awk '{print $2}')
  note "a watcher was already running: $(cat /proc/"$wpid"/comm 2>/dev/null) (pid $wpid); it is stopped"
  kill "$wpid" 2>/dev/null
  within 10 bash -c "! runuser -u $owner -- env DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus busctl --user status org.kde.StatusNotifierWatcher >/dev/null 2>&1" \
    || note "it came back: $(watcher_comm)"
fi
user_ctl daemon-reload
user_ctl enable --now corn-control-agent.service >/dev/null 2>&1
check "the agent runs under its user unit" within 20 bash -c "systemctl --user -M $owner@ is-active -q corn-control-agent.service"
item=""
find_item() { item=$(tray item "$(agent_pid)"); [ -n "$item" ]; }
check "the agent serves a StatusNotifierItem before any bar runs" within 20 find_item
check "and waits for a watcher quietly" within 10 bash -c "journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep -q 'no StatusNotifierWatcher yet'"
# What the tray is asked and what it sends, to see what the bar read.
monitor=""
unique_of() { as_owner busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetNameOwner s "$1" 2>/dev/null | awk '{print $2}' | tr -d '"'; }
watch_tray() {
  [ -n "$monitor" ] && kill "$monitor" 2>/dev/null
  local unique
  unique=$(unique_of "$item")
  as_owner dbus-monitor --session "sender='$unique'" "destination='$unique'" >/root/tray-monitor.log 2>&1 &
  monitor=$!
  sleep 0.5
}
# What the bar asked the tray and which errors the tray answered, and the bar's own lines about the tray.
bar_diagnosis() {
  note "calls to the tray: $(grep -oE 'member=[A-Za-z]+' /root/tray-monitor.log | sort | uniq -c | tr -s ' \n' ' ')"
  note "errors from the tray: $(grep -oE 'error_name=[A-Za-z.]+' /root/tray-monitor.log | sort | uniq -c | tr -s ' \n' ' ')"
  note "refused: $(grep -A0 'AccessDenied' /root/tray-monitor.log | grep -oE 'destination=[^ ]+' | sort | uniq -c | tr -s ' \n' ' ') (the bar is $(unique_of org.kde.StatusNotifierWatcher))"
  [ "$bar" = waybar ] || return 0
  grep -iE 'tray|item|icon|dbusmenu|warn|error' /tmp/corn-waybar.log 2>/dev/null | tail -15 | sed 's/^/note: waybar: /'
  # Whether GdkPixbuf (through its sandboxed loaders) can read the icon at all, and what the sandbox needs.
  note "$(pacman -Q gdk-pixbuf2 glycin librsvg bubblewrap 2>&1 | tr '\n' ' ')"
  note "pixbuf: $(as_owner python3 -c 'import gi, sys
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import GdkPixbuf
for f in sys.argv[1:]:
    try: GdkPixbuf.Pixbuf.new_from_file_at_size(f, 22, 22); print(f, "loads")
    except Exception as e: print(f, "fails:", e)' /usr/local/share/icons/hicolor/scalable/apps/pl.mateusz.corncontrol.svg \
    "$(ls /usr/share/icons/hicolor/*/apps/*.png 2>/dev/null | head -1)" 2>&1 | tr '\n' ' ')"
  note "bwrap: $(as_owner bwrap --ro-bind / / --proc /proc --dev /dev --unshare-all --die-with-parent true 2>&1 | tr '\n' ' '; echo "exit ${PIPESTATUS[0]}")"
  note "proc: $(findmnt -no OPTIONS /proc) $(findmnt -rno TARGET -R /proc | tr '\n' ' ')"
  grep -A6 'Loader process' /tmp/corn-waybar.log 2>/dev/null | head -8 | sed 's/^/note: waybar loader: /'
  note "user namespaces: $(sysctl -n user.max_user_namespaces 2>&1) $(sysctl -n kernel.unprivileged_userns_clone 2>&1)"
}
# The bar's own connection (the watcher's owner) asked for the menu, and an answer listed the active block.
bar_read_menu() {
  local owner_name
  owner_name=$(unique_of org.kde.StatusNotifierWatcher)
  [ -n "$owner_name" ] && grep -q "sender=$owner_name -> destination=.*member=GetLayout" /root/tray-monitor.log \
    && grep -q '"Social: blocking"' /root/tray-monitor.log
}
watch_tray

start_bar dark
if [ "$bar" = waybar ] && ! within 60 watcher_up; then
  fail "waybar runs the tray (it started no StatusNotifierWatcher: its checks are skipped, a stand-in watcher takes its place)"
  note "waybar: $(journalctl -b --no-pager -o cat -n 5 _COMM=waybar | tr '\n' ' ')"
  tail -15 /tmp/corn-waybar.log 2>/dev/null | sed 's/^/note: waybar: /'
  stop_bar; bar=stand-in; start_bar dark
fi
check "a watcher runs ($bar: $(watcher_comm))" within 30 watcher_up
registered() { tray registered | grep -q "$item"; }
check "the icon is registered with the watcher" within 30 registered
check "the agent says so" within 10 bash -c "journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep -q 'registered with the StatusNotifierWatcher'"
tray menu "$item" >/root/menu.txt
note "menu: $(tr '\n' '|' </root/menu.txt)"
check "its menu lists the active blocks" bash -c "grep -qx 'Social: blocking' /root/menu.txt && grep -qx 'Shopping: blocking' /root/menu.txt"
check "and ends with Open corn-control, without Quit" bash -c "[ \"\$(tail -1 /root/menu.txt)\" = 'Open corn-control' ] && ! grep -qi quit /root/menu.txt"
check "its icon is the online one" test "$(tray icon "$item")" = pl.mateusz.corncontrol
sleep 1.2
check "another connection is refused" test "$(tray stranger "$item")" = org.freedesktop.DBus.Error.AccessDenied
sleep 1.2

# The bar's own view: a right click on the icon shows the menu.
ydotoold --socket-path=/tmp/.ydotool_socket >/root/ydotoold.log 2>&1 &
ydo=$!
export YDOTOOL_SOCKET=/tmp/.ydotool_socket
within 10 test -S "$YDOTOOL_SOCKET"
# Moves the pointer to $1,$2 (relative steps, read back from Hyprland until it is there).
point() {
  local i x y
  for i in $(seq 40); do
    read -r x y < <(as_owner hyprctl cursorpos 2>/dev/null | tr -d ',')
    [ -z "$x" ] && return 1
    local dx=$(($1 - x)) dy=$(($2 - y))
    [ ${dx#-} -le 1 ] && [ ${dy#-} -le 1 ] && return 0
    ydotool mousemove -x $(((dx > 60 || dx < -60) ? dx / 2 : dx)) -y $(((dy > 60 || dy < -60) ? dy / 2 : dy)) >/dev/null 2>&1
    sleep 0.05
  done
  return 1
}
key() { local k; for k in "$@"; do ydotool key "$k:1" "$k:0" >/dev/null 2>&1; sleep 0.2; done; }
# Opens the bar's menu of the icon with a right click and takes its screenshot (tray-menu-$1); the menu stays open.
icon_at=""
open_menu() {
  pkill -u "$owner" -x hyprland-welcome
  sleep 3
  grab "bar-$1" || { note "no screenshot from QEMU"; return 1; }
  icon_at=$(python3 /usr/local/share/corn-vm/vm-tray.py find-icon "/tmp/bar-$1.ppm")
  if [ -z "$icon_at" ]; then note "the icon wasn't found on the bar's screenshot"; shot "tray-bar-$1"; return 1; fi
  note "the icon is at $icon_at"
  point $icon_at || { note "the pointer didn't get to the icon"; return 1; }
  sleep 0.5
  ydotool click 0xC1 >/dev/null 2>&1
  sleep 1.5
  shot "tray-menu-$1"
  return 0
}
close_window() {
  as_owner hyprctl dispatch "hl.dsp.send_shortcut({mods=\"CTRL\", key=\"W\", window=\"address:$(address_of)\"})" >/dev/null
  within 15 bash -c "! pgrep -u $owner -x corn-control >/dev/null"
}
# The bar's menu and icon, by pointer and keyboard as a user would: the bar read the menu, "Open corn-control" in it
# opens one window, a left click on the icon opens it too.
through_bar() {
  if ! open_menu "$1"; then fail "the $bar menu opens on a right click on the icon"; bar_diagnosis; return; fi
  check "$bar asked for the menu itself and got the active block" within 5 bar_read_menu
  # Up from no selection is the menu's last item, "Open corn-control".
  key 103 28
  check "Open corn-control in $bar's menu opens the window" within 30 has_window
  sleep 4
  check "and only one" test "$(window_count)" = 1
  check "Ctrl+W closes the window the menu opened" close_window
  # The agent opens the window at most once every 2 s; the next open must not fall inside that.
  sleep 3
  # The compositor may have moved the pointer to the window.
  point $icon_at || note "the pointer didn't get back to the icon"
  sleep 0.5
  ydotool click 0xC0 >/dev/null 2>&1
  check "a left click on the icon in $bar opens the window" within 30 has_window
  check "Ctrl+W closes the window the click opened" close_window
  sleep 3
}
# Whether waybar's image loader read the named icon (with pixmaps given, waybar falls back to them without a word, so
# only the loader's own errors tell); and whether a loader started with SIGCHLD blocked, as waybar's threads have it,
# fails the same way outside waybar.
loader_note() {
  if grep -qE 'Loader process exited early|Could not load a pixbuf' /tmp/corn-waybar.log 2>/dev/null; then
    note "waybar's image loader failed ($(grep -m1 -oE 'Loader process exited early[^C]*|Could not load a pixbuf[^.]*' /tmp/corn-waybar.log)): it drew the pixmaps"
  else
    note "waybar's image loader reported no error: it drew the named icon"
  fi
  note "a GdkPixbuf load with SIGCHLD blocked: $(as_owner python3 -c 'import signal, gi
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import GdkPixbuf
signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGCHLD})
try: GdkPixbuf.Pixbuf.new_from_file_at_size("/usr/local/share/icons/hicolor/scalable/apps/pl.mateusz.corncontrol.svg", 22, 22); print("loads")
except Exception as e: print("fails:", str(e).split("Command:")[0])' 2>&1 | tr '\n' ' ')"
}
case "$bar" in waybar) through_bar dark; loader_note ;; *) note "no bar to click: the menu is only read over D-Bus" ;; esac
tray open "$item"
check "Open corn-control opens the window" within 30 has_window
check "outside the agent's unit (its own scope)" bash -c "systemctl --user -M $owner@ status \$(pgrep -u $owner -xo corn-control) 2>/dev/null | head -1 | grep -q '\.scope'"
check "with Wayland from the agent, though its unit has none" bash -c "tr '\0' '\n' </proc/\$(pgrep -u $owner -xo corn-control)/environ | grep -q '^WAYLAND_DISPLAY='"
tray open "$item"
sleep 4
check "opening it again leaves one window" test "$(window_count)" = 1
user_ctl restart corn-control-agent.service
check "the window stays when the agent restarts" bash -c "sleep 3; pgrep -u $owner -x corn-control >/dev/null"
check "the agent's icon comes back in $bar after it restarts" within 30 bash -c "i=\$(runuser -u $owner -- env DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus python3 /usr/local/share/corn-vm/vm-tray.py item \$(systemctl --user -M $owner@ show -p MainPID --value corn-control-agent.service)) && runuser -u $owner -- env DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus python3 /usr/local/share/corn-vm/vm-tray.py registered | grep -q \"\$i\""
find_item
watch_tray
close_window

step "the bar restarts"
registrations() { journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep -c 'registered with the StatusNotifierWatcher'; }
before=$(registrations)
stop_bar
check "the watcher is gone" bash -c "! runuser -u $owner -- env DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus busctl --user status org.kde.StatusNotifierWatcher >/dev/null 2>&1"
start_bar light
check "the icon returns after $bar restarts" within 60 registered
check "the agent registered again" test "$(registrations)" -gt "$before"
case "$bar" in waybar) through_bar light ;; esac

step "the daemon can't be reached"
systemctl stop corn-controld
check "the icon turns offline" within 60 bash -c "[ \"\$(runuser -u $owner -- env DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus python3 /usr/local/share/corn-vm/vm-tray.py icon $item)\" = pl.mateusz.corncontrol-offline ]"
check "and its menu says why" bash -c "runuser -u $owner -- env DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus python3 /usr/local/share/corn-vm/vm-tray.py menu $item | grep -qx \"corn-controld can't be reached\""
systemctl start corn-controld
check "it comes back online with the daemon" within 60 bash -c "[ \"\$(runuser -u $owner -- env DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus python3 /usr/local/share/corn-vm/vm-tray.py icon $item)\" = pl.mateusz.corncontrol ]"

step "the agent's CPU with the bar"
cg=/sys/fs/cgroup$(user_ctl show -p ControlGroup --value corn-control-agent.service)
u0=$(awk '/^usage_usec/ {print $2}' "$cg/cpu.stat"); pid=$(agent_pid)
s0=$(awk '/ctxt_switches/ {s += $2} END {print s}' /proc/"$pid"/task/*/status)
sleep 60
u1=$(awk '/^usage_usec/ {print $2}' "$cg/cpu.stat")
s1=$(awk '/ctxt_switches/ {s += $2} END {print s}' /proc/"$pid"/task/*/status)
echo "note: TRAYCPU the agent with $bar's tray: $(python3 -c "print(f'{($u1 - $u0) / 600000:.2f}')")% of one core over 60 s, $(python3 -c "print(f'{($s1 - $s0) / 60:.1f}')") wake-ups (context switches) per second, two blocks active, no browser"
tray_threads=$(for t in /proc/"$pid"/task/*; do [ "$(cat "$t/comm")" = tray ] && awk '/ctxt_switches/ {s += $2} END {print s}' "$t/status"; done)
note "the tray thread's context switches since the agent started: ${tray_threads:-none}"
journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep 'tray' | tail -12 | sed 's/^/note: agent: /'
stop_bar

step "Chromium without its switch, put right in the window"
if install_packages chromium >>/root/pacman.log 2>&1; then
  note "$(pacman -Q chromium)"
  install -Dm 755 /root/vm-press.py /usr/local/share/corn-vm/vm-press.py
  page=/usr/local/share/corn-vm/page.html
  echo '<!doctype html><title>Test page</title><p>test' >"$page"
  flags=/home/$owner/.config/chromium-flags.conf
  printf '# mine\n--disable-sync\n' >/root/flags-before
  install -D -o "$owner" -g "$owner" -m 600 /root/flags-before "$flags"
  press() { as_owner python3 /usr/local/share/corn-vm/vm-press.py "$@" | sed 's/^/note: /'; return "${PIPESTATUS[0]}"; }
  chromium_says() { as_owner cornctl status | grep -q "chromium (pid [0-9]*): $1"; }
  # As the package starts it: no switch for the agent on the command line.
  chromium() { launch "chromium --no-first-run --password-store=basic file://$page"; }
  no_chromium() { ! pgrep -u "$owner" -f /usr/lib/chromium/chromium >/dev/null; }
  quit_chromium() { pkill -u "$owner" -of /usr/lib/chromium/chromium; within 20 no_chromium; }
  chromium
  check "the agent can't read a Chromium started as the package does" within 60 chromium_says "unreadable: started without --force-renderer-accessibility"
  launch "corn-control"
  check "the window offers to fix it" press "Fix…" 40
  check "the file is unchanged until a click" cmp -s "$flags" /root/flags-before
  shot browsers-chromium
  check "a click adds the switch" press "Add the switch for Chromium"
  check "on a line of its own, after what was there" within 5 bash -c "{ cat /root/flags-before; echo --force-renderer-accessibility; } | cmp -s - '$flags'"
  quit_chromium
  # From now on a block needs to see addresses: an unreadable browser would be closed.
  sed 's|"social.test"|"social.test/feed"|' "/home/$owner/window-blocks.json" >"/home/$owner/window-paths.json"
  chown "$owner:" "/home/$owner/window-paths.json"
  as_owner cornctl import --from "/home/$owner/window-paths.json" >/root/import.log 2>&1 || { fail "a block with a path imported"; note "$(tail -1 /root/import.log)"; }
  chromium
  check "Chromium's own launcher starts it with the switch: the agent reads its pages" within 60 chromium_says "reading its pages"
  sleep 12
  check "and it stays open under a block with a path" chromium_says "reading its pages"
  as_owner cornctl status | grep 'chromium (pid' | sed 's/^/note: /'
  check "another click takes the switch out" press "Take the switch for Chromium out"
  check "and leaves the file as it was" within 5 cmp -s "$flags" /root/flags-before
  check "Chromium quits" quit_chromium
  check "the window ends" bash -c "pkill -u $owner -x corn-control; sleep 2; ! pgrep -u $owner -x corn-control >/dev/null"
  rm -f "$flags"
else
  fail "Chromium installed (internet)"; tail -3 /root/pacman.log | sed 's/^/note: /'
fi

# Noctalia, shorter: the icon registers with it after waybar went, and it reads the menu on a right click.
step "Noctalia"
noctalia_start=$SECONDS
if pacman -Q noctalia >/dev/null 2>&1 || install_packages noctalia >>/root/pacman.log 2>&1; then
  note "Noctalia: $(pacman -Q noctalia)"
  bar=noctalia
  before=$(registrations)
  start_bar dark
  if within 60 watcher_up; then
    check "the icon is registered with Noctalia's watcher" within 30 registered
    check "the agent registered with it" test "$(registrations)" -gt "$before"
    if open_menu noctalia-dark; then
      check "Noctalia asked for the menu itself and got the active block" within 5 bar_read_menu
      key 1
    else
      note "Noctalia's menu couldn't be opened by pointer here"
    fi
  else
    note "Noctalia didn't start a StatusNotifierWatcher: $(journalctl -b --no-pager -o cat -n 5 _COMM=noctalia | tr '\n' ' ')"
  fi
  stop_bar
  note "the Noctalia run took $((SECONDS - noctalia_start)) s, its install included"
else
  note "Noctalia can't be installed: $(tail -1 /root/pacman.log); not run"
fi
kill "$monitor" "$ydo" 2>/dev/null
finish
