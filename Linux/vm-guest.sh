#!/usr/bin/env bash
# The guest side of the VM test (Linux/vm-test.sh): runs as root in a CachyOS live session whose overlay survives a
# reboot. Phase 1 installs the daemon, checks that its first start changes nothing (its built-in filters start off),
# switches Adult and Protection on and checks DNS filtering, the firewall, repairs, a hung resolver, being offline,
# NetworkManager, WireGuard, a VPN with DNS for every domain on its link (a kill switch, a rewritten
# /etc/resolv.conf, uninstalling with it up) and uninstalling, then sets up again and forces a reboot in the middle of it. Phase 2 checks the recovery, a kill -9 in
# the middle of a setup, and a last uninstall. Each phase ends with `PHASEn passed=N failed=M`.
#
# Checks that need the internet (packages, the encrypted upstream, the block lists) say so. Synthetic data only.
set -uo pipefail
phase=${1:?usage: vm-guest.sh phase1|phase2}
payload=http://10.0.2.2:8099
owner=liveuser
blocked=example.org     # a block's domain: must not resolve while the block blocks
free=example.com        # resolves
passed=0
failed=0
ok() { passed=$((passed + 1)); echo "ok: $*"; }
fail() { failed=$((failed + 1)); echo "FAIL: $*"; }
step() { echo "step: $*"; }
check() { local what=$1; shift; if "$@"; then ok "$what"; else fail "$what"; fi; }
# A check of DNS: a failure also prints the diagnosis.
dns_check() { local what=$1; shift; if "$@"; then ok "$what"; else fail "$what"; diag; fi; }
as_owner() { runuser -u "$owner" -- "$@"; }
# Waits up to $1 seconds for the command to succeed.
within() { local end=$((SECONDS + $1)); shift; while ! "$@"; do [ $SECONDS -ge $end ] && return 1; sleep 1; done; }
# The same, looking every 20 ms: to catch the daemon in the middle of a step.
soon() { local end=$((SECONDS + $1)); shift; while ! "$@"; do [ $SECONDS -ge $end ] && return 1; sleep 0.02; done; }
finish() { echo "PHASE${phase#phase} passed=$passed failed=$failed"; }
# What the units logged, for a failed check that leaves nothing else to look at.
journal() { journalctl -b --no-pager -o cat -n "${2:-40}" -u "$1" 2>&1 | sed 's/^/note: /'; }
# The DNS side as it is now, once per phase, after the first failed DNS check.
diagnosed=
diag() {
  [ -n "$diagnosed" ] && return; diagnosed=1
  { echo "--- resolvectl dns"; resolvectl dns; echo "--- resolvectl query $free"; resolvectl query "$free"
    echo "--- dig @127.0.0.1 $free"; dig +time=3 +tries=1 @127.0.0.1 "$free" A | grep -E 'status:|IN'
    echo "--- drop-ins"; ls -l /etc/systemd/resolved.conf.d /etc/NetworkManager/conf.d
    echo "--- cornctl status"; status; echo "--- /etc/resolv.conf"; ls -l /etc/resolv.conf
  } 2>&1 | sed 's/^/note: /'
  journal corn-controld 40; journal corn-control-dns 25; journal systemd-resolved 15
}

# --- what the checks look at ---
status() { as_owner cornctl status 2>&1; }
resolver_running() { status | grep -q "^resolver: running"; }
uninstalled() { status | grep -q "^uninstalled at"; }
table() { nft list table inet corn_control >/dev/null 2>&1; }
no_table() { ! table; }
dropins() { [ -f /etc/systemd/resolved.conf.d/zz-corn-control.conf ] && [ -f /etc/NetworkManager/conf.d/zz-corn-control.conf ]; }
any_dropin() { [ -e /etc/systemd/resolved.conf.d/zz-corn-control.conf ] || [ -e /etc/NetworkManager/conf.d/zz-corn-control.conf ]; }
global_local() { resolvectl dns | grep -q "^Global: 127.0.0.1$"; }
# IPv4 addresses for $1 through systemd-resolved (resolvectl) and through a plain query to its stub.
v4_resolved() { resolvectl query --legend=no -4 "$1" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1; }
v4_stub() { dig +time=3 +tries=2 +short @127.0.0.53 "$1" A 2>/dev/null | grep -E '^[0-9.]+$' | head -1; }
resolves() { [ -n "$(v4_resolved "$1")" ] && [ -n "$(v4_stub "$1")" ]; }
resolves_any() { [ -n "$(v4_resolved "$1")" ] || [ -n "$(v4_stub "$1")" ]; }
# Resolves with systemd-resolved's cache emptied first, so an old answer doesn't count.
fresh_resolves() { resolvectl flush-caches && resolves "$1"; }
pid_of() { systemctl show -p MainPID --value "$1"; }
# The resolver runs under a main process other than $1.
new_resolver_pid() { local p; p=$(pid_of corn-control-dns); [ "$p" != 0 ] && [ "$p" != "$1" ]; }
not_running() { ! resolver_running; }
no_way_out() { status | grep -q '^resolver: failed: .*no way out'; }
in_place() { table && dropins && global_local; }
# With no way out: the firewall's table and both drop-ins, removed, come back at a guard pass.
offline_repairs() {
  nft delete table inet corn_control
  rm -f /etc/systemd/resolved.conf.d/zz-corn-control.conf /etc/NetworkManager/conf.d/zz-corn-control.conf
  within 45 in_place
}
# The whole of `resolvectl dns` (every link) is as recorded before the daemon came.
dns_as_before() { diff <(resolvectl dns) /root/baseline-dns-all.txt >/dev/null; }
# Freezes the daemon and the commands it runs (SIGSTOP to its whole unit), so the next check sees where it stopped.
freeze_daemon() { systemctl kill --signal=SIGSTOP corn-controld.service; }
blocked_now() { ! resolves_any "$blocked"; }
# A plain query that gets an answer (any status) from SERVER.
answers_at() { dig +time=2 +tries=1 @"$1" "$free" A 2>&1 | grep -q "status:"; }
refused_at() { ! answers_at "$1"; }
filtering() { blocked_now && resolves "$free"; }
working() { resolver_running && table && dropins && global_local && filtering; }
# Which part of `working` is missing.
explain() {
  local part
  for part in resolver_running table dropins global_local blocked_now "resolves $free"; do
    $part && echo "note: yes: $part" || echo "note: NO: $part"
  done
}
working_check() { if within "$2" working; then ok "$1"; else fail "$1"; explain; diag; fi; }
clean() {
  no_table && ! any_dropin && [ ! -e /var/lib/corn-control/resolver ] && [ ! -e /var/lib/corn-control/lists ] \
    && [ ! -e /var/cache/corn-control-dns ] && [ ! -e /var/cache/private/corn-control-dns ] \
    && ! systemctl is-active -q corn-control-dns.service \
    && [ "$(systemctl is-enabled corn-control-dns.service 2>/dev/null)" != enabled ] && ! global_local
}
wait_uninstalled() { within 240 uninstalled; }
# Asks for an uninstall and waits until everything is down.
uninstall() { as_owner cornctl uninstall >/dev/null 2>&1; wait_uninstalled; }
first_dropin() { soon 120 any_dropin; }
# The built-in filters are there, each of them off (a fresh store on Linux).
presets_off() {
  local listed; listed=$(as_owner cornctl filters 2>&1)
  for f in Adult "Ads & trackers" Malware Protection; do grep -q "^$f: off" <<<"$listed" || return 1; done
}
# Switches on the built-in filters macOS starts with: Adult and Protection.
filters_on() { as_owner cornctl filters enable Adult >/dev/null && as_owner cornctl filters enable Protection >/dev/null; }
# After an uninstall the store is empty: set up again (the built-in filters come back off), switch them on and bring
# the test's block back.
setup_again() {
  as_owner cornctl uninstall --cancel >/dev/null 2>&1
  filters_on || echo "note: switching the filters on after --cancel failed"
  as_owner cornctl import --from "/home/$owner/vm-config.json" >/dev/null 2>&1 || echo "note: the import after --cancel failed"
}
nft_ruleset() { nft list ruleset 2>/dev/null | sed -E 's/counter packets [0-9]+ bytes [0-9]+/counter/'; }
nm_config() { NetworkManager --print-config 2>/dev/null; ls -l /etc/NetworkManager/conf.d 2>/dev/null; }
nft_as_before() { diff <(nft_ruleset) /root/nft-before.txt >/dev/null; }
nm_as_before() { diff <(nm_config) /root/nm-before.txt >/dev/null; }
ufw_rules() { nft list ruleset 2>/dev/null | sed '/^table inet corn_control/,/^}/d' | sed -E 's/counter packets [0-9]+ bytes [0-9]+/counter/'; }
ufw_intact() { diff <(ufw_rules) /root/ufw-before.txt >/dev/null; }
# A VPN's answer (10.99.0.99) or the block's domain resolving would be a bypass.
no_vpn_bypass() { blocked_now && [ -n "$(v4_resolved "$free")" ] && [ "$(v4_resolved "$free")" != 10.99.0.99 ]; }
# --- browser policies ---
firefox_policies=/etc/firefox/policies/policies.json
zen_policies=/etc/zen/policies/policies.json
policy_files="$firefox_policies $zen_policies /etc/opt/chrome/policies/managed/corn-control.json
  /etc/chromium/policies/managed/corn-control.json /etc/brave/policies/managed/corn-control.json
  /etc/opt/edge/policies/managed/corn-control.json"
zen_shipped=/opt/zen-browser-bin/distribution/policies.json
# Every path, type and mode under the policy folders and every file's checksum, to compare the whole tree with before.
policy_tree() {
  local top
  for top in /etc/firefox /etc/zen /etc/chromium /etc/opt /etc/brave; do
    if [ -e "$top" ]; then find "$top" -printf '%p %y %m %U:%G\n' | sort; find "$top" -type f -exec sha256sum {} + | sort
    else echo "absent $top"; fi
  done
}
policies_as_before() { diff <(policy_tree) /root/policies-before.txt >/dev/null; }
policy_files_there() { local f; for f in $policy_files; do [ -f "$f" ] || return 1; done; }
policies_readable() { local f; for f in $policy_files; do as_owner cat "$f" >/dev/null || return 1; done; }
# Whether the JSON file $1 makes the Python expression $2 true (the file is `d`).
json_true() { python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); sys.exit(0 if eval(sys.argv[2]) else 1)' "$1" "$2" 2>/dev/null; }
# Changes the JSON file $1 with the Python statement $2 (the file is `d`).
json_edit() { python3 -c 'import json, sys; p = sys.argv[1]; d = json.load(open(p)); exec(sys.argv[2]); json.dump(d, open(p, "w"), indent=2)' "$1" "$2"; }
# A real browser, headless, says which policies are active (Linux/vm-policies.py), as the owner.
browser_policies() { as_owner python3 /usr/local/lib/vm-policies.py "$@"; }

# --- a VPN as NetworkManager makes one (WireGuard), with its DNS servers on its link for every domain ---
vpn=wgvpn               # the connection and its link
vpn_answer=10.99.0.99   # the VPN's DNS server answers every name with this
vpn_up() { nmcli connection up "$vpn" >/dev/null 2>&1; }
vpn_down() { nmcli connection down "$vpn" >/dev/null 2>&1; }
# What systemd-resolved has on the VPN's link: servers, domains, default route.
vpn_link() { resolvectl dns "$vpn"; resolvectl domain "$vpn"; resolvectl default-route "$vpn"; } 2>&1
# A VPN client that hands its servers to systemd-resolved itself: both of them, `~.` and the default route.
vpn_push() { resolvectl dns "$vpn" 10.99.0.1 fd99::1 && resolvectl domain "$vpn" '~.' && resolvectl default-route "$vpn" yes; }
# The VPN has its DNS: both servers and `~.` on its link, and names resolve through its server (resolvectl and the stub).
vpn_dns() {
  resolvectl dns "$vpn" 2>/dev/null | grep -q ' 10\.99\.0\.1' && resolvectl dns "$vpn" | grep -q 'fd99::1' \
    && resolvectl domain "$vpn" | grep -q '~\.' && [ "$(v4_resolved "$free")" = "$vpn_answer" ] && [ "$(v4_stub "$free")" = "$vpn_answer" ]
}
# $1 resolves through resolvectl and the stub, and not to the VPN's answer.
ours_answers() { local a b; a=$(v4_resolved "$1"); b=$(v4_stub "$1"); [ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$vpn_answer" ] && [ "$b" != "$vpn_answer" ]; }
# Filtering with a VPN around: systemd-resolved asks only 127.0.0.1 globally, the table and drop-ins are there, the
# block's domain doesn't resolve and another domain resolves through the resolver, not the VPN's server.
vpn_filtering() { global_local && dropins && table && blocked_now && ours_answers "$free"; }
vpn_explain() {
  local part
  for part in resolver_running table dropins global_local blocked_now "ours_answers $free"; do
    $part && echo "note: yes: $part" || echo "note: NO: $part"
  done
  { resolvectl dns; resolvectl domain; status | grep -E '^(resolver|uninstall)'; } 2>&1 | sed 's/^/note: /'
  journal corn-controld 12
}
vpn_check() { if within "$2" vpn_filtering; then ok "$1"; else fail "$1"; vpn_explain; fi; }
# The block's domain stays unresolved for $1 seconds, looked at every 2 s.
stays_blocked() { local end=$((SECONDS + $1)); while [ $SECONDS -lt $end ]; do blocked_now || return 1; sleep 2; done; }
# The pin stays for $1 seconds: drop-ins there, 127.0.0.1 only, the block's domain unresolved.
pin_stays() { local end=$((SECONDS + $1)); while [ $SECONDS -lt $end ]; do dropins && global_local && blocked_now || return 1; sleep 2; done; }
status_running() { status | grep -qx 'resolver: running'; }
pinned_ours() { global_local && dropins && table && ours_answers "$free"; }

vpn_steps() {
  step "a VPN with DNS for every domain on its link, before the filters (two network namespaces)"
  ip netns add vpnpeer
  ip link add vvpn0 type veth peer name vvpn1
  ip link set vvpn1 netns vpnpeer
  nmcli device set vvpn0 managed no >/dev/null 2>&1
  ip addr add 10.97.0.1/24 dev vvpn0 && ip link set vvpn0 up
  ip -n vpnpeer addr add 10.97.0.2/24 dev vvpn1 && ip -n vpnpeer link set vvpn1 up && ip -n vpnpeer link set lo up
  wg genkey >/root/wg-c.key; wg pubkey </root/wg-c.key >/root/wg-c.pub
  wg genkey >/root/wg-d.key; wg pubkey </root/wg-d.key >/root/wg-d.pub
  ip -n vpnpeer link add wgpeer type wireguard
  ip netns exec vpnpeer wg set wgpeer listen-port 51820 private-key /root/wg-d.key peer "$(cat /root/wg-c.pub)" allowed-ips 10.99.0.2/32,fd99::2/128
  ip -n vpnpeer addr add 10.99.0.1/24 dev wgpeer && ip -n vpnpeer addr add fd99::1/64 dev wgpeer nodad && ip -n vpnpeer link set wgpeer up
  ip netns exec vpnpeer dnsmasq --no-resolv --no-hosts --bind-interfaces --listen-address=10.99.0.1 --listen-address=fd99::1 \
    --address=/#/$vpn_answer --pid-file=/root/dnsmasq-vpn.pid
  cat >/root/$vpn.conf <<EOF
[Interface]
PrivateKey = $(cat /root/wg-c.key)
Address = 10.99.0.2/24, fd99::2/64
DNS = 10.99.0.1, fd99::1

[Peer]
PublicKey = $(cat /root/wg-d.pub)
Endpoint = 10.97.0.2:51820
AllowedIPs = 10.99.0.0/24, fd99::/64
PersistentKeepalive = 5
EOF
  nmcli connection import type wireguard file "/root/$vpn.conf" >/dev/null
  # Every domain through the VPN's servers, as the VPN app's connection has it.
  nmcli connection modify "$vpn" ipv4.dns-search '~.' ipv6.dns-search '~.' ipv4.dns-priority -50 ipv6.dns-priority -50
  vpn_up
  check "the VPN's tunnel works" within 20 ping -c1 -W2 10.99.0.1
  check "before the filters the VPN's link has its servers and every domain, and names resolve through it" within 20 vpn_dns
  vpn_link | sed 's/^/note: vpn link before: /'

  step "the filters switched on while the VPN is up"
  as_owner cornctl uninstall --cancel >/dev/null 2>&1
  check "Adult and Protection switched on with the VPN up" filters_on
  check "the resolver runs (internet: upstream)" within 240 resolver_running
  check "with the VPN up, DNS gets pinned: only 127.0.0.1, other names through the resolver" within 60 pinned_ours
  check "while pinned the VPN's link has no servers of its own" bash -c "! resolvectl dns $vpn | grep -q '10\\.99\\.0\\.1'"
  vpn_link | sed 's/^/note: vpn link pinned: /'

  check "status says running (a VPN's link doesn't slow system DNS's answers)" within 40 status_running
  status | sed -n '/^resolver/s/^/note: /p'

  # The filter with resolver settings (Protection) is always locked, so only an uninstall takes DNS down.
  step "uninstall while the VPN that was up before the filters is still up"
  check "uninstall finishes" uninstall
  check "the VPN's link has its servers and every domain back, and names resolve through it" within 60 vpn_dns
  vpn_dns || vpn_link | sed 's/^/note: vpn link after: /'

  step "filters and the block switched on while the VPN is up"
  setup_again
  vpn_check "with the VPN up, the block's domain doesn't resolve and other names resolve through the resolver" 240

  step "the VPN goes down, comes up and reconnects while DNS is pinned"
  vpn_down
  vpn_check "the VPN down: still filtering" 30
  vpn_up
  vpn_check "the VPN up again: still filtering" 30
  vpn_push
  resolvectl flush-caches
  vpn_check "the VPN's servers (one IPv6) pushed into its link for every domain with the default route: still filtering" 30
  check "and status says running within a guard pass" within 40 status_running
  vpn_link | sed 's/^/note: vpn link pushed: /'
  nmcli connection up "$vpn" >/dev/null 2>&1
  vpn_push
  vpn_check "the VPN reconnected and pushed again: still filtering" 30
  check "ufw stays on" bash -c 'ufw status | grep -q "Status: active"'

  step "a kill switch: a dummy link with DNS ::1 for every domain and the default route, for a while"
  # Default routes into a dummy link, which drops everything sent to it.
  ip link add kswitch0 type dummy && nmcli device set kswitch0 managed no >/dev/null 2>&1
  ip link set kswitch0 up && ip addr add 100.85.0.1/24 dev kswitch0 && ip -6 addr add fd85::1/64 dev kswitch0 nodad
  ip route add default dev kswitch0 metric 1 && ip -6 route add default dev kswitch0 metric 1
  resolvectl dns kswitch0 ::1; resolvectl domain kswitch0 '~.'; resolvectl default-route kswitch0 yes
  resolvectl flush-caches
  check "the kill switch is in place: the way out leads into it" bash -c 'ip route get 9.9.9.9 | grep -q kswitch0'
  resolvectl dns kswitch0 2>&1 | sed 's/^/note: kill switch: /'
  check "with the kill switch, the block's domain never resolves" stays_blocked 40
  check "with no way out, status says why" within 70 bash -c "runuser -u $owner -- cornctl status | grep -q '^resolver: failed: .*no way out'"
  status | sed -n '/^resolver/s/^/note: /p'
  check "with the kill switch, the pin stays" pin_stays 4
  ip link del kswitch0
  vpn_check "the kill switch gone: filtering again by itself" 90
  check "and status says running again" within 70 status_running

  step "/etc/resolv.conf as a plain file naming 127.0.0.53, rewritten while the daemon runs"
  printf '# Generated by a VPN app (synthetic)\nnameserver 127.0.0.53\noptions edns0 trust-ad\n' >/root/resolv-plain.conf
  cp /root/resolv-plain.conf /etc/resolv.conf.new && mv -f /etc/resolv.conf.new /etc/resolv.conf
  check "a plain file replaced the link: the pin stays for a guard pass" pin_stays 40
  check "and status says running" status_running
  status | sed -n '/^resolver/s/^/note: /p'
  vpn_check "and filtering" 10
  for i in 1 2 3; do cp /root/resolv-plain.conf /etc/resolv.conf.new && mv -f /etc/resolv.conf.new /etc/resolv.conf; sleep 1; done
  # In place: truncated, then written again; held empty for more than a guard pass so a pass sees it so.
  : >/etc/resolv.conf
  check "rewritten in place (empty for a while): the pin stays" pin_stays 40
  cat /root/resolv-plain.conf >/etc/resolv.conf
  check "and written again: status says running within a guard pass" within 40 status_running
  status | sed -n '/^resolver/s/^/note: /p'
  vpn_check "and filtering" 30

  step "uninstall while the VPN that came up after the filters is up"
  ln -sfn /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
  nmcli connection up "$vpn" >/dev/null 2>&1
  vpn_link | sed 's/^/note: vpn link reconnected while pinned: /'
  check "uninstall with the VPN up finishes" uninstall
  check "the VPN's link has its servers and every domain back, and names resolve through it" within 60 vpn_dns
  vpn_dns || vpn_link | sed 's/^/note: vpn link after: /'
  check "ufw is still on" bash -c 'ufw status | grep -q "Status: active"'
  nmcli connection delete "$vpn" >/dev/null 2>&1
  kill "$(cat /root/dnsmasq-vpn.pid)" 2>/dev/null
  ip netns del vpnpeer; ip link del vvpn0 2>/dev/null
  check "without the VPN every link's DNS servers are as before (resolvectl dns)" within 30 dns_as_before
  dns_as_before || diff <(resolvectl dns) /root/baseline-dns-all.txt | sed 's/^/note: /'
}

if [ "$phase" = phase1 ]; then
  step "preparing the live session"
  # systemd-resolved as on the target laptop, with the stub in /etc/resolv.conf.
  systemctl enable --now systemd-resolved >/dev/null 2>&1
  ln -sfn /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
  systemctl restart NetworkManager
  within 60 bash -c 'getent hosts archlinux.org >/dev/null' || echo "note: no name resolution yet"
  step "installing packages (internet)"
  if pacman -Sy --noconfirm --needed dnscrypt-proxy nftables ufw wireguard-tools bind dnsmasq >/root/pacman.log 2>&1; then
    ok "packages installed (internet)"
  else
    fail "packages installed (internet)"; tail -5 /root/pacman.log; finish; exit 1
  fi
  systemctl disable --now dnscrypt-proxy.socket dnscrypt-proxy.service >/dev/null 2>&1
  # Firefox comes with the ISO; Zen from the distribution's repository.
  if pacman -S --noconfirm --needed zen-browser-bin >>/root/pacman.log 2>&1 && command -v zen-browser >/dev/null; then
    ok "Zen installed (internet)"
  else
    fail "Zen installed (internet)"; tail -3 /root/pacman.log
  fi
  # A policy of the browser's own file (which a package hook may rewrite after updates) and a forced extension entry,
  # synthetic, which must stay active while the daemon's file replaces it.
  mkdir -p "$(dirname "$zen_shipped")"; [ -f "$zen_shipped" ] || echo '{"policies": {}}' >"$zen_shipped"
  cp "$zen_shipped" /root/zen-shipped-package.json
  json_edit "$zen_shipped" 'd["policies"]["DisableFirefoxStudies"] = True; d["policies"].setdefault("ExtensionSettings", {})["vmtest@example"] = {"installation_mode": "blocked"}'
  # What is there before the daemon: a Firefox file of the user's, and Chromium's folder with another program's file.
  mkdir -p /etc/firefox/policies
  printf '{"policies": {"DisableTelemetry": true}}\n' >"$firefox_policies"
  mkdir -p /etc/chromium/policies/managed && chmod 0775 /etc/chromium/policies/managed
  printf '{"HomepageLocation": "https://example.org/"}\n' >/etc/chromium/policies/managed/other.json
  policy_tree >/root/policies-before.txt
  sed 's/^/note: policies before: /' /root/policies-before.txt | grep -v sha256 | head -20
  ufw --force enable >/dev/null
  ufw allow 2222/tcp >/dev/null
  ufw_rules >/root/ufw-before.txt
  baseline_dns=$(resolvectl dns | grep '^Global:')
  echo "$baseline_dns" >/root/baseline-dns.txt
  resolvectl dns >/root/baseline-dns-all.txt
  sed 's/^/note: before: /' /root/baseline-dns-all.txt
  readlink /etc/resolv.conf >/root/baseline-resolv.txt

  step "before protection: what the firewall will refuse is reachable (internet)"
  check "a public server answers on port 53" answers_at 9.9.9.9
  check "QEMU's own DNS server answers on port 53" answers_at 10.0.2.3
  check "the known DoH address answers" curl -sS --max-time 5 -o /dev/null https://1.1.1.1/dns-query
  # The daemon's unit makes the drop-in folder when it is missing (an existing one is checked after the uninstall).
  rmdir /etc/systemd/resolved.conf.d 2>/dev/null && echo "note: removed the empty /etc/systemd/resolved.conf.d"

  step "installing corn-controld"
  for f in corn-controld cornctl corn-controld.service corn-control-dns.service vm-policies.py; do curl -fsS "$payload/$f" -o "/root/$f" || fail "download $f"; done
  install -m 644 /root/vm-policies.py /usr/local/lib/vm-policies.py
  install -m 755 /root/corn-controld /root/cornctl /usr/local/bin/
  install -m 644 /root/corn-controld.service /root/corn-control-dns.service /etc/systemd/system/
  # The test switch of Debug builds: loosening filter changes (an uninstall) wait 20 s instead of 30 min.
  mkdir -p /etc/systemd/system/corn-controld.service.d
  printf '[Service]\nExecStart=\nExecStart=/usr/local/bin/corn-controld --cooldown 20\n' >/etc/systemd/system/corn-controld.service.d/test.conf
  systemctl daemon-reload
  corn-controld --set-owner "$owner" >/dev/null
  nft_ruleset >/root/nft-before.txt
  nm_config >/root/nm-before.txt

  # The first start, with dnscrypt-proxy installed and port 53 free: the built-in filters are there but off, so
  # nothing of the system's DNS changes until the user switches one on.
  systemctl enable --now corn-controld >/dev/null 2>&1
  if ! within 30 bash -c "runuser -u $owner -- cornctl status >/dev/null 2>&1"; then
    fail "the daemon runs"
    systemctl status --no-pager corn-controld 2>&1 | sed 's/^/note: /'; journal corn-controld 60
    finish; exit 1
  fi
  ok "the daemon runs"

  step "first start: nothing changes until a filter is switched on"
  check "the built-in filters are there, all off" presets_off
  check "status says the resolver is off" bash -c "runuser -u $owner -- cornctl status | grep -q '^resolver: off'"
  # Long enough for the guard's passes and for a resolver that started to take over DNS.
  sleep 45
  check "no drop-in for systemd-resolved or NetworkManager" bash -c '! [ -e /etc/systemd/resolved.conf.d/zz-corn-control.conf ] && ! [ -e /etc/NetworkManager/conf.d/zz-corn-control.conf ]'
  check "every link's DNS servers are as before (resolvectl dns)" dns_as_before
  dns_as_before || diff <(resolvectl dns) /root/baseline-dns-all.txt | sed 's/^/note: /'
  check "/etc/resolv.conf is as before" bash -c '[ "$(readlink /etc/resolv.conf)" = "$(cat /root/baseline-resolv.txt)" ]'
  check "NetworkManager's configuration is as before" nm_as_before
  check "nftables' ruleset is as before (no table of ours)" nft_as_before
  nft_ruleset | diff - /root/nft-before.txt | head -10 | sed 's/^/note: nft: /'
  check "no resolver of ours runs or is enabled" bash -c '! systemctl is-active -q corn-control-dns.service && [ "$(systemctl is-enabled corn-control-dns.service 2>/dev/null)" != enabled ]'
  check "names resolve as before (internet)" resolves "$free"
  check "the daemon's log says it added the built-in filters" bash -c "journalctl -b --no-pager -o cat -u corn-controld | grep -q 'added the built-in filters: Adult, Ads & trackers, Malware, Protection'"

  step "switching the filters on, while something else holds port 53"
  # Something else holds port 53 when the filters come on: the resolver waits for it instead of taking it over.
  systemctl start dnscrypt-proxy.service
  within 20 bash -c 'ss -Hlnu "sport = :53" | grep -q 127.0.0.1:53' || echo "note: the distribution's dnscrypt-proxy did not listen"
  check "Adult and Protection switched on" filters_on

  step "a block with a domain and an app folder (synthetic) while something else holds port 53"
  mkdir -p "/home/$owner/blocked"
  cp /usr/bin/sleep "/home/$owner/blocked/sleep"
  cat >"/home/$owner/vm-config.json" <<EOF
{"version": 1, "blocks": [
  {"id": "00000000-0000-4000-8000-0000000000a1", "name": "VM test", "enabled": true, "mode": "continuous",
   "web": ["$blocked"], "exceptions": [], "segments": [], "continuousBreak": {"none": {}}, "lock": {"none": {}},
   "apps": [{"folder": {"path": "/home/$owner/blocked"}}]}
]}
EOF
  chown -R "$owner:" "/home/$owner/blocked" "/home/$owner/vm-config.json"
  check "cornctl import as the owner" as_owner cornctl import --from "/home/$owner/vm-config.json"
  check "status says what holds the port" \
    within 90 bash -c "runuser -u $owner -- cornctl status | grep -q '^resolver: failed: 127.0.0.1:53 is taken by dnscrypt-proxy'"
  status | sed -n '/^resolver/s/^/note: /p'
  status | grep -q '^resolver: failed: 127.0.0.1:53 is taken' || {
    { systemctl is-active dnscrypt-proxy.service dnscrypt-proxy.socket; ss -Hlnup 'sport = :53'; } 2>&1 | sed 's/^/note: /'
    journal corn-controld 25; journal dnscrypt-proxy 10
  }
  check "with the port taken, no drop-in, table or DNS change" bash -c '! [ -e /etc/systemd/resolved.conf.d/zz-corn-control.conf ] && ! nft list table inet corn_control >/dev/null 2>&1 && [ "$(resolvectl dns | grep "^Global:")" = "$(cat /root/baseline-dns.txt)" ]'
  systemctl stop dnscrypt-proxy.service
  check "the resolver runs once the port is free (internet: upstream)" within 240 resolver_running
  status | sed -n '/^resolver/s/^/note: /p'
  resolver_running || { journal corn-controld; journal corn-control-dns; }

  step "units and hardening"
  check "corn-controld runs under its unit" systemctl is-active -q corn-controld.service
  check "the resolver runs under corn-control-dns.service" systemctl is-active -q corn-control-dns.service
  check "the daemon keeps only its capabilities" bash -c '[ "$(systemctl show -p CapabilityBoundingSet --value corn-controld)" = "cap_dac_read_search cap_kill cap_net_admin cap_sys_ptrace" ]'
  check "the daemon's /etc is read-only but for the drop-in folders" bash -c 'systemctl show -p ProtectSystem --value corn-controld | grep -qx strict && systemctl show -p ReadWritePaths --value corn-controld | grep -q resolved.conf.d'
  pid=$(systemctl show -p MainPID --value corn-control-dns)
  check "dnscrypt-proxy runs as a user of its own with only CAP_NET_BIND_SERVICE" \
    bash -c "[ \$(stat -c %u /proc/$pid) -ne 0 ] && [ \"\$(grep CapEff /proc/$pid/status | awk '{print \$2}')\" = 0000000000000400 ]"
  check "the distribution's dnscrypt-proxy.service is untouched" bash -c '! systemctl is-enabled -q dnscrypt-proxy.service && ! systemctl is-active -q dnscrypt-proxy.service'
  systemd-analyze security corn-control-dns.service 2>/dev/null | tail -1 | sed 's/^/note: /'
  systemd-analyze security corn-controld.service 2>/dev/null | tail -1 | sed 's/^/note: /'

  step "blocking"
  runuser -u "$owner" -- "/home/$owner/blocked/sleep" 300 &
  app=$!
  check "an app of the active block is closed" within 10 bash -c "! kill -0 $app 2>/dev/null"
  check "the block's domain doesn't resolve through resolvectl" bash -c "[ -z \"\$(resolvectl query --legend=no -4 $blocked 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+')\" ]"
  check "nor through a plain query to 127.0.0.53" bash -c "[ -z \"\$(dig +short @127.0.0.53 $blocked A | grep -E '^[0-9.]+$')\" ]"
  dns_check "another domain resolves through both (internet: upstream)" resolves "$free"
  check "a public server on port 53 is refused" refused_at 9.9.9.9
  check "QEMU's own DNS server is refused" refused_at 10.0.2.3
  check "a known DoH address is refused" bash -c '! curl -sS --max-time 5 -o /dev/null https://1.1.1.1/dns-query 2>/dev/null'
  dns_check "system DNS asks only 127.0.0.1" global_local
  check "ufw stays on" bash -c 'ufw status | grep -q "Status: active"'
  check "ufw's rules are intact" ufw_intact
  ufw_intact || diff <(ufw_rules) /root/ufw-before.txt | head -20

  step "browser policies"
  check "the policy files are there once protection is on" within 40 policy_files_there
  check "a normal user can read every one" policies_readable
  check "status says the browser policies are written" bash -c "runuser -u $owner -- cornctl status | grep -qx 'browser policies: written'"
  status | sed -n '/^browser policies/s/^/note: /p'
  check "Firefox's file: the user's key stays under ours, no EnterprisePoliciesEnabled" json_true "$firefox_policies" \
    'd["policies"]["DisableTelemetry"] is True and d["policies"]["DNSOverHTTPS"] == {"Enabled": False, "Locked": True} and "EnterprisePoliciesEnabled" not in d["policies"]'
  check "Zen's file: the shipped policies and extension entry under ours" json_true "$zen_policies" \
    'd["policies"]["DisableFirefoxStudies"] is True and "vmtest@example" in d["policies"]["ExtensionSettings"] and d["policies"]["ExtensionSettings"]["*"]["blocked_permissions"] == ["proxy"]'
  check "Brave's file turns its VPN and Tor windows off" json_true /etc/brave/policies/managed/corn-control.json \
    'd["BraveVPNDisabled"] is True and d["TorDisabled"] is True and d["DnsOverHttpsMode"] == "off"'
  check "Chromium's folder keeps its mode and the other program's file" bash -c \
    '[ "$(stat -c %a /etc/chromium/policies/managed)" = 775 ] && grep -q example.org /etc/chromium/policies/managed/other.json'
  ours="DNSOverHTTPS.Enabled=false DNSOverHTTPS.Locked=true Proxy.Mode=none Proxy.Locked=true ExtensionSettings.*.blocked_permissions=proxy"
  check "a real Firefox, headless, has our policies and the user's active" browser_policies firefox $ours DisableTelemetry=true
  # Every policy of the package's own file stays active too.
  shipped_keys=$(python3 -c 'import json; print(" ".join(json.load(open("/root/zen-shipped-package.json"))["policies"]))')
  check "a real Zen, headless, has our policies and the shipped ones active" \
    browser_policies zen-browser $ours DisableFirefoxStudies=true ExtensionSettings.vmtest@example.installation_mode=blocked $shipped_keys
  json_edit "$zen_shipped" 'd["policies"]["DisableAppUpdate"] = True'
  check "a change of the shipped file is picked up within the guard interval" within 40 json_true "$zen_policies" 'd["policies"].get("DisableAppUpdate") is True'
  rm -f /etc/opt/edge/policies/managed/corn-control.json
  rm -r /etc/brave
  check "a deleted file and a deleted folder are back within the guard interval" within 40 bash -c \
    '[ -f /etc/opt/edge/policies/managed/corn-control.json ] && [ -f /etc/brave/policies/managed/corn-control.json ] && [ "$(stat -c %a /etc/brave/policies/managed)" = 755 ]'
  journal corn-controld 60 | grep -iE 'polic|bind|systemd-run' | tail -5
  json_edit "$zen_policies" 'd["policies"]["DNSOverHTTPS"]["Enabled"] = True'
  check "a changed file is put back within the guard interval" within 40 json_true "$zen_policies" \
    'd["policies"]["DNSOverHTTPS"]["Enabled"] is False and d["policies"]["DisableFirefoxStudies"] is True'
  printf '{ oops' >"$firefox_policies"
  check "a user's file that isn't JSON: status says so" within 40 bash -c "runuser -u $owner -- cornctl status | grep -q '^browser policies: failed: .*$firefox_policies is not a JSON object'"
  check "and the file is left as it is" bash -c "[ \"\$(cat $firefox_policies)\" = '{ oops' ]"
  printf '{"policies": {"DisableTelemetry": true, "DisablePocket": true}}\n' >"$firefox_policies"
  check "once it is JSON again ours is merged in within the guard interval" within 40 json_true "$firefox_policies" \
    'd["policies"]["DisablePocket"] is True and d["policies"]["Proxy"]["Mode"] == "none"'

  step "the session's compositor is spared, also under another socket name"
  # Stand-ins for a compositor: a copy of python in the block's folder (so a rule catches it) that inherits a
  # listening socket in the runtime folder, bound before the exec so no pass sees it without one (setpriv execs, so
  # the pid is the stand-in's).
  uid=$(id -u "$owner"); rt=/run/user/$uid
  mkdir -p "$rt" && chown "$owner:" "$rt" && chmod 700 "$rt"
  cp "$(readlink -f /usr/bin/python3)" "/home/$owner/blocked/python3"; chown "$owner:" "/home/$owner/blocked/python3"
  chmod 666 /dev/dri/card0 2>/dev/null || echo "note: no /dev/dri/card0"
  fake_compositor() {  # SOCKET-NAME OPEN-THE-DISPLAY(0|1)
    setpriv --reuid="$owner" --regid="$owner" --init-groups python3 -c '
import os, socket, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(); os.set_inheritable(s.fileno(), True)
if sys.argv[2] == "1":
    os.set_inheritable(os.open("/dev/dri/card0", os.O_RDWR), True)
py = sys.argv[3]
os.execv(py, [py, "-c", "import time; time.sleep(300)"])' "$rt/$1" "$2" "/home/$owner/blocked/python3" >/dev/null 2>&1 &
    echo $!
  }
  alive_after() { sleep "$2"; kill -0 "$1" 2>/dev/null; }
  c1=$(fake_compositor wayland-7 0); c2=$(fake_compositor compositor-0 1); c3=$(fake_compositor compositor-1 0)
  check "a process listening on wayland-N is spared" alive_after "$c1" 15
  check "one listening on another name that drives the display is spared" alive_after "$c2" 0
  check "one listening on another name without the display is closed" bash -c "! kill -0 $c3 2>/dev/null"
  kill "$c1" "$c2" "$c3" 2>/dev/null; rm -f "$rt/wayland-7" "$rt/compositor-0" "$rt/compositor-1"
  journal corn-controld 8 | grep -i 'clos' || true

  step "NetworkManager reconnect"
  conn=$(nmcli -t -f NAME,TYPE connection show --active | awk -F: '$2 ~ /ethernet/ {print $1; exit}')
  reconnect() { nmcli connection down "$conn" && nmcli connection up "$conn"; }
  check "NetworkManager has an active ethernet connection" [ -n "$conn" ]
  check "the connection goes down and comes up again" reconnect
  sleep 3
  dns_check "after a reconnect DNS still asks only 127.0.0.1" global_local
  check "after a reconnect the block's domain still doesn't resolve" within 20 filtering

  step "WireGuard with its own DNS server (two network namespaces)"
  ip netns add cornpeer
  ip link add vcorn0 type veth peer name vcorn1
  ip link set vcorn1 netns cornpeer
  nmcli device set vcorn0 managed no >/dev/null 2>&1
  ip addr add 10.98.0.1/24 dev vcorn0 && ip link set vcorn0 up
  ip -n cornpeer addr add 10.98.0.2/24 dev vcorn1 && ip -n cornpeer link set vcorn1 up && ip -n cornpeer link set lo up
  wg genkey >/root/wg-a.key; wg pubkey </root/wg-a.key >/root/wg-a.pub
  wg genkey >/root/wg-b.key; wg pubkey </root/wg-b.key >/root/wg-b.pub
  ip -n cornpeer link add wgpeer type wireguard
  ip netns exec cornpeer wg set wgpeer listen-port 51820 private-key /root/wg-b.key peer "$(cat /root/wg-a.pub)" allowed-ips 10.99.0.2/32
  ip -n cornpeer addr add 10.99.0.1/24 dev wgpeer && ip -n cornpeer link set wgpeer up
  # The VPN's DNS server answers every name with 10.99.0.99.
  ip netns exec cornpeer dnsmasq --no-resolv --no-hosts --bind-interfaces --listen-address=10.99.0.1 --address=/#/10.99.0.99 --pid-file=/root/dnsmasq.pid
  cat >/root/wgcorn.conf <<EOF
[Interface]
PrivateKey = $(cat /root/wg-a.key)
Address = 10.99.0.2/24
DNS = 10.99.0.1

[Peer]
PublicKey = $(cat /root/wg-b.pub)
Endpoint = 10.98.0.2:51820
AllowedIPs = 10.99.0.0/24
PersistentKeepalive = 5
EOF
  nmcli connection import type wireguard file /root/wgcorn.conf >/dev/null && nmcli connection up wgcorn >/dev/null 2>&1
  check "the tunnel works" within 20 ping -c1 -W2 10.99.0.1
  check "the VPN's DNS server answers inside its namespace" bash -c '[ "$(ip netns exec cornpeer dig +short @10.99.0.1 example.org A)" = 10.99.0.99 ]'
  dns_check "with the VPN up, DNS still asks only 127.0.0.1" global_local
  check "with the VPN up, the block's domain still doesn't resolve" no_vpn_bypass
  check "the VPN's DNS server on port 53 is refused" refused_at 10.99.0.1
  # A VPN client that hands its server to systemd-resolved itself, for every domain.
  resolvectl dns wgcorn 10.99.0.1; resolvectl domain wgcorn '~.'
  resolvectl flush-caches
  check "a VPN server pushed into resolved for every domain doesn't bypass it" no_vpn_bypass
  nmcli connection delete wgcorn >/dev/null 2>&1
  kill "$(cat /root/dnsmasq.pid)" 2>/dev/null
  ip netns del cornpeer; ip link del vcorn0 2>/dev/null

  step "repairs"
  nft flush ruleset
  check "after nft flush ruleset the table is back within the guard interval" within 40 table
  ufw reload >/dev/null
  rm -f /etc/systemd/resolved.conf.d/zz-corn-control.conf
  check "a deleted drop-in is back within the guard interval" within 40 bash -c '[ -f /etc/systemd/resolved.conf.d/zz-corn-control.conf ] && resolvectl dns | grep -q "^Global: 127.0.0.1$"'
  check "still filtering after the repairs" within 20 filtering
  old=$(pid_of corn-control-dns)
  systemctl stop corn-control-dns.service
  check "a stopped resolver is started again by the guard" within 45 new_resolver_pid "$old"
  check "a stopped resolver doesn't leave DNS dead once the guard ran (caches flushed)" within 30 fresh_resolves "$free"

  step "a resolver that hangs, and a machine that is offline"
  hung=$(pid_of corn-control-dns)
  kill -STOP "$hung"
  check "a hung resolver: status stops saying running" within 70 not_running
  status | sed -n '/^resolver/s/^/note: /p'
  check "a hung resolver is restarted after three passes" within 150 new_resolver_pid "$hung"
  check "and answers again (caches flushed)" within 60 fresh_resolves "$free"
  check "and status says running again" within 60 resolver_running
  # Offline: nothing but loopback leaves the machine (a table of the test's own, removed afterwards).
  nft add table inet vmtest
  nft add chain inet vmtest out '{ type filter hook output priority -10; policy accept; }'
  nft add rule inet vmtest out oifname != lo drop
  online=$(pid_of corn-control-dns)
  check "offline: a name not in any cache gets no answer through the resolver" \
    bash -c "! dig +time=3 +tries=1 @127.0.0.1 offline-$RANDOM.example.com A | grep -qE 'status: (NOERROR|NXDOMAIN)'"
  check "offline: the resolver still answers the probe's own name" \
    bash -c "dig +time=3 +tries=1 @127.0.0.1 corn-control-probe.test A | grep -q 'status: NXDOMAIN'"
  sleep 100
  check "offline for more than three passes: the resolver was not restarted" [ "$(pid_of corn-control-dns)" = "$online" ]
  check "offline: our table and drop-ins removed are back within the guard interval" offline_repairs
  # Without any address (Wi-Fi off), systemd-resolved itself says there is no network. The link changed, so the daemon
  # asks its upstream at once and says why names don't resolve.
  nft delete table inet vmtest
  check "back online: names resolve (caches flushed)" within 60 fresh_resolves "$free"
  check "and status says running" within 60 resolver_running
  nmcli connection down "$conn" >/dev/null 2>&1
  check "the network link down: status says there is no way out" within 100 no_way_out
  status | sed -n '/^resolver/s/^/note: /p'
  check "the network link down: our table and drop-ins removed are back within the guard interval" offline_repairs
  check "and the block's domain doesn't resolve" blocked_now
  status | sed -n '/^resolver/s/^/note: /p'
  nmcli connection up "$conn" >/dev/null 2>&1
  check "the network link up again: names resolve (caches flushed)" within 90 fresh_resolves "$free"
  check "and status says running again" within 60 resolver_running

  step "uninstall"
  check "uninstall finishes (cooldown 20 s)" uninstall
  check "after uninstall names resolve (internet)" within 30 resolves "$free"
  check "after uninstall the block's domain resolves again" within 30 resolves "$blocked"
  check "after uninstall no table, drop-in, store file, cache or running unit of ours remains" clean
  check "after uninstall every link's DNS servers are as before (resolvectl dns)" within 30 dns_as_before
  dns_as_before || diff <(resolvectl dns) /root/baseline-dns-all.txt | sed 's/^/note: /'
  check "after uninstall /etc/resolv.conf is as before" bash -c '[ "$(readlink /etc/resolv.conf)" = "$(cat /root/baseline-resolv.txt)" ]'
  check "after uninstall every browser policy file and folder is as before" policies_as_before
  policies_as_before || diff <(policy_tree) /root/policies-before.txt | sed 's/^/note: /'
  check "ufw is still on" bash -c 'ufw status | grep -q "Status: active"'
  check "the resolver unit is not enabled" bash -c '[ "$(systemctl is-enabled corn-control-dns.service)" != enabled ]'

  vpn_steps

  step "an existing drop-in folder keeps its mode when the daemon starts"
  chmod 0775 /etc/systemd/resolved.conf.d
  systemctl restart corn-controld
  within 30 bash -c "runuser -u $owner -- cornctl status >/dev/null 2>&1" || echo "note: the daemon did not answer after its restart"
  check "the daemon's start left /etc/systemd/resolved.conf.d at 0775" [ "$(stat -c %a /etc/systemd/resolved.conf.d)" = 775 ]

  step "set up again, then a forced reboot in the middle of it"
  setup_again
  if first_dropin; then
    freeze_daemon
    ok "setup reached its first drop-in"
    check "the reboot comes in the middle of setup (a drop-in, no table yet)" no_table
    finish
    sync
    systemctl reboot --force
    sleep 60
  else
    fail "setup reached its first drop-in"
    finish
  fi
  exit 0
fi

# --- phase 2: after the reboot ---
step "after a forced reboot in the middle of setup"
check "the daemon came back" within 60 systemctl is-active -q corn-controld.service
working_check "the setup finishes after the reboot (internet: upstream)" 240
check "an app of the active block is still closed" bash -c "runuser -u $owner -- /home/$owner/blocked/sleep 300 & p=\$!; for i in \$(seq 10); do kill -0 \$p 2>/dev/null || exit 0; sleep 1; done; kill \$p; exit 1"

step "kill -9 in the middle of setup"
check "uninstall finishes" uninstall
setup_again
if first_dropin; then
  freeze_daemon
  check "the kill comes in the middle of setup (a drop-in, no table yet)" no_table
  kill -9 "$(pid_of corn-controld)"
  ok "killed the daemon once its first drop-in was there"
else
  fail "setup reached its first drop-in"
fi
working_check "after kill -9 systemd restarts the daemon and the setup finishes" 240

step "kill -9 in the middle of taking down"
as_owner cornctl uninstall >/dev/null 2>&1
if soon 120 no_table; then
  freeze_daemon
  check "the kill comes in the middle of taking down (no table, the resolver still up)" \
    systemctl is-active -q corn-control-dns.service
  kill -9 "$(pid_of corn-controld)"
  ok "killed the daemon once its table was gone"
else
  fail "taking down removed the table"
fi
check "after kill -9 the uninstall finishes" wait_uninstalled
check "after it names resolve (internet)" within 30 resolves "$free"
check "and nothing of ours remains" clean
check "and every link's DNS servers are as before (resolvectl dns)" within 30 dns_as_before
dns_as_before || diff <(resolvectl dns) /root/baseline-dns-all.txt | sed 's/^/note: /'
check "and every browser policy file and folder is as before" policies_as_before
policies_as_before || diff <(policy_tree) /root/policies-before.txt | sed 's/^/note: /'
finish
