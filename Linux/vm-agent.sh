#!/usr/bin/env bash
# The guest side of the agent's VM test (Linux/vm-test.sh --agent): runs as root in a CachyOS live session. Installs
# Hyprland, Zen and Chromium, the daemon and the agent (as the owner's user unit), starts a Hyprland session on tty1
# (software rendering) and a local web server, and checks that the agent makes blocked pages go away in real
# browsers while everything else stays. Ends with `PHASEA passed=N failed=M`.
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
if ! command -v Hyprland >/dev/null || ! command -v chromium >/dev/null || ! [ -x /opt/zen-browser-bin/zen-bin ]; then
  if pacman -Sy --noconfirm --needed hyprland chromium zen-browser-bin foot >/root/pacman.log 2>&1; then
    ok "Hyprland, Chromium and Zen installed (internet)"
  else
    fail "Hyprland, Chromium and Zen installed (internet)"; tail -5 /root/pacman.log; finish; exit 1
  fi
else
  ok "Hyprland, Chromium and Zen installed (internet)"
fi
note "$(pacman -Q hyprland chromium zen-browser-bin | tr '\n' ' ')"

step "daemon, agent and units"
for f in corn-controld cornctl corn-control-agent corn-controld.service corn-control-agent.service 60-corn-control.conf; do
  curl -fsS "$payload/$f" -o "/root/$f" || fail "download $f"
done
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
zen "$site/ok/"
within 60 has_title "OK page — "
zen_pid=$(main_pid zen-bin)
note "zen-bin pid $zen_pid"
sleep 5
apid=$(agent_pid)
read -r t0 < <(awk '{print $14 + $15}' "/proc/$apid/stat")
sleep 30
read -r t1 < <(awk '{print $14 + $15}' "/proc/$apid/stat")
hz=$(getconf CLK_TCK)
cpu=$(python3 -c "print(f'{($t1 - $t0) / $hz / 30 * 100:.2f}')")
echo "note: CPU idle agent: ${cpu}% of one core over 30 s with Zen and Chromium open and two blocks active"
check "the idle agent stays under 5% of one core" python3 -c "import sys; sys.exit(0 if $cpu < 5 else 1)"

step "the agent killed"
old=$apid
user_ctl kill -s KILL corn-control-agent.service
check "it comes back" within 15 bash -c "p=\$(systemctl --user -M $owner@ show -p MainPID --value corn-control-agent.service); [ \"\$p\" != 0 ] && [ \"\$p\" != $old ]"
zen "--new-window $site/news/"
if measure "News page" 20 10 zen-bin; then ok "the restarted agent makes a blocked page go"; else fail "the restarted agent makes a blocked page go"; fi

step "the agent held down"
user_ctl kill -s STOP corn-control-agent.service
held=$(date +%s)
check "while it is silent the daemon closes Zen (silence limit 60 s)" within 100 bash -c "! kill -0 $zen_pid 2>/dev/null"
note "Zen closed $(( $(date +%s) - held )) s after the agent stopped"
check "and Chromium" within 20 bash -c "! kill -0 $chrome_pid 2>/dev/null"
journalctl -b --no-pager -o cat -u corn-controld | grep -E 'closing (zen-bin|chromium)' | tail -2 | sed 's/^/note: /'
user_ctl kill -s CONT corn-control-agent.service
check "the agent runs again" within 30 bash -c "runuser -u $owner -- cornctl status | grep -q '^agent: running'"

step "nothing else touched"
check "the other program's window is still there" has_title bystander
check "and its process is the same" pid_running "$bystander"
check "the agent never logged a page with its query" bash -c "! journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep 'closed a tab' | grep -q '?'"
for t in "${timings[@]}"; do echo "note: TIMING ${t%%:*}: ${t##*:} ms from the page showing to its window not showing it"; done
agent_journal | grep -E 'closed a tab' | sed 's/^/note: /'
finish
