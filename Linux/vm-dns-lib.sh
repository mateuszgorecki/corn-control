# shellcheck shell=bash
# What the VM tests that look at DNS share (Linux/vm-guest.sh, Linux/vm-package.sh; sourced as root in the guest): the
# results, what the checks look at, and a WireGuard VPN of NetworkManager's in a network namespace. The script that
# sources it sets `phase` and `payload`. Checks compare with what it recorded in /root before the daemon came.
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

# Makes the VPN's server (a network namespace with a DNS server) and its connection, down.
vpn_make() {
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
}
# Takes the VPN and its server away.
vpn_remove() {
  nmcli connection delete "$vpn" >/dev/null 2>&1
  kill "$(cat /root/dnsmasq-vpn.pid)" 2>/dev/null
  ip netns del vpnpeer; ip link del vvpn0 2>/dev/null
}
