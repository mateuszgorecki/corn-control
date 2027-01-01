#!/usr/bin/env bash
# The guest side of the agent's VM test (Linux/vm-test.sh --agent): runs as root in a CachyOS live session. Installs
# Hyprland, Zen and Chromium, the daemon and the agent (as the owner's user unit), starts a Hyprland session on tty1
# (software rendering) and a local web server, and checks that the agent makes blocked pages go away in real
# browsers while everything else stays, that the allowance stops counting while the user is idle (input comes from
# QEMU: a line `input: mouse` asks Linux/vm-test.py to move the VM's mouse), that a notification server gets the
# agent's notices, that Firefox from Arch's extra counts as one browser (its helper programs as none, for the agent
# and for the daemon), and that an app started by a script is closed while another program on the same interpreter
# stays. Ends with `PHASEA passed=N failed=M`.
#
# The packages need the internet; the pages come from the local server only (synthetic names in /etc/hosts).
set -uo pipefail
payload=http://10.0.2.2:8099
owner=liveuser
uid=$(id -u "$owner")
site=http://site.test:8080      # the exception of the "everything but" block; its /news is blocked by a path rule
other=http://other.test:8080    # caught by the "everything but" block
passed=0
failed=0
ok() { passed=$((passed + 1)); echo "ok: $*"; }
fail() { failed=$((failed + 1)); echo "FAIL: $*"; }
step() { echo "step: $*"; }
note() { echo "note: $*"; }
check() { local what=$1; shift; if "$@"; then ok "$what"; else fail "$what"; fi; }
within() { local end=$((SECONDS + $1)); shift; while ! "$@"; do [ $SECONDS -ge $end ] && return 1; sleep 0.2; done; }
finish() { echo "PHASEA passed=$passed failed=$failed"; }
# Asks the VM's host (Linux/vm-test.py) for input through QEMU: a mouse move and a Shift press.
input() { echo "input: mouse"; sleep 2; }
journal() { journalctl -b --no-pager -o cat -n "${2:-30}" "${@:3}" -u "$1" 2>&1 | sed 's/^/note: /'; }
agent_journal() { journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service "$@" 2>/dev/null; }

# --- the owner's session ---
runtime=/run/user/$uid
signature() { ls -t "$runtime/hypr/" 2>/dev/null | head -1; }
as_owner() {
  runuser -u "$owner" -- env XDG_RUNTIME_DIR="$runtime" HYPRLAND_INSTANCE_SIGNATURE="$(signature)" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus" WAYLAND_DISPLAY=wayland-1 "$@"
}
user_ctl() { systemctl --user -M "$owner@" "$@"; }
status() { as_owner cornctl status 2>&1; }
# Starts a program from Hyprland, as a keybinding would: it gets Hyprland's environment.
launch() { as_owner hyprctl dispatch "hl.dsp.exec_cmd(\"$1\")" >/dev/null; }
clients() { as_owner hyprctl -j clients 2>/dev/null; }
# The windows as "pid<TAB>title" lines.
windows() {
  clients | python3 -c 'import json, sys
for c in json.load(sys.stdin): print(str(c["pid"]) + "\t" + c["title"])' 2>/dev/null
}
has_title() { windows | grep -qF -- "$1"; }
no_title() { ! has_title "$1"; }
title_count() { windows | grep -cF -- "$1"; }
pid_running() { kill -0 "$1" 2>/dev/null; }
main_pid() { pgrep -u "$owner" -xo "$1"; }
agent_pid() { user_ctl show -p MainPID --value corn-control-agent.service; }
# Milliseconds since the epoch.
ms() { date +%s%3N; }

# The address of the window titled $1 (the first such).
address_of() { clients | python3 -c 'import json, sys
print(next(c["address"] for c in json.load(sys.stdin) if sys.argv[1] in c["title"]))' "$1" 2>/dev/null; }
# Sends a key combination to the window titled $1 (the test does that; the agent only ever sends Ctrl+W).
keys_to() { as_owner hyprctl dispatch "hl.dsp.send_shortcut({mods=\"$2\", key=\"$3\", window=\"address:$(address_of "$1")\"})" >/dev/null; }
closes() { agent_journal | grep -c "closed a tab of $1"; }

# Waits until a window titled $1 shows (up to $2 s), then until none does (up to $3 s), polling every 50 ms, and
# prints how long the page was visible. A page the agent closed (a new "closed a tab of $4" line) before its title
# ever showed counts as gone at once. Returns 1 when the page never showed or never went.
measure() {
  local title=$1 show=$2 gone=$3 before start shown end
  before=$(closes "$4")
  start=$(ms)
  while no_title "$title"; do
    if [ $(( $(ms) - start )) -gt $((show * 1000)) ]; then
      [ "$(closes "$4")" -gt "$before" ] && { note "\"$title\" went before its title showed"; last_timing=0; return 0; }
      note "\"$title\" never showed"; return 1
    fi
    sleep 0.05
  done
  shown=$(ms)
  while has_title "$title"; do [ $(( $(ms) - shown )) -gt $((gone * 1000)) ] && { note "\"$title\" still shows"; return 1; }; sleep 0.05; done
  end=$(ms)
  echo "note: TIMING \"$title\" went $((end - shown)) ms after its window showed it"
  last_timing=$((end - shown))
}
timings=()

step "packages (internet)"
if ! command -v Hyprland >/dev/null || ! command -v chromium >/dev/null || ! [ -x /opt/zen-browser-bin/zen-bin ] \
  || ! command -v mako >/dev/null || ! command -v mpv >/dev/null; then
  if pacman -Sy --noconfirm --needed hyprland chromium zen-browser-bin foot mako mpv >/root/pacman.log 2>&1; then
    ok "Hyprland, Chromium and Zen installed (internet)"
  else
    fail "Hyprland, Chromium and Zen installed (internet)"; tail -5 /root/pacman.log; finish; exit 1
  fi
else
  ok "Hyprland, Chromium and Zen installed (internet)"
fi
note "$(pacman -Q hyprland chromium zen-browser-bin mako mpv | tr '\n' ' ')"

step "daemon, agent and units"
for f in corn-controld cornctl corn-control-agent corn-controld.service corn-control-agent.service 60-corn-control.conf; do
  curl -fsS "$payload/$f" -o "/root/$f" || fail "download $f"
done
# The agent before this change, for the CPU comparison (vm-test.sh with CORN_VM_BEFORE).
curl -fsS "$payload/corn-control-agent-before" -o /root/corn-control-agent-before 2>/dev/null || rm -f /root/corn-control-agent-before
install -m 755 /root/corn-controld /root/cornctl /root/corn-control-agent /usr/local/bin/
install -m 644 /root/corn-controld.service /etc/systemd/system/
install -d /etc/systemd/user /etc/environment.d
install -m 644 /root/corn-control-agent.service /etc/systemd/user/
install -m 644 /root/60-corn-control.conf /etc/environment.d/
corn-controld --set-owner "$owner" >/dev/null
systemctl daemon-reload
systemctl enable --now corn-controld >/dev/null 2>&1
check "the daemon answers the owner" within 30 bash -c "runuser -u $owner -- cornctl status >/dev/null 2>&1"

# Two blocks: a path rule (site.test/news), and everything but the exception site.test. Both need to see addresses.
cat >"/home/$owner/agent-config.json" <<'EOF'
{"version": 1, "blocks": [
  {"id": "00000000-0000-4000-8000-0000000000b1", "name": "News", "enabled": true, "mode": "continuous",
   "web": ["site.test/news"], "exceptions": [], "segments": [], "continuousBreak": {"none": {}}, "lock": {"none": {}}, "apps": []},
  {"id": "00000000-0000-4000-8000-0000000000b2", "name": "Only the site", "enabled": true, "mode": "continuous",
   "web": ["*.*"], "exceptions": ["site.test"], "segments": [], "continuousBreak": {"none": {}}, "lock": {"none": {}}, "apps": []}
]}
EOF
# The same without anything that needs to see addresses.
echo '{"version": 1, "blocks": []}' >"/home/$owner/agent-none.json"
chown "$owner:" "/home/$owner/agent-config.json" "/home/$owner/agent-none.json"

step "local web server"
grep -q site.test /etc/hosts || echo "127.0.0.1 site.test other.test" >>/etc/hosts
mkdir -p /srv/corn-test/news /srv/corn-test/ok /srv/corn-test/decoy /srv/corn-test/opener
page() { printf '<!doctype html><html><head><title>%s</title></head><body><h1>%s</h1>%s</body></html>\n' "$1" "$1" "${3:-}" >"/srv/corn-test/$2/index.html"; }
page "News page" news
page "OK page" ok
printf '<!doctype html><html><head><title>Other page</title></head><body>other</body></html>\n' >/srv/corn-test/index.html
# Opens the blocked page in a tab of its own, which Zen (Gecko) loads in the background with the profile below.
page "Opener page" opener '<script>window.open("/news/");</script>'

# An allowed page that shows a blocked address in a text field and the blocked page in an iframe: never acted on.
page "Decoy page" decoy "<input type=url value=\"$site/news/\" style=\"width:40em\"><p>$site/news/</p><iframe src=\"$site/news/\" width=600 height=200></iframe>"
if ! pgrep -f "http.server 8080" >/dev/null; then
  systemd-run --quiet --unit=corn-test-web -p User=nobody /usr/bin/python3 -m http.server 8080 --bind 127.0.0.1 --directory /srv/corn-test
fi
check "the web server answers" within 15 bash -c "curl -fsS $site/ok/ | grep -q 'OK page'"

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
# Hyprland's welcome window takes room in the tiling: Chromium ignores keys in a very small window.
pkill -u "$owner" -x hyprland-welcome
# Another program's window, which nothing may touch.
pgrep -u "$owner" -f "foot --title=bystander" >/dev/null || launch "foot --title=bystander sleep infinity"
check "another program's window is there" within 20 has_title bystander
bystander=$(windows | awk -F'\t' '$2 == "bystander" {print $1; exit}')

# A real notification server, and a record of every notification sent to it and of its replies.
pkill -u "$owner" -x mako; pkill -u "$owner" -f "dbus-monitor --session"
launch mako
# mako, unless the live session's own server has the name already (the bus starts that one on demand).
check "a notification server answers" within 20 bash -c "runuser -u $owner -- env DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus \
  busctl --user call org.freedesktop.Notifications /org/freedesktop/Notifications org.freedesktop.Notifications GetServerInformation >/dev/null 2>&1"
note "notification server: $(as_owner busctl --user call org.freedesktop.Notifications /org/freedesktop/Notifications org.freedesktop.Notifications GetServerInformation 2>&1)"
notify_log=/home/$owner/notify.log
server=$(as_owner busctl --user call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus GetNameOwner s org.freedesktop.Notifications 2>/dev/null | sed -n 's/^s "\(.*\)"$/\1/p')
note "the notification server's bus name: ${server:-none}"
as_owner dbus-monitor --session "type='method_call',interface='org.freedesktop.Notifications',member='Notify'" \
  "type='method_return',sender='$server'" "type='error',sender='$server'" >"$notify_log" 2>&1 &
sleep 1
# How many notifications with the summary $1 and a body with $2 the server took: a Notify call counts only when the
# server answered it (its sender and serial in the reply's destination and reply_serial) with a notification ID.
notified() {
  python3 - "$notify_log" "$1" "$2" <<'PY'
import re, sys
messages, current = [], None
for line in open(sys.argv[1], errors="replace"):
    if line[:1] not in (" ", "\t", ""):
        current = {"head": line, "body": []}
        messages.append(current)
    elif current is not None:
        current["body"].append(line)
def field(head, name):
    m = re.search(r'\b' + name + r'=(\S+)', head)
    return m.group(1).rstrip(";") if m else None
taken = {}
for m in messages:
    if m["head"].startswith("method return"):
        ids = [int(x) for x in re.findall(r'^\s*uint32 (\d+)$', "".join(m["body"]), re.M)]
        taken[(field(m["head"], "destination"), field(m["head"], "reply_serial"))] = bool(ids and ids[0] > 0)
count = attempts = 0
for m in messages:
    if not m["head"].startswith("method call"):
        continue
    strings = re.findall(r'^\s*string "(.*)"$', "".join(m["body"]), re.M)
    if len(strings) >= 4 and re.fullmatch(sys.argv[2], strings[2]) and re.search(sys.argv[3], strings[3]):
        attempts += 1
        if taken.get((field(m["head"], "sender"), field(m["head"], "serial"))):
            count += 1
print(count)
print(f"note: \"{sys.argv[2]}\": {attempts} sent, {count} taken by the server", file=sys.stderr)
PY
}

step "the agent"
user_ctl daemon-reload
user_ctl enable --now corn-control-agent.service >/dev/null 2>&1
check "the agent runs under its user unit" within 20 bash -c "systemctl --user -M $owner@ is-active -q corn-control-agent.service"
check "the agent has CAP_WAKE_ALARM and nothing else" bash -c "grep -q '^CapEff:.*0000000800000000' /proc/\$(systemctl --user -M $owner@ show -p MainPID --value corn-control-agent.service)/status"
check "the agent gave Hyprland the accessibility settings" within 20 bash -c "journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep -q 'starts programs with GNOME_ACCESSIBILITY=1'"
as_owner cornctl import --from "/home/$owner/agent-config.json" >/dev/null 2>&1 || fail "importing the blocks"
check "status says the agent runs" within 30 bash -c "runuser -u $owner -- cornctl status | grep -q '^agent: running'"
status | sed -n '/^agent/,$s/^/note: /p' | head -5

step "the daemon takes usage reports only from the installed agent"
install -m 755 -o "$owner" /usr/local/bin/corn-control-agent "/home/$owner/agent-copy"
runuser -u "$owner" -- timeout 8 "/home/$owner/agent-copy" >/dev/null 2>&1
check "a copy of the agent in the home folder is refused" bash -c "journalctl -b --no-pager -o cat -u corn-controld | grep -q 'refused usage report.*it runs /home/$owner/agent-copy'"
journalctl -b --no-pager -o cat -u corn-controld | grep 'refused usage report' | tail -1 | sed 's/^/note: /'
check "the installed agent is still the one heard" bash -c "runuser -u $owner -- cornctl status | grep -q '^agent: running'"

step "Zen"
# Browsers of an earlier run of this script.
pkill -u "$owner" -x zen-bin; pkill -u "$owner" -f /usr/lib/chromium/chromium; sleep 2
zen_profile=/home/$owner/zen-test
rm -rf "$zen_profile"
install -d -o "$owner" "$zen_profile"
# No first-run pages; a page's window.open opens a background tab (the background-tab check).
cat >"$zen_profile/user.js" <<'EOF'
user_pref("browser.shell.checkDefaultBrowser", false);
user_pref("browser.aboutwelcome.enabled", false);
user_pref("zen.welcome-screen.seen", true);
user_pref("browser.startup.homepage_override.mstone", "ignore");
user_pref("startup.homepage_welcome_url", "");
user_pref("datareporting.policy.dataSubmissionEnabled", false);
user_pref("browser.sessionstore.resume_from_crash", false);
user_pref("browser.tabs.loadDivertedInBackground", true);
user_pref("dom.disable_open_during_load", false);
EOF
chown -R "$owner:" "$zen_profile"
zen() { launch "zen-browser --profile $zen_profile $*"; }
# Two tabs: the allowed page shows, the blocked one it opened waits in the background.
zen "$site/opener/"
check "Zen shows the allowed page" within 60 has_title "Opener page"
zen_pid=$(main_pid zen-bin)
note "zen-bin pid $zen_pid"
check "the agent reads Zen's pages" within 20 bash -c "runuser -u $owner -- cornctl status | grep -q 'zen-bin (pid $zen_pid): reading its pages'"
sleep 2
check "a blocked page in a background tab is left until it shows" bash -c "! journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep -q 'closed a tab of zen-bin (pid $zen_pid'"
keys_to "Opener page" CTRL Tab
if measure "News page" 10 10 zen-bin; then ok "switching to the background tab with the blocked page: it goes"; timings+=("zen-background:$last_timing"); else fail "switching to the background tab with the blocked page: it goes"; fi
check "the agent says it closed the tab" within 5 bash -c "journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep -q 'closed a tab of zen-bin.*site.test/news'"
agent_journal | grep 'closed a tab of zen-bin' | tail -1 | sed 's/^/note: /'
check "the allowed page stays" within 5 has_title "Opener page"

zen "$site/decoy/"
check "an allowed page with a blocked address in a field and an iframe stays" within 15 has_title "Decoy page"
sleep 3
check "it still stays 3 s later" has_title "Decoy page"

# A second window with the blocked path: it goes, the first window and its allowed page stay.
zen "--new-window $site/news/"
if measure "News page" 15 10 zen-bin; then ok "a blocked page in a second window goes"; timings+=("zen-window:$last_timing"); else fail "a blocked page in a second window goes"; fi
check "the first window still shows its pages" bash -c "runuser -u $owner -- env XDG_RUNTIME_DIR=$runtime HYPRLAND_INSTANCE_SIGNATURE=$(signature) hyprctl clients | grep -q 'Decoy page\|Opener page'"
check "Zen still runs" pid_running "$zen_pid"

# The exception: everything but site.test is blocked.
zen "--new-window $other/"
if measure "Other page" 15 10 zen-bin; then ok "a page outside the exception goes"; timings+=("zen-exception:$last_timing"); else fail "a page outside the exception goes"; fi
check "the allowed path of the same site stays" bash -c "runuser -u $owner -- env XDG_RUNTIME_DIR=$runtime HYPRLAND_INSTANCE_SIGNATURE=$(signature) hyprctl clients | grep -q 'Decoy page\|Opener page'"

step "Chromium"
# Zen's windows out of the way first: in a tile as small as a few Little Zen windows leave, Chromium ignores keys.
pkill -u "$owner" -x zen-bin
within 15 bash -c "! pgrep -u $owner -x zen-bin >/dev/null"
chrome_dir=/home/$owner/chromium-test
rm -rf "$chrome_dir" "$chrome_dir-plain"
chromium() { launch "chromium --user-data-dir=$chrome_dir --no-first-run --password-store=basic --force-renderer-accessibility $*"; }
chromium "$site/ok/"
check "Chromium shows the allowed page" within 60 has_title "OK page - Chromium"
chrome_pid=$(pgrep -u "$owner" -fo "user-data-dir=$chrome_dir ")
note "chromium pid $chrome_pid"
check "the agent reads Chromium's pages" within 30 bash -c "runuser -u $owner -- cornctl status | grep -q 'chromium (pid $chrome_pid): reading its pages'"
chromium "$site/news/"
if measure "News page - Chromium" 20 10 chromium; then ok "a blocked page in a new Chromium tab goes"; timings+=("chromium-tab:$last_timing"); else fail "a blocked page in a new Chromium tab goes"; fi
check "Chromium's allowed page stays" has_title "OK page - Chromium"
chromium "$other/"
if measure "Other page - Chromium" 20 10 chromium; then ok "Chromium: a page outside the exception goes"; timings+=("chromium-exception:$last_timing"); else fail "Chromium: a page outside the exception goes"; fi
check "Chromium still runs" pid_running "$chrome_pid"

step "how long a browser that just started takes until the agent reads it"
# From the start, with nothing of the browser in memory and a new profile. A browser that doesn't answer is closed after
# two reads without an answer in time or ten that show no page (`TierTracker`), also right after its start, as on macOS.
runs() { main_pid "$1" >/dev/null; }
# cold_start NAME COMMAND...: prints the times.
cold_start() {
  local name=$1 from pid seen read
  shift
  pkill -u "$owner" -xo "$name"; within 20 bash -c "! pgrep -u $owner -x $name >/dev/null"
  sync; echo 3 >/proc/sys/vm/drop_caches
  from=$(ms)
  launch "$*"
  within 30 runs "$name" || { note "COLD $name didn't start"; return; }
  pid=$(main_pid "$name")
  # Until it is read, or closed.
  within 60 bash -c "! kill -0 $pid 2>/dev/null || journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep -q '$name (pid $pid): reading its pages'"
  seen=$(journalctl -b --no-pager -o short-unix _SYSTEMD_USER_UNIT=corn-control-agent.service | awk -v p="browser $name (pid $pid," 'index($0, p) {printf "%d", $1 * 1000; exit}')
  read=$(journalctl -b --no-pager -o short-unix _SYSTEMD_USER_UNIT=corn-control-agent.service | awk -v p="$name (pid $pid): reading its pages" 'index($0, p) {printf "%d", $1 * 1000; exit}')
  if [ -z "$read" ]; then note "COLD $name: closed before it was read: $(agent_journal | grep "pid $pid" | tail -1)"; return; fi
  note "COLD $name: the agent saw it after $((seen - from)) ms and read its pages after $((read - from)) ms"
}
for run in 1 2 3; do
  rm -rf "$chrome_dir-cold" "$zen_profile-cold"
  install -d -o "$owner" "$zen_profile-cold"; install -o "$owner" -m 644 "$zen_profile/user.js" "$zen_profile-cold/"
  cold_start zen-bin "zen-browser --profile $zen_profile-cold $site/ok/"
  cold_start chromium "chromium --user-data-dir=$chrome_dir-cold --no-first-run --password-store=basic --force-renderer-accessibility $site/ok/"
done
pkill -u "$owner" -xo zen-bin; pkill -u "$owner" -xo chromium
within 20 bash -c "! pgrep -u $owner -x 'zen-bin|chromium' >/dev/null"
chromium "$site/ok/"
check "the first Chromium is open again" within 60 has_title "OK page - Chromium"
chrome_pid=$(pgrep -u "$owner" -fo "user-data-dir=$chrome_dir ")

step "a browser started without the accessibility switch"
plain() { launch "chromium --user-data-dir=$chrome_dir-plain --no-first-run --password-store=basic $*"; }
plain "$site/ok/"
plain_pid=
find_plain() { plain_pid=$(pgrep -u "$owner" -fo "user-data-dir=$chrome_dir-plain "); [ -n "$plain_pid" ]; }
within 30 find_plain
check "it is closed while a block needs to see addresses" within 40 bash -c "! pgrep -u $owner -f 'user-data-dir=$chrome_dir-plain ' >/dev/null"
agent_journal | grep -E 'closing browser chromium' | tail -1 | sed 's/^/note: /'
check "the agent says why" bash -c "journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep -q 'closing browser chromium.*started without --force-renderer-accessibility'"
as_owner cornctl import --from "/home/$owner/agent-none.json" >/dev/null 2>&1 || fail "importing no blocks"
sleep 3
plain "$site/ok/"
within 30 find_plain
sleep 8
check "without such a block it stays" bash -c "[ -n '$plain_pid' ] && kill -0 '$plain_pid' 2>/dev/null"
check "status says why it is unreadable" within 10 bash -c "runuser -u $owner -- cornctl status | grep -q 'chromium (pid $plain_pid): unreadable: started without --force-renderer-accessibility'"
status | grep -F "pid $plain_pid" | sed 's/^/note: /'
as_owner cornctl import --from "/home/$owner/agent-config.json" >/dev/null 2>&1 || fail "importing the blocks again"
check "with the block back it is closed" within 40 bash -c "! kill -0 '$plain_pid' 2>/dev/null"

step "the agent's idle CPU"
# Zen again, for this step and the later ones. A browser that just started and doesn't answer the agent's first reads is
# closed as unreadable: that says so here, with the agent's reason, and Zen is started once more, so the later checks
# don't fail for it.
zen_reads() { zen_pid=$(main_pid zen-bin); [ -n "$zen_pid" ] && status | grep -q "zen-bin (pid $zen_pid): reading its pages"; }
zen_again() { zen "$site/ok/"; within 60 has_title "OK page — "; within 20 zen_reads; }
if zen_again; then
  ok "Zen started again shows its page and is read"
else
  fail "Zen started again shows its page and is read"
  status | grep '(pid ' | sed 's/^/note: status: /'
  agent_journal | grep -E 'zen-bin|enforced once' | tail -12 | sed 's/^/note: agent: /'
  journalctl -b --no-pager -o cat -u corn-controld | grep 'closing zen-bin' | tail -3 | sed 's/^/note: daemon: /'
  windows | sed 's/^/note: window: /'
  note "load: $(cat /proc/loadavg); zen-bin's processes: $(pgrep -u "$owner" -x zen-bin | tr '\n' ' ')"
  zen_again
fi
note "zen-bin pid $zen_pid"
sleep 5
# CPU and context switches (the agent's wake-ups) of the running agent over 60 s; sets $cpu and $wakeups. The CPU time is the
# unit's cgroup's (cpu.stat: exact, all threads); the kernel's per-process ticks, which a process waking on a timer
# can be charged in whole, are printed next to it, and the threads' share (schedstat) after it.
agent_cpu() {
  local apid cg u0 u1 t0 t1 s0 s1 hz threads
  apid=$(agent_pid)
  cg=/sys/fs/cgroup$(systemctl --user -M "$owner@" show -p ControlGroup --value corn-control-agent.service)
  switches() { cat /proc/"$apid"/task/*/status 2>/dev/null | awk '/ctxt_switches/ {s += $2} END {print s}'; }
  usage() { awk '$1 == "usage_usec" {print $2}' "$cg/cpu.stat"; }
  # Per thread: name and nanoseconds on a CPU.
  threads() { for t in /proc/"$apid"/task/*; do printf '%s %s %s\n' "${t##*/}" "$(tr ' ' _ < "$t/comm")" "$(cut -d' ' -f1 "$t/schedstat")"; done 2>/dev/null; }
  threads > /tmp/threads0
  read -r t0 < <(awk '{print $14 + $15}' "/proc/$apid/stat"); s0=$(switches); u0=$(usage)
  sleep 60
  read -r t1 < <(awk '{print $14 + $15}' "/proc/$apid/stat"); s1=$(switches); u1=$(usage)
  threads > /tmp/threads1
  hz=$(getconf CLK_TCK)
  cpu=$(python3 -c "print(f'{($u1 - $u0) / 1e6 / 60 * 100:.2f}')")
  wakeups=$(python3 -c "print(f'{($s1 - $s0) / 60:.1f}')")
  echo "note: CPU $1: ${cpu}% of one core over 60 s (its process's ticks: $(python3 -c "print(f'{($t1 - $t0) / $hz / 60 * 100:.2f}')")%), $wakeups wake-ups (context switches) per second, with Zen and Chromium open and two blocks active"
  threads=$(python3 - /tmp/threads0 /tmp/threads1 <<'PY2'
import sys
def load(p): return {l.split()[0]: (l.split()[1], int(l.split()[2])) for l in open(p) if len(l.split()) == 3}
a, b = load(sys.argv[1]), load(sys.argv[2])
by = {}
for tid, (name, ns) in b.items():
    by[name] = by.get(name, 0) + ns - a.get(tid, (name, 0))[1]
print(", ".join(f"{n} {ns / 1e6:.0f} ms" for n, ns in sorted(by.items(), key=lambda x: -x[1])))
PY2
)
  echo "note: CPU $1 by thread (threads alive at the end): $threads"
}
# Waits until the agent unit runs a new process after its executable was replaced, and has enforced once.
agent_replaced() {
  local old=$1
  within 30 bash -c "p=\$(systemctl --user -M $owner@ show -p MainPID --value corn-control-agent.service); [ \"\$p\" != 0 ] && [ \"\$p\" != $old ]"
  sleep 15
}
if [ -f /root/corn-control-agent-before ]; then
  old=$(agent_pid)
  install -m 755 /root/corn-control-agent-before /usr/local/bin/corn-control-agent
  agent_replaced "$old"
  agent_cpu "before (the agent of the base commit)"
  before_cpu=$cpu before_wakeups=$wakeups
  old=$(agent_pid)
  install -m 755 /root/corn-control-agent /usr/local/bin/corn-control-agent
  agent_replaced "$old"
  note "CPU before: ${before_cpu}%"
fi
agent_cpu "idle agent"
# The aim is 0.5%: most of what is left is the 1 s tick and the exchange with the daemon every 2 s, dearer in this
# nested VM than on real hardware (Linux/README.md, "Findings").
note "aim: below 0.5% of one core: $(python3 -c "print('met' if $cpu < 0.5 else 'not met in this VM')")"
if [ -n "${before_cpu:-}" ]; then
  check "the idle agent uses less CPU than the base commit's" python3 -c "import sys; sys.exit(0 if $cpu < $before_cpu else 1)"
  check "and wakes up less often" python3 -c "import sys; sys.exit(0 if $wakeups < $before_wakeups else 1)"
fi

step "idle time"
# A third block counts an allowance for a video player; a video plays in it with nobody at the keyboard.
python3 - "/home/$owner/agent-config.json" "/home/$owner/agent-allowance.json" <<'PY'
import json, sys
config = json.load(open(sys.argv[1]))
config["blocks"].append({"id": "00000000-0000-4000-8000-0000000000b3", "name": "Watching", "enabled": True, "mode": "continuous",
    "web": [], "exceptions": [], "segments": [], "continuousBreak": {"allowance": {"minutes": 9, "reset": "day"}},
    "lock": {"none": {}}, "apps": [{"binary": {"path": "/usr/bin/mpv"}}]})
json.dump(config, open(sys.argv[2], "w"))
PY
chown "$owner:" "/home/$owner/agent-allowance.json"
as_owner cornctl import --from "/home/$owner/agent-allowance.json" >/dev/null 2>&1 || fail "importing the allowance block"
check "the agent reads the user's idle time from Hyprland, inhibitors not counting" within 10 bash -c "journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep -q 'idle time from the compositor.s input (ext-idle-notify v2, inhibitors don.t count)'"
status | grep '^  user:' | sed 's/^/note: /'
video() { launch "mpv --no-config --vo=wlshm --loop-file=inf --title=$1 --stop-screensaver=$2 av://lavfi:testsrc=size=320x240:rate=5"; }
lines() { agent_journal | wc -l; }
since() { agent_journal | tail -n +"$(( $1 + 1 ))"; }
logged_since() { since "$1" | grep -q -- "$2"; }
# The idle and resume checks for one video window titled $1.
idle_round() {
  local title=$1 mark start
  input
  check "$title: the allowance of Watching counts while the video has focus" within 15 bash -c "journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service -n 20 | grep -q 'counting allowance of Watching'"
  mark=$(lines); start=$SECONDS
  check "$title: 180 s without input make the user idle" within 215 logged_since "$mark" "user: idle (no input for 180 s)"
  check "$title: and the allowance stops counting" within 5 logged_since "$mark" "counting no allowance"
  note "$title: idle after $((SECONDS - start)) s without input"
  check "$title: not before 180 s" test $((SECONDS - start)) -ge 175
  sleep 10
  check "$title: it stays stopped while nobody types" bash -c "! journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | tail -n +$((mark + 1)) | grep -q 'counting allowance of Watching'"
  status | grep -E '^  user:|Watching' | sed 's/^/note: /'
  mark=$(lines)
  input
  check "$title: input makes the user active again" within 10 logged_since "$mark" "user: active"
  check "$title: and the allowance counts again" within 5 logged_since "$mark" "counting allowance of Watching"
}
video idle-video no
check "a video plays" within 30 has_title idle-video
idle_round idle-video
pkill -u "$owner" -x mpv

step "an idle inhibitor"
video inhibit-video always
check "a video that inhibits idle plays" within 30 has_title inhibit-video
check "Hyprland says it inhibits idle" within 15 bash -c "runuser -u $owner -- env XDG_RUNTIME_DIR=$runtime HYPRLAND_INSTANCE_SIGNATURE=$(signature) hyprctl -j clients | python3 -c 'import json, sys; sys.exit(0 if any(c[\"title\"] == \"inhibit-video\" and c.get(\"inhibitingIdle\") for c in json.load(sys.stdin)) else 1)'"
idle_round inhibit-video
pkill -u "$owner" -x mpv
as_owner cornctl import --from "/home/$owner/agent-config.json" >/dev/null 2>&1 || fail "importing the blocks again"

step "notifications"
check "the planned notice reached the server once" test "$(notified 'Watching: [0-9]+ min left' 'Then its rules block')" = 1
check "a closed Zen tab of News was told once" test "$(notified 'News closed a tab' 'its tab in zen-bin')" = 1
check "a closed Chromium tab of News was told once" test "$(notified 'News closed a tab' 'its tab in chromium')" = 1
check "a closed tab outside the exception was told" test "$(notified 'Only the site closed a tab' 'other.test is blocked by Only the site')" -ge 1
check "the browser started without the switch was told once, naming the block, with what to do" \
  test "$(notified '(News|Only the site) closed chromium' '^(News|Only the site) has paths or exceptions.*started without accessibility settings.*--force-renderer-accessibility')" = 1
check "no notice carries a page's path" bash -c "! grep -q 'site.test/news\|other.test/' $notify_log"
grep -A6 'method call' "$notify_log" | grep -E '^ *string "' | grep -v '^ *string "CornControl"$\|^ *string ""$' | sed 's/^ */note: /'

step "the agent killed"
old=$(agent_pid)
user_ctl kill -s KILL corn-control-agent.service
check "it comes back" within 15 bash -c "p=\$(systemctl --user -M $owner@ show -p MainPID --value corn-control-agent.service); [ \"\$p\" != 0 ] && [ \"\$p\" != $old ]"
zen "--new-window $site/news/"
if measure "News page" 20 10 zen-bin; then ok "the restarted agent makes a blocked page go"; else fail "the restarted agent makes a blocked page go"; fi

step "the agent held down"
user_ctl kill -s STOP corn-control-agent.service
held=$(date +%s)
check "Zen and Chromium are open" bash -c "kill -0 '$zen_pid' '$chrome_pid' 2>/dev/null"
check "while it is silent the daemon closes Zen (silence limit 60 s)" within 100 bash -c "! kill -0 $zen_pid 2>/dev/null"
note "Zen closed $(( $(date +%s) - held )) s after the agent stopped"
check "and Chromium" within 20 bash -c "! kill -0 $chrome_pid 2>/dev/null"
journalctl -b --no-pager -o cat -u corn-controld | grep -E 'closing (zen-bin|chromium)' | tail -2 | sed 's/^/note: /'
user_ctl kill -s CONT corn-control-agent.service
check "the agent runs again" within 30 bash -c "runuser -u $owner -- cornctl status | grep -q '^agent: running'"

step "Firefox from Arch extra: one browser"
# Firefox runs helper programs of its own beside libxul.so (crashhelper, and others): none of them is a browser.
if pacman -S --noconfirm --needed extra/firefox >/root/pacman-firefox.log 2>&1; then
  ok "Firefox from extra installed (internet)"
  note "$(pacman -Qi firefox | grep -E '^(Version|Packager)' | tr -s ' ' | tr '\n' ' ')"
  ff_profile=/home/$owner/firefox-test
  rm -rf "$ff_profile"
  install -d -o "$owner" "$ff_profile"
  cp "$zen_profile/user.js" "$ff_profile/user.js"
  chown -R "$owner:" "$ff_profile"
  launch "firefox --profile $ff_profile $site/ok/"
  check "Firefox shows the allowed page" within 60 has_title "Mozilla Firefox"
  ff_pid=$(main_pid firefox)
  note "firefox pid $ff_pid"
  sleep 5
  for p in $(pgrep -u "$owner" -f /usr/lib/firefox/); do
    note "firefox's process $p: $(readlink "/proc/$p/exe") $(tr '\0' ' ' <"/proc/$p/cmdline" | cut -c1-100)"
  done
  pgrep -u "$owner" -x crashhelper >/dev/null && note "crashhelper runs: $(pgrep -u "$owner" -x crashhelper | tr '\n' ' ')"
  check "the agent reads Firefox's pages" within 30 bash -c "runuser -u $owner -- cornctl status | grep -q 'firefox (pid $ff_pid): reading its pages'"
  status | grep -E '^  [^ ].* \(pid [0-9]+\): ' | sed 's/^/note: status: /'
  check "the agent reports Firefox as one browser" test "$(status | grep -cE '^  firefox \(pid [0-9]+\): ')" = 1
  helpers='crashhelper|crashreporter|pingsender|gfxtest|updater|chrome_crashpad_handler|chrome-sandbox'
  check "and none of its helper programs" bash -c "! runuser -u $owner -- cornctl status | grep -qE '^  ($helpers) \(pid'"
  check "the agent never saw a helper program as a browser" bash -c "! journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep -qE 'browser ($helpers) \(pid'"
  # The daemon's view: with the agent held, it closes the browsers, and only those.
  user_ctl kill -s STOP corn-control-agent.service
  check "with the agent held the daemon closes Firefox" within 100 bash -c "! kill -0 $ff_pid 2>/dev/null"
  journalctl -b --no-pager -o cat -u corn-controld | grep -E 'closing firefox' | tail -1 | sed 's/^/note: /'
  check "and no helper program of a browser" bash -c "! journalctl -b --no-pager -o cat -u corn-controld | grep -qE 'closing ($helpers) \(pid'"
  user_ctl kill -s CONT corn-control-agent.service
  check "the agent runs again" within 30 bash -c "runuser -u $owner -- cornctl status | grep -q '^agent: running'"
  pkill -u "$owner" -f /usr/lib/firefox/
else
  fail "Firefox from extra installed (internet)"; tail -5 /root/pacman-firefox.log | sed 's/^/note: /'
fi

step "an app started by a script"
# A synthetic app as packages lay them out: its program in a folder of its own, started by a script in /usr/bin.
# The chooser asks for such a script (it knows only a few apps' scripts; Linux/window-test.py checks the question), so
# the user adds the app by its program, as "Add Running App" or "Add Executable" store it. A rule for the script and
# for its interpreter close nothing.
install -d /usr/lib/corn-synthapp
install -m 755 /usr/bin/sleep /usr/lib/corn-synthapp/corn-synthapp
printf '#!/bin/sh\n# Starts the synthetic app.\nexec /usr/lib/corn-synthapp/corn-synthapp "$@"\n' >/usr/bin/corn-synthapp
chmod 755 /usr/bin/corn-synthapp
# Another program on the same interpreter.
printf '#!/bin/sh\nwhile :; do sleep 1; done\n' >"/home/$owner/corn-other.sh"
chmod 755 "/home/$owner/corn-other.sh"; chown "$owner:" "/home/$owner/corn-other.sh"
launch "/usr/bin/corn-synthapp 600"
launch "/home/$owner/corn-other.sh"
app_pid=; other_pid=
within 15 bash -c "pgrep -u $owner -x corn-synthapp >/dev/null && pgrep -u $owner -f corn-other.sh >/dev/null"
app_pid=$(pgrep -u "$owner" -xo corn-synthapp); other_pid=$(pgrep -u "$owner" -fo corn-other.sh)
note "the app: pid $app_pid, $(readlink "/proc/$app_pid/exe"); the other script: pid $other_pid, $(readlink "/proc/$other_pid/exe")"
check "the app runs as its own program" test "$(readlink "/proc/$app_pid/exe")" = /usr/lib/corn-synthapp/corn-synthapp
check "the other script runs on the shell" bash -c "readlink /proc/$other_pid/exe | grep -qE '/(ba|da)?sh$'"
python3 - "/home/$owner/agent-config.json" "/home/$owner/agent-script.json" <<'PY'
import json, sys
config = json.load(open(sys.argv[1]))
config["blocks"].append({"id": "00000000-0000-4000-8000-0000000000b4", "name": "Script app", "enabled": True,
    "mode": "continuous", "web": [], "exceptions": [], "segments": [], "continuousBreak": {"none": {}}, "lock": {"none": {}},
    "apps": [{"binary": {"path": "/usr/lib/corn-synthapp/corn-synthapp"}}, {"binary": {"path": "/usr/bin/corn-synthapp"}},
             {"binary": {"path": "/usr/bin/sh"}}, {"binary": {"path": "/usr/bin/bash"}}]})
json.dump(config, open(sys.argv[2], "w"))
PY
chown "$owner:" "/home/$owner/agent-script.json"
as_owner cornctl import --from "/home/$owner/agent-script.json" >/dev/null 2>&1 || fail "importing the script app's block"
check "the blocked app started by a script is closed" within 15 bash -c "! kill -0 $app_pid 2>/dev/null"
journalctl -b --no-pager -o cat -u corn-controld | grep -E 'closing corn-synthapp' | tail -1 | sed 's/^/note: /'
sleep 8
check "another program on the same interpreter is not" pid_running "$other_pid"
check "the daemon closed nothing on the shell" bash -c "! journalctl -b --no-pager -o cat -u corn-controld | grep -qE 'closing (ba|da)?sh '"
listed=$(as_owner cornctl list 2>&1)
grep 'not enforced' <<<"$listed" | sed 's/^/note: /'
check "cornctl list shows the script's rule as closing nothing" \
  test "$(grep -c 'corn-synthapp.*a script, which never runs as a program of its own (closes nothing)' <<<"$listed")" = 1
check "and the interpreters' rules as never enforced" \
  test "$(grep -c 'an interpreter, which would close every program that runs on it' <<<"$listed")" = 2
launch "/usr/bin/corn-synthapp 600"
sleep 2
check "started again by its script, it is closed again" within 15 bash -c "! pgrep -u $owner -x corn-synthapp >/dev/null"
kill "$other_pid" 2>/dev/null
as_owner cornctl import --from "/home/$owner/agent-config.json" >/dev/null 2>&1 || fail "importing the blocks again"

step "nothing else touched"
check "the other program's window is still there" has_title bystander
check "and its process is the same" pid_running "$bystander"
check "the agent never logged a page with its query" bash -c "! journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep 'closed a tab' | grep -q '?'"
for t in "${timings[@]}"; do echo "note: TIMING ${t%%:*}: ${t##*:} ms from the page showing to its window not showing it"; done
# The agent's first stage took 0 to 315 ms for these: about a second more is the limit.
for t in "${timings[@]}"; do check "${t%%:*} within 1.4 s" test "${t##*:}" -le 1400; done
pkill -u "$owner" -f "dbus-monitor --session"
agent_journal | grep -E 'closed a tab' | sed 's/^/note: /'
finish
