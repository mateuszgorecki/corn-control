#!/usr/bin/env bash
# The guest side of the package's VM test (Linux/vm-test.sh --package): runs as root in a CachyOS live session whose
# overlay survives a reboot, on a processor without AVX2. Installs the package with pacman, does the owner step and
# checks what the package promises (Linux/README.md); every phase but the last ends with a reboot.
#
#   1  installing changes nothing; files of an installation by hand are named; removal before any filter; the owner
#      step; the four programs run; a locked block, the filters and a VPN; an update with a sampler on the pin and an
#      open browser; kill -9; removal with everything on, with the daemon frozen and a VPN with an odd name, and in the
#      middle of a setup
#   2  a boot with the daemon killed again and again keeps the pin; then the daemon is disabled
#   3  names resolve without it; then it is masked
#   4  names resolve; then its executable is garbage
#   5  names resolve; then a library is missing
#   6  names resolve; removal with the daemon broken, before and after a release; then dnscrypt-proxy is gone
#   7  names resolve; dnscrypt-proxy forced out with pacman -Rdd; a last removal
#   8  nothing is left after a reboot
#
# Names here avoid corn-control, so everything called so is the package's. Synthetic data only; packages, the encrypted
# upstream and the block lists need the internet.
set -uo pipefail
phase=${1:?usage: vm-package.sh phaseN}
payload=http://10.0.2.2:8099
curl -fsS "$payload/vm-dns-lib.sh" -o /root/vm-dns-lib.sh
# shellcheck source=Linux/vm-dns-lib.sh
. /root/vm-dns-lib.sh
note() { sed 's/^/note: /'; }
uid=$(id -u "$owner")
runtime=/run/user/$uid
package=/root/package-1.pkg.tar.zst
newer=/root/package-2.pkg.tar.zst
kept=/var/lib/corn-control

# --- the package ---
install_package() { pacman -U --noconfirm "$1" >/root/install.log 2>&1; }
remove_package() { pacman -R --noconfirm corn-control >/root/remove.log 2>&1; }
# As the owner does it: through sudo, which names who called it.
owner_step() { SUDO_USER=$owner corn-control-setup >/root/setup.log 2>&1; }
daemon_runs() { systemctl is-active -q corn-controld.service && status | grep -q '^resolver:'; }
# Everything with the package's name outside the folder that stays, and in what the system knows.
names=(\( -iname '*corn-control*' -o -iname '*corncontrol*' -o -iname '*corn_control*' -o -iname 'cornctl*' \))
leftovers() {
  # shellcheck disable=SC2038
  find / -xdev \( -path /proc -o -path /sys -o -path /root -o -path /run/archiso -o -path /run/miso -o -path "$kept" -o -path /var/cache/pacman \
    -o -path /var/log \) -prune -o "${names[@]}" -print 2>/dev/null
  # /run/archiso holds the live session's own overlay, with the store that stays.
  find /run /tmp -path /run/archiso -prune -o "${names[@]}" -print 2>/dev/null
  grep -rIl -i 'corn-control' /etc 2>/dev/null
  systemctl list-units --all --plain --no-legend '*corn*' 2>/dev/null
  systemctl list-unit-files --no-legend '*corn*' 2>/dev/null
  if [ -S "$runtime/systemd/private" ]; then
    runuser -u "$owner" -- env XDG_RUNTIME_DIR="$runtime" systemctl --user list-units --all --plain --no-legend '*corn*' 2>/dev/null
  fi
  pgrep -af 'corn-control|cornctl' | grep -v pgrep
  if table; then echo "the firewall table"; fi
}
nothing_left() { [ -z "$(leftovers)" ]; }
# After a removal: a free name resolves, the system is as before, the named folder stays.
gone() {
  local what=$1
  dns_check "$what: a free name resolves (internet)" within 20 fresh_resolves "$free"
  check "$what: the block's domain resolves again" within 10 resolves "$blocked"
  check "$what: system DNS doesn't ask 127.0.0.1" bash -c '! resolvectl dns | grep -q "127\.0\.0\.1"'
  check "$what: nothing of corn-control is left except $kept" within 10 nothing_left
  leftovers | head -20 | note
  check "$what: the browser policies are as before" policies_as_before
  policies_as_before || diff <(policy_tree) /root/policies-before.txt | note
  check "$what: NetworkManager's configuration is as before" nm_as_before
  check "$what: nftables' ruleset is as before" nft_as_before
  nft_as_before || diff <(nft_ruleset) /root/nft-before.txt | head -20 | note
  check "$what: the message names the folder that stays" grep -q "sudo rm -r $kept" /root/remove.log
  check "$what: the configuration stays" [ -s "$kept/state.json" ]
}
links_as_before() {
  check "$1: every link's DNS servers are as before" within 30 dns_as_before
  dns_as_before || diff <(resolvectl dns) /root/baseline-dns-all.txt | note
}
# A link whose name holds what JSON and patterns treat specially, with DNS for every domain as a VPN client sets it.
odd='wg{"v\[*'
odd_up() {
  ip link add "$odd" type dummy && nmcli device set "$odd" managed no >/dev/null 2>&1
  ip addr add 10.96.0.2/24 dev "$odd" && ip link set "$odd" up && odd_index=$(cat "/sys/class/net/$odd/ifindex") \
    && resolvectl dns "$odd_index" 10.96.0.1 && resolvectl domain "$odd_index" '~.' corp.example && resolvectl default-route "$odd_index" yes
}
odd_dns() { resolvectl dns "$odd_index"; resolvectl domain "$odd_index"; resolvectl default-route "$odd_index"; }
odd_cleared() { ! resolvectl dns "$odd_index" | grep -q '10\.96\.0\.1'; }
odd_as_before() { [ "$(odd_dns)" = "$odd_before" ]; }

# The block is there, blocks and is locked.
locked() { ! as_owner cornctl disable "VM test" >/root/disable.log 2>&1 && as_owner cornctl list | grep -q "VM test"; }
goes_on() {
  check "$1: the owner step" owner_step
  working_check "$1: the filters and the block are back by themselves (internet: upstream)" 240
  check "$1: the block is still locked" locked
  if ! locked; then note </root/disable.log; as_owner cornctl list | note; fi
}

# --- after a boot without a working daemon ---
rescued() { ! any_dropin && no_table && ! global_local && resolves "$free"; }
names_back() {
  local up
  read -r up _ </proc/uptime; up=${up%.*}
  echo "note: the check starts $up s after boot"
  dns_check "$1: names resolve again within 110 s of the boot" within $((up < 110 ? 110 - up : 1)) rescued
  read -r up _ </proc/uptime
  echo "note: names resolve ${up%.*} s after boot"
  journalctl -b --no-pager -o short-monotonic -u corn-control-rescue | tail -5 | note
}
reboot_now() { finish; sync; systemctl reboot; sleep 90; exit 0; }

# --- the owner's session ---
signature() { ls -t "$runtime/hypr/" 2>/dev/null | head -1; }
in_session() {
  runuser -u "$owner" -- env XDG_RUNTIME_DIR="$runtime" HYPRLAND_INSTANCE_SIGNATURE="$(signature)" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus" WAYLAND_DISPLAY=wayland-1 "$@"
}
hyprland_answers() { [ -n "$(signature)" ] && in_session hyprctl version >/dev/null 2>&1; }
launch() { in_session hyprctl dispatch "hl.dsp.exec_cmd(\"$1\")" >/dev/null; }
# The windows as "pid<TAB>class<TAB>title" lines.
windows() {
  in_session hyprctl -j clients 2>/dev/null | python3 -c 'import json, sys
for c in json.load(sys.stdin): print(str(c["pid"]) + "\t" + c["class"] + "\t" + c["title"])' 2>/dev/null
}
has_window() { windows | grep -qF -- "$1"; }
no_window() { ! has_window "$1"; }
user_ctl() { in_session systemctl --user "$@"; }
agent_pid() { user_ctl show -p MainPID --value corn-control-agent.service; }
# Kills the program of the daemon ($1: systemctl) or the agent (user_ctl) until systemd gives up on it.
kill_until_failed() {
  local unit=corn-controld.service pid i
  if [ "$1" = user_ctl ]; then unit=corn-control-agent.service; fi
  for ((i = 0; i < 100; i++)); do
    if "$1" is-failed -q $unit; then return; fi
    pid=$("$1" show -p MainPID --value $unit)
    if [ "${pid:-0}" != 0 ]; then kill -9 "$pid" 2>/dev/null; fi
    sleep 0.1
  done
  return 1
}
agent_runs() { user_ctl is-active -q corn-control-agent.service && status | grep -q '^agent: running'; }
reads_browser() { status | grep -q "(pid $browser): reading its pages"; }
# The agent asks Hyprland again while that is too busy to answer, as it can be when a session starts.
hyprland_has_settings() { journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service | grep -q 'starts programs with GNOME_ACCESSIBILITY=1'; }
# The process $1 runs the file that is now at $2.
runs_file() { [ "$(stat -Lc %d:%i "/proc/$1/exe" 2>/dev/null)" = "$(stat -c %d:%i "$2")" ] && ! readlink "/proc/$1/exe" | grep -q deleted; }
daemon_updated() { runs_file "$(pid_of corn-controld)" /usr/bin/corn-controld; }
agent_updated() { runs_file "$(agent_pid)" /usr/bin/corn-control-agent; }
# Looks at the pin as often as it can until /root/sampling is gone, and notes what was missing when.
sample() {
  local n=0
  while [ -e /root/sampling ]; do
    n=$((n + 1))
    in_place || echo "the pin was away at $(date +%T.%N)"
    dig +time=2 +tries=2 +short @127.0.0.53 "$blocked" A | grep -E '^[0-9.]+$' | sed 's/^/the blocked name resolved: /'
  done >/root/samples.txt
  echo "$n" >/root/samples-count.txt
}

case "$phase" in
phase1)
  step "preparing the live session"
  check "the processor has no AVX2" bash -c '! grep -qw avx2 /proc/cpuinfo'
  sed -n 's/^model name.*: /note: /p' /proc/cpuinfo | head -1
  systemctl enable --now systemd-resolved >/dev/null 2>&1
  ln -sfn /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
  systemctl restart NetworkManager
  within 60 bash -c 'getent hosts archlinux.org >/dev/null' || echo "note: no name resolution yet"
  step "packages (internet)"
  if pacman -Sy --noconfirm --needed hyprland firefox wireguard-tools bind dnsmasq >/root/pacman.log 2>&1; then
    ok "the test's packages installed (internet)"
  else
    fail "the test's packages installed (internet)"; tail -5 /root/pacman.log; finish; exit 1
  fi
  # No desktop of the live session's after the reboots; this phase starts its own.
  systemctl disable --now plasmalogin.service sddm.service >/dev/null 2>&1
  curl -fsS "$payload/package-1.pkg.tar.zst" -o "$package" && curl -fsS "$payload/package-2.pkg.tar.zst" -o "$newer" || fail "download the packages"
  # What the package depends on comes first, so what is recorded next is the system without corn-control only.
  bsdtar -xOf "$package" .PKGINFO | sed -n 's/^depend = //p' >/root/depends.txt
  if xargs -a /root/depends.txt pacman -S --asdeps --noconfirm --needed >>/root/pacman.log 2>&1; then
    ok "its dependencies come from the distribution's repositories (internet)"
  else
    fail "its dependencies come from the distribution's repositories (internet)"; tail -5 /root/pacman.log | note
  fi
  mkdir -p /etc/firefox/policies && printf '{"policies": {"DisableTelemetry": true}}\n' >/etc/firefox/policies/policies.json
  policy_tree >/root/policies-before.txt
  nft_ruleset >/root/nft-before.txt
  nm_config >/root/nm-before.txt
  resolvectl dns >/root/baseline-dns-all.txt
  note </root/baseline-dns-all.txt

  step "installing beside files of an installation by hand"
  install -Dm755 /usr/bin/true /usr/local/bin/corn-controld
  printf '[Service]\nExecStart=/usr/local/bin/corn-controld\n' >/etc/systemd/system/corn-controld.service
  check "pacman -U installs the package" install_package "$package"
  note </root/install.log
  check "the message names both files" bash -c 'grep -q "/usr/local/bin/corn-controld" /root/install.log && grep -q "/etc/systemd/system/corn-controld.service" /root/install.log'
  check "the owner step refuses while they are there" bash -c "! SUDO_USER=$owner corn-control-setup >/dev/null"
  # The command it prints, as it prints it.
  corn-control-setup --check | sed -n '/^  sudo rm/,/[^\\]$/p' | sed 's/sudo //' >/root/leftovers.sh
  note </root/leftovers.sh
  bash /root/leftovers.sh
  systemctl daemon-reload
  check "after the printed command nothing by hand is left" corn-control-setup --check
  own=$(getent passwd "$owner" | cut -d: -f6)/.config/systemd/user/corn-.service.d
  as_owner mkdir -p "$own"; printf '[Service]\nExecStart=\nExecStart=/usr/bin/true\n' >"$own/x.conf"
  check "a drop-in in the owner's home folder that starts something else: the owner step names it and refuses" \
    bash -c "! SUDO_USER=$owner corn-control-setup >/root/own.log && grep -q '^  $own/x.conf' /root/own.log"
  rm -r "$own"
  mkdir -p /root/stand-in
  check "root can't point the release script at another folder" \
    bash -c "CORN_RELEASE_ROOT=/root/stand-in /usr/lib/corn-control/release dns 2>/dev/null; [ \$? = 2 ]"

  step "installed only: nothing runs, DNS is as before"
  check "the message names the owner step" grep -q 'sudo corn-control-setup' /root/install.log
  sleep 5
  check "no unit of the package runs or is enabled" bash -c '! systemctl is-active -q corn-controld corn-control-dns corn-control-rescue && ! systemctl is-enabled -q corn-controld'
  links_as_before "installed only"
  check "nftables' ruleset is as before" nft_as_before
  check "NetworkManager's configuration is as before" nm_as_before
  check "removing it now works" remove_package
  check "and leaves nothing, not even $kept" bash -c "! [ -e $kept ]"
  check "nothing of corn-control is left" nothing_left
  leftovers | note

  step "the owner step"
  check "pacman -U again" install_package "$package"
  loginctl terminate-user "$owner" 2>/dev/null; sleep 2
  check "without a login of the owner's it enables the agent for later" owner_step
  note </root/setup.log
  check "it is safe to run again" owner_step
  check "the daemon runs" daemon_runs
  check "the built-in filters are there, all off" presets_off
  sleep 35
  links_as_before "set up"
  check "set up: no drop-in, no table" bash -c '! [ -e /etc/systemd/resolved.conf.d/zz-corn-control.conf ] && ! nft list table inet corn_control >/dev/null 2>&1'

  step "the programs, on this processor"
  chvt 1
  systemd-run --quiet --unit=vmtest-hyprland -p User="$owner" -p PAMName=login -p TTYPath=/dev/tty1 \
    -p StandardInput=tty -p StandardOutput=journal -p StandardError=journal -p TTYReset=yes -p TTYVHangup=yes \
    -p Environment=XDG_SESSION_TYPE=wayland -p Environment=XDG_CURRENT_DESKTOP=Hyprland /usr/bin/Hyprland
  check "Hyprland runs" within 60 hyprland_answers
  in_session pkill -x hyprland-welcome
  check "the agent started with the login and the daemon hears it" within 60 agent_runs
  check "Hyprland gives the browsers it starts their settings" within 90 hyprland_has_settings
  check "the login has the package's environment for browsers" bash -c "runuser -u $owner -- env XDG_RUNTIME_DIR=$runtime systemctl --user show-environment | grep -qx GNOME_ACCESSIBILITY=1"
  launch corn-control
  check "the window opens" within 40 has_window pl.mateusz.corncontrol
  if no_window pl.mateusz.corncontrol; then journalctl -b --no-pager -o cat -u vmtest-hyprland -n 20 | note; fi
  check "cornctl lists the filters" bash -c "runuser -u $owner -- cornctl filters | grep -q '^Adult'"

  step "a locked block, the filters and a browser"
  grep -q site.test /etc/hosts || echo "127.0.0.1 site.test" >>/etc/hosts
  mkdir -p /srv/vmtest/ok
  printf '<!doctype html><title>OK page</title><body>ok</body>\n' >/srv/vmtest/ok/index.html
  systemd-run --quiet --unit=vmtest-web -p DynamicUser=yes /usr/bin/python3 -m http.server 8080 --bind 127.0.0.1 --directory /srv/vmtest
  # A domain, and a path of another site: the daemon closes browsers whose pages nobody reads.
  cat >"/home/$owner/vm-config.json" <<EOF
{"version": 1, "blocks": [
  {"id": "00000000-0000-4000-8000-0000000000d1", "name": "VM test", "enabled": true, "mode": "continuous",
   "web": ["$blocked", "site.test/news"], "exceptions": [], "segments": [], "continuousBreak": {"none": {}},
   "lock": {"delay": {"minutes": 240}}, "apps": []}
]}
EOF
  chown "$owner:" "/home/$owner/vm-config.json"
  check "cornctl import" as_owner cornctl import --from "/home/$owner/vm-config.json"
  check "the filters switched on" filters_on
  working_check "the filters and the block work (internet: upstream)" 300
  check "the block is locked" locked
  note </root/disable.log
  check "the browser policies are written" within 40 policy_files_there
  install -d -o "$owner" "/home/$owner/vmtest-profile"
  printf 'user_pref("%s", %s);\n' browser.shell.checkDefaultBrowser false browser.aboutwelcome.enabled false \
    datareporting.policy.dataSubmissionEnabled false browser.sessionstore.resume_from_crash false >"/home/$owner/vmtest-profile/user.js"
  launch "firefox --profile /home/$owner/vmtest-profile http://site.test:8080/ok/ >/tmp/firefox.log 2>&1"
  check "Firefox shows a page" within 90 has_window "OK page"
  browser=$(windows | awk -F'\t' '$3 ~ /OK page/ {print $1; exit}')
  check "the agent reads its pages" within 40 reads_browser
  if [ -z "$browser" ] || ! reads_browser; then
    status | sed -n '/^agent/,$p' | note
    { windows; pgrep -u "$owner" -af firefox; pacman -Qi firefox | grep -E '^(Version|Architecture|Packager)'; tail -8 /tmp/firefox.log
      coredumpctl list --no-pager 2>/dev/null | tail -3; journalctl -b --no-pager -o cat -u vmtest-hyprland -n 15; journalctl -b --no-pager -o cat -u corn-controld -n 6; journalctl -b --no-pager -o cat _SYSTEMD_USER_UNIT=corn-control-agent.service -n 10; curl -sS -m 5 http://site.test:8080/ok/; } 2>&1 | cut -c1-200 | note
  fi
  hyprland=$(pgrep -u "$owner" -xo Hyprland)

  step "an update with pacman -U"
  daemon=$(pid_of corn-controld); agent=$(agent_pid); resolver=$(pid_of corn-control-dns)
  touch /root/sampling; sample & sampler=$!
  sleep 2
  check "pacman -U of the newer package" install_package "$newer"
  tail -5 /root/install.log | note
  check "the newer package is installed" bash -c 'pacman -Q corn-control | grep -q -- "-2$"'
  check "the daemon runs the new executable" within 40 daemon_updated
  check "the agent runs the new executable" within 40 agent_updated
  check "both are other processes than before" bash -c "[ $daemon != $(pid_of corn-controld) ] && [ $agent != $(agent_pid) ]"
  check "the daemon hears the new agent" within 40 agent_runs
  # Longer than the daemon waits for a silent agent before it closes browsers.
  sleep 60
  rm /root/sampling; wait $sampler
  echo "note: the pin was looked at $(cat /root/samples-count.txt) times"
  check "the DNS pin, the table and the block held at every look" [ ! -s /root/samples.txt ]
  head -10 /root/samples.txt | note
  check "the resolver wasn't restarted" [ "$resolver" = "$(pid_of corn-control-dns)" ]
  check "the browser is still open" bash -c "kill -0 $browser"
  check "and still read" within 20 reads_browser
  check "the session is still there" bash -c "kill -0 $hyprland"
  check "the block is still locked" locked
  working_check "everything still works" 30
  journalctl -b --no-pager -o short-monotonic -u corn-controld -n 12 | note

  step "kill -9 again and again keeps the pin"
  for _ in 1 2 3; do kill -9 "$(pid_of corn-controld)"; sleep 3; done
  check "the pin stays" pin_stays 40
  working_check "and everything works" 60

  step "an update after systemd gave up on the daemon and the agent"
  # As when their files take longer to write than five starts: both are killed until nothing starts them any more.
  check "the daemon is given up" within 40 kill_until_failed systemctl
  check "the agent is given up" within 40 kill_until_failed user_ctl
  check "pacman -U" install_package "$newer"
  check "the daemon runs again" within 40 daemon_runs
  check "the agent runs again" within 40 agent_runs
  working_check "everything works" 60
  check "the browser is still open" bash -c "kill -0 $browser"

  step "removal with the block, the filters, a VPN, a browser and the window on"
  vpn_make
  vpn_up
  vpn_check "with a VPN up: still filtering" 60
  # Filtering doesn't say yet that the guard took the VPN's servers off its link.
  check "the VPN's link has no servers of its own" within 40 bash -c "! resolvectl dns $vpn | grep -q '10\\.99\\.0\\.1'"
  check "pacman -R isn't refused by the lock" remove_package
  note </root/remove.log
  check "the VPN's link has its servers and every domain back, and names resolve through it" within 60 vpn_dns
  if ! vpn_dns; then vpn_link | note; fi
  vpn_remove
  check "the browser and the session stay open" bash -c "kill -0 $browser $hyprland"
  check "the window closed" within 10 no_window pl.mateusz.corncontrol
  gone "everything on"
  links_as_before "everything on"

  step "installing again goes on with the configuration and the lock"
  check "pacman -U" install_package "$package"
  check "the message says the configuration goes on" grep -q 'goes on with the configuration' /root/install.log
  check "until the owner step nothing changes" bash -c '! systemctl is-active -q corn-controld && ! resolvectl dns | grep -q "127\.0\.0\.1"'
  goes_on "installed again"
  check "the agent runs again" within 40 agent_runs
  in_session pkill firefox

  step "removal with the daemon frozen, and a VPN with an odd name"
  check "the link $odd has DNS of its own" odd_up
  odd_before=$(odd_dns); note <<<"$odd_before"
  check "the daemon takes it off the link" within 60 odd_cleared
  freeze_daemon
  note <"$kept/resolver/cleared-links.json"
  check "pacman -R" remove_package
  note </root/remove.log
  check "the link has its DNS back" odd_as_before
  odd_as_before || odd_dns | note
  ip link del "$odd"
  gone "frozen"
  links_as_before "frozen"

  step "removal in the middle of a setup"
  install_package "$package"
  owner_step & setup=$!
  if first_dropin; then
    freeze_daemon
    ok "setup reached its first drop-in"
  else
    fail "setup reached its first drop-in"
  fi
  wait $setup
  check "pacman -R" remove_package
  gone "in the middle of a setup"
  links_as_before "in the middle of a setup"

  install_package "$package"
  goes_on "before the reboots"
  systemctl stop vmtest-hyprland vmtest-web
  reboot_now
  ;;

phase2)
  step "a boot with the daemon killed again and again"
  systemctl is-active corn-control-rescue.service | sed 's/^/note: the rescue unit is /'
  for _ in 1 2 3; do kill -9 "$(pid_of corn-controld)" 2>/dev/null; sleep 4; done
  check "the pin and the block hold for 100 s" pin_stays 100
  working_check "everything works" 120
  check "the rescue unit has ended" within 60 bash -c '! systemctl is-active -q corn-control-rescue.service'
  journalctl -b --no-pager -o short-monotonic -u corn-control-rescue | note
  systemctl stop corn-controld
  check "the daemon stopped by hand: the pin stays" pin_stays 90
  systemctl start corn-controld
  working_check "started again: everything works" 60

  step "the daemon disabled, then a reboot"
  systemctl disable corn-controld >/dev/null 2>&1
  reboot_now
  ;;

phase3)
  names_back "disabled"
  check "the daemon doesn't run" bash -c '! systemctl is-active -q corn-controld'
  systemctl enable --now corn-controld >/dev/null 2>&1
  working_check "enabled again: everything works" 240
  check "enabled again: the block is still locked" locked
  step "the daemon masked, then a reboot"
  systemctl disable corn-controld >/dev/null 2>&1
  systemctl mask corn-controld >/dev/null 2>&1
  reboot_now
  ;;

phase4)
  names_back "masked"
  check "removing the package while the daemon is masked" remove_package
  gone "masked"
  install_package "$package"
  goes_on "installed again after the mask"
  step "the daemon's executable is garbage"
  printf 'not a program\n' >/usr/bin/corn-controld.new && chmod 755 /usr/bin/corn-controld.new && mv /usr/bin/corn-controld.new /usr/bin/corn-controld
  check "the old daemon ends and the new one can't start" within 60 systemctl is-failed -q corn-controld
  systemctl show -p ActiveState -p Result corn-controld | note
  check "until the reboot the pin and the block hold" pin_stays 60
  reboot_now
  ;;

phase5)
  names_back "a broken executable"
  check "pacman -U repairs it" install_package "$package"
  systemctl reset-failed corn-controld 2>/dev/null; systemctl start corn-controld
  working_check "repaired: everything works" 240
  step "a library of the daemon's is missing"
  sed 's/libcurl\.so\.4/libcurl.so.X/g' /usr/bin/corn-controld >/usr/bin/corn-controld.new && chmod 755 /usr/bin/corn-controld.new
  mv /usr/bin/corn-controld.new /usr/bin/corn-controld
  check "the daemon can't start without it" bash -c '! corn-controld --version >/dev/null 2>/root/library.log; grep -q "libcurl.so.X" /root/library.log'
  reboot_now
  ;;

phase6)
  names_back "a missing library"
  check "pacman -R with the daemon broken and DNS given back" remove_package
  gone "broken, after a reboot"
  install_package "$package"
  goes_on "installed again after the missing library"
  step "removal with the daemon broken while DNS is pinned"
  printf 'not a program\n' >/usr/bin/corn-controld.new && chmod 755 /usr/bin/corn-controld.new && mv /usr/bin/corn-controld.new /usr/bin/corn-controld
  within 60 systemctl is-failed -q corn-controld
  check "DNS is still pinned" in_place
  check "pacman -R" remove_package
  gone "broken and pinned"
  links_as_before "broken and pinned"
  install_package "$package"
  goes_on "installed again after the broken executable"
  step "dnscrypt-proxy's executable gone, then a reboot"
  mv /usr/bin/dnscrypt-proxy /root/dnscrypt-proxy
  reboot_now
  ;;

phase7)
  names_back "no dnscrypt-proxy"
  check "the daemon runs" daemon_runs
  status | sed -n '/^resolver/p' | note
  sleep 40
  check "and names still resolve after its next looks" rescued
  mv /root/dnscrypt-proxy /usr/bin/dnscrypt-proxy
  working_check "dnscrypt-proxy back: everything works again by itself" 240
  step "pacman -Rdd dnscrypt-proxy"
  check "pacman refuses to remove it alone" bash -c '! pacman -R --noconfirm dnscrypt-proxy >/dev/null 2>&1'
  check "forced, it goes" bash -c 'pacman -Rdd --noconfirm dnscrypt-proxy >/root/rdd.log 2>&1'
  note </root/rdd.log
  dns_check "names resolve right after it (internet)" within 10 rescued
  sleep 45
  check "and still after the daemon's next looks" rescued
  check "installed again (internet)" bash -c 'pacman -S --noconfirm dnscrypt-proxy >/root/pacman.log 2>&1'
  working_check "everything works again by itself" 240
  check "the block is still locked" locked
  step "a last removal, without dnscrypt-proxy"
  pacman -Rdd --noconfirm dnscrypt-proxy >/dev/null 2>&1
  check "pacman -R" remove_package
  gone "the last removal"
  links_as_before "the last removal"
  reboot_now
  ;;

phase8)
  step "after the removal and a reboot"
  dns_check "names resolve (internet)" within 60 resolves "$free"
  links_as_before "after a reboot"
  check "nothing of corn-control is left except $kept" nothing_left
  leftovers | note
  check "the printed command deletes the folder" bash -c "rm -r $kept && ! [ -e $kept ]"
  finish
  ;;
esac
