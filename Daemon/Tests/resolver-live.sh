#!/usr/bin/env bash
# Root live check of the daemon's resolver. Run it in a test VM only: it installs dnscrypt-proxy, loads a
# pf anchor and points every network service's DNS at 127.0.0.1, then puts all of that back.
#
# A Debug daemon runs in its root test mode (`--system`: the real resolver, pf and DNS settings, under the
# test names pl.mateusz.corncontrol.dnscrypt-proxy.test and corn_controld_test, store in a temporary
# directory) with a 20 s cooldown. It checks that:
#   1. the daemon downloads and verifies dnscrypt-proxy, starts it and reports `resolver: running`;
#   2. the config, the pf rules, the plist, the binary and the files the resolver reads are uchg, and even
#      root can't write to them;
#   3. the system's DNS goes through 127.0.0.1, plain DNS (UDP and TCP) and DoT to another server are
#      refused by pf, and the bootstrap address is let through;
#   4. a block's domain gets the block answer (while an allowed name still resolves) within a few seconds
#      of the block starting, and resolves normally again within a few seconds of it ending;
#   5. switching a filter off waits out the cooldown: its domain stays blocked, `cornctl status` shows the
#      waiting change, and it resolves once the cooldown is over;
#   6. with the daemon killed, the resolver and pf keep blocking;
#   7. the browser policies: the test preference domains pl.mateusz.corncontrol.test.gecko and
#      pl.mateusz.corncontrol.test.chromium (no browser reads them) are in /Library/Managed Preferences with
#      the policy keys, uchg, the foreign key seeded into the Chromium file before the start kept; a file
#      removed while the daemon runs is back within one 30 s pass; once Protection is gone (taken out of the
#      stopped daemon's state.json, then the cooldown) the Chromium file is the seeded one again, byte for
#      byte, and the Gecko file, which wasn't there before, is removed.
# pf's refusals are proven by the packet counters of the anchor's own rules (pfctl -vsr): a probe that gets
# no answer must also be counted by the block rule for its protocol and port, so a network that already
# blocks plain DNS before the machine doesn't pass for pf. Where plain DNS to 8.8.8.8 works before the test,
# the same probe must also stop working; where the bootstrap address answers before, it must still answer.
# No step needs plain DNS to anything but 127.0.0.1.
# Step 4 also checks that a changed list reaches dnscrypt-proxy by SIGHUP: same PID, "Received SIGHUP" in
# its log. Before anything changes it saves pf (filter, NAT and dummynet rules, every anchor, tables with
# their addresses, options, on/off) and the test job's launchd override, and refuses to run when it
# can't. Afterwards it undoes what the daemon does (its anchor, its reference in the filter rules, its pf
# enable reference) and compares everything with what it saved. A restore that doesn't match fails the
# run and keeps the saved state in its work directory.
# Needs internet access (GitHub, the filtering upstream). Takes about 2 minutes.
#
#   sudo [PRODUCTS=dir] Daemon/Tests/resolver-live.sh [CORN_CONTROLD] [CORNCTL]
#
# Defaults: the xcodebuild Debug product in .build/xcode and `swift build` of cornctl.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "FAIL: run with sudo (this test changes pf and the DNS settings, then restores them)" >&2; exit 1; }
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
root="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=system-state.sh
source "$root/Daemon/Tests/system-state.sh"
products="${PRODUCTS:-$root/.build/xcode/Build/Products/Debug}"
daemon="$products/corn-controld"
[[ -x "$daemon" ]] || daemon="$products/CornControl.app/Contents/MacOS/corn-controld"
daemon="${1:-$daemon}"
cornctl="${2:-${CORNCTL:-$root/CornCore/.build/debug/cornctl}}"
[[ -x "$daemon" ]] || { echo "FAIL: no daemon at $daemon" >&2; exit 1; }
[[ -x "$cornctl" ]] || { echo "FAIL: no cornctl at $cornctl" >&2; exit 1; }

label=pl.mateusz.corncontrol.dnscrypt-proxy.test
anchor=corn_controld_test
cooldown=20
block_domain=example.org     # blocked by the block "Live"
filter_domain=example.net    # blocked by the filter "Loosen"
bootstrap=185.228.168.10     # the Protection filter's first bootstrap address
managed="/Library/Managed Preferences"
gecko_policy="$managed/pl.mateusz.corncontrol.test.gecko.plist"
chromium_policy="$managed/pl.mateusz.corncontrol.test.chromium.plist"
work="$(mktemp -d /private/var/tmp/corn-control-resolver.XXXXXX)"
store="$work/store"
resolver="$store/resolver"
pid=""
# Until the pre-flight checks pass nothing on the system has been touched, so only the work dir goes.
trap 'rm -rf "$work"' EXIT
# An interrupt goes through exit too, so the EXIT trap (this one, later cleanup) always runs.
trap 'exit 130' INT TERM HUP

services() { networksetup -listallnetworkservices | tail -n +2 | sed 's/^\*//'; }
dns_of() { networksetup -getdnsservers "$1" 2>/dev/null | grep -v '^(' | grep -v "There aren't any" || true; }

stop() { if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi; }
cleanup() {
  set +e
  stop
  launchctl bootout "system/$label" 2>/dev/null
  local restored=1
  # Our anchor emptied, the filter rules as they were (without our reference), the daemon's pf enable
  # reference released; then everything compared with the snapshot.
  pf_restore "$pf_saved" "$anchor" "$resolver/pf-enable-tokens.txt" || restored=0
  launchd_restore "$label" "$label_was" || restored=0
  while IFS=$'\t' read -r svc servers; do
    [[ -n "$svc" ]] || continue
    # shellcheck disable=SC2086 # one argument per saved server
    if [[ -n "${servers// /}" ]]; then networksetup -setdnsservers "$svc" $servers; else networksetup -setdnsservers "$svc" Empty; fi
  done <"$dns_saved"
  dscacheutil -flushcache; killall -HUP mDNSResponder 2>/dev/null
  # The test preference domains didn't exist before the test (checked), nor maybe the folder.
  chflags nouchg "$gecko_policy" "$chromium_policy" 2>/dev/null
  rm -f "$gecko_policy" "$chromium_policy"
  (( managed_existed )) || rmdir "$managed" 2>/dev/null
  killall cfprefsd 2>/dev/null
  chflags -R nouchg "$work" 2>/dev/null
  if (( restored )); then
    rm -rf "$work"
  else
    echo "RESTORE FAILED: the state saved before the test stays in $pf_saved; put it back by hand" >&2
    exit 1
  fi
}
fail() {
  echo "FAIL: $*" >&2
  echo "--- daemon log" >&2; cat "$work/daemon.out" >&2 || true
  echo "--- dnscrypt-proxy log" >&2; tail -n 30 "$resolver/dnscrypt-proxy.log" >&2 || true
  exit 1
}
ctl() { "$cornctl" --dev "$store" "$@"; }
# A records SERVER NAME answers (empty when blocked or refused); extra arguments go to dig (e.g. +tcp).
dq() { dig +short +time=2 +tries=1 "@$1" "$2" A "${@:3}" 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' || true; }
# Probes that succeed when they get through to 8.8.8.8: plain DNS over UDP and TCP, a DoT connection.
plain_udp() { [[ -n "$(dq 8.8.8.8 apple.com)" ]]; }
plain_tcp() { [[ -n "$(dq 8.8.8.8 apple.com +tcp)" ]]; }
dot_connects() { nc -z -G 2 8.8.8.8 853 >/dev/null 2>&1; }
# pf_refuses PROTO PORT WHAT PROBE...: PROBE must not get through and the anchor's block rule for PROTO and
# PORT must count its packets, so the refusal is pf's own and not the network's.
pf_refuses() {
  local proto=$1 port=$2 what=$3 before after
  shift 3
  before="$(pf_dns_packets "$anchor" block "$proto" "$port")" \
    || fail "can't read the counters of $anchor's block rule for $proto port $port"
  if "$@"; then fail "$what still gets through"; fi
  after="$(pf_dns_packets "$anchor" block "$proto" "$port")" \
    || fail "can't read the counters of $anchor's block rule for $proto port $port"
  (( after > before )) \
    || fail "$what got no answer, but $anchor's block rule for $proto port $port counted none of it ($before -> $after packets): the refusal is not pf's"
  echo "   $what: refused by pf ($proto port $port block rule: $before -> $after packets)"
}
resolves() { [[ -n "$(dq 127.0.0.1 "$1")" ]]; }
# NAME gets dnscrypt-proxy's block answer at 127.0.0.1 (NOERROR with the "locally blocked" HINFO), while
# an unrelated allowed name resolves at the same time, so a dead resolver doesn't pass for a block.
is_blocked() {
  local out
  out="$(dig +time=2 +tries=1 @127.0.0.1 "$1" A 2>/dev/null)" || return 1
  grep -q 'status: NOERROR' <<<"$out" && grep -q 'locally blocked' <<<"$out" && resolves apple.com
}
# Waits up to $2 seconds for NAME $1 to be blocked / to resolve at 127.0.0.1.
becomes_blocked() { for _ in $(seq "$2"); do is_blocked "$1" && return 0; sleep 1; done; return 1; }
becomes_resolvable() { for _ in $(seq "$2"); do resolves "$1" && return 0; sleep 1; done; return 1; }
resolver_pid() { launchctl print "system/$label" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }'; }
# How many SIGHUP reloads dnscrypt-proxy has logged.
sighups() { local n; n="$(grep -c 'Received SIGHUP signal' "$resolver/dnscrypt-proxy.log" 2>/dev/null)" || true; echo "${n:-0}"; }

# The same signs of corn-control-macos.sh's resolver the daemon checks (ScriptInstall).
script_label=local.corn-control.dnscrypt-proxy
launchctl print "system/$script_label" >/dev/null 2>&1 \
  && fail "corn-control-macos.sh's resolver is installed ($script_label is loaded); run this on a machine without it"
for f in /Library/LaunchDaemons/local.corn-control.dnscrypt-proxy.plist /usr/local/corn-control/bin/dnscrypt-proxy \
  /usr/local/corn-control/etc/dnscrypt-proxy.toml; do
  [[ -e "$f" ]] && fail "corn-control-macos.sh's resolver is installed ($f); run this on a machine without it"
done
for f in "$gecko_policy" "$chromium_policy"; do
  [[ -e "$f" ]] && fail "$f exists before the test; remove it (chflags nouchg, rm) or run this on a clean machine"
done
managed_existed=0
[[ -d "$managed" ]] && managed_existed=1
if lsof -nP -iUDP:53 2>/dev/null | awk 'NR>1 && $9 ~ /:53$/' | grep -q .; then fail "something already listens on port 53"; fi
# Where plain DNS works before the test, step 3 also checks that it stops working; where the network
# already blocks it, the rule counters alone tell pf's refusal from the network's.
if plain_udp; then
  echo "plain DNS to 8.8.8.8 works before the test: pf's refusal is checked by the answers and the rule counters"
else
  echo "plain DNS to 8.8.8.8 does not work before the test (blocked by the network): pf's refusal is checked by the rule counters"
fi
bootstrap_before=0
if [[ -n "$(dq "$bootstrap" apple.com)" ]]; then bootstrap_before=1; fi

# From here on the system changes; cleanup puts back each network service's DNS servers, pf's filter and
# NAT rules, whether pf was on, and the test job's launchd override. Nothing starts unless all of it was
# saved.
pf_saved="$work/pf-before"
mkdir -p "$pf_saved"
pf_save "$pf_saved" || fail "can't read all of pf's state (rules, anchors, tables, options, on/off), so the test couldn't put it back"
label_was="$(launchd_state "$label")" || fail "can't read launchd's overrides, so the test couldn't put $label's back"
dns_saved="$work/dns-before.txt"
: >"$dns_saved"
while IFS= read -r svc; do
  [[ -n "$svc" ]] || continue
  printf '%s\t%s\n' "$svc" "$(dns_of "$svc" | tr '\n' ' ')" >>"$dns_saved"
done < <(services)
trap cleanup EXIT

# A Chromium policy file with a foreign key, as an admin might have left it, kept to compare after restore.
mkdir -p "$managed"
cat >"$chromium_policy" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>HomepageLocation</key><string>https://example.com/</string>
  <key>DnsOverHttpsMode</key><string>secure</string>
</dict>
</plist>
EOF
cp -p "$chromium_policy" "$work/chromium-policy-seed.plist"

cat >"$work/config.json" <<'EOF'
{
  "version": 1,
  "blocks": [
    {
      "id": "5E5E0000-0000-4000-8000-0000000000B1", "name": "Live", "enabled": false, "mode": "continuous",
      "web": ["example.org"], "exceptions": [], "apps": [], "segments": [],
      "continuousBreak": { "none": {} }, "lock": { "none": {} }
    }
  ],
  "filters": [
    {
      "id": "5E5E0000-0000-4000-8000-0000000000F1", "name": "Protection",
      "extraDomains": ["use-application-dns.net"],
      "resolver": { "upstream": "cleanbrowsing-adult", "bootstrap": ["185.228.168.10", "185.228.169.11"], "safeSearch": true }
    },
    { "id": "5E5E0000-0000-4000-8000-0000000000F2", "name": "Loosen", "extraDomains": ["example.net"] }
  ]
}
EOF

mkdir -p "$store"
start_daemon() {
  "$daemon" --dev "$store" --system --cooldown "$cooldown" --no-backstop >>"$work/daemon.out" 2>&1 &
  pid=$!
  for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
  ctl status >/dev/null || fail "daemon did not answer"
}
start_daemon
ctl import --from "$work/config.json"

echo "1. the daemon installs and starts dnscrypt-proxy"
for _ in $(seq 120); do ctl status | grep -q "resolver: running" && break; sleep 1; done
ctl status | grep -q "resolver: running" || fail "the resolver is not running after 2 minutes: $(ctl status | grep resolver)"
"$store/bin/dnscrypt-proxy" -version
[[ "$(stat -f %Su "$store/bin/dnscrypt-proxy")" == root ]] || fail "the binary is not root-owned"
launchctl print "system/$label" >/dev/null || fail "the launchd job $label is not loaded"

echo "2. the files are uchg"
for f in "$resolver/dnscrypt-proxy.toml" "$resolver/$anchor.pf" "$resolver/$label.plist" "$store/bin/dnscrypt-proxy" \
  "$resolver/resolver-blocked-names.txt" "$resolver/allowed-names.txt" "$resolver/cloaking-rules.txt"; do
  [[ "$(stat -f %Sf "$f")" == *uchg* ]] || fail "$f is not uchg"
  if (echo "# tampered" >>"$f") 2>/dev/null; then fail "root could append to $f"; fi
done

echo "3. DNS goes through the resolver; pf refuses plain DNS elsewhere"
while IFS= read -r svc; do
  [[ -n "$svc" ]] || continue
  [[ "$(dns_of "$svc")" == 127.0.0.1 ]] || fail "$svc does not use 127.0.0.1"
done < <(services)
resolves apple.com || fail "apple.com does not resolve through 127.0.0.1"
pfctl -a "$anchor" -s rules | grep -q "dns_ok" || fail "the anchor $anchor holds no DNS rules"
if [[ "$(cat "$pf_saved/pf-enabled.txt")" == 0 ]]; then
  [[ -s "$resolver/pf-enable-tokens.txt" ]] || fail "pf was off before the test, yet the daemon kept no enable reference to release"
else
  [[ ! -s "$resolver/pf-enable-tokens.txt" ]] || fail "pf was already on, yet the daemon took an enable reference"
fi
pf_refuses udp 53 "plain DNS to 8.8.8.8 over UDP" plain_udp
pf_refuses tcp 53 "plain DNS to 8.8.8.8 over TCP" plain_tcp
pf_refuses tcp 853 "DoT to 8.8.8.8" dot_connects
passed_before="$(pf_dns_packets "$anchor" pass udp 53)" || fail "can't read the counters of $anchor's pass rule for udp port 53"
answer="$(dq "$bootstrap" apple.com)"
passed_after="$(pf_dns_packets "$anchor" pass udp 53)" || fail "can't read the counters of $anchor's pass rule for udp port 53"
(( passed_after > passed_before )) || fail "a query to the bootstrap address $bootstrap did not go through $anchor's pass rule"
if (( bootstrap_before )); then
  [[ -n "$answer" ]] || fail "the bootstrap address $bootstrap answered before the test, now it doesn't"
else
  echo "   the bootstrap address $bootstrap did not answer before the test either; only pf's pass rule is checked"
fi
echo "   the bootstrap address $bootstrap: let through by pf ($passed_before -> $passed_after packets)"
is_blocked "$filter_domain" || fail "$filter_domain (filter Loosen) does not get the block answer"

echo "4. a block's domain follows the block within seconds, reread by SIGHUP"
resolves "$block_domain" || fail "$block_domain does not resolve before its block starts"
pid_before="$(resolver_pid)"
[[ -n "$pid_before" ]] || fail "launchd shows no PID for $label"
hups_before="$(sighups)"
ctl enable Live
start=$SECONDS
becomes_blocked "$block_domain" 10 || fail "$block_domain still resolves 10 s after the block started"
echo "   blocked after $((SECONDS - start)) s"
[[ "$(resolver_pid)" == "$pid_before" ]] \
  || fail "dnscrypt-proxy has a new PID ($pid_before -> $(resolver_pid)) after a list change: it was restarted, not reloaded"
(( $(sighups) > hups_before )) || fail "dnscrypt-proxy's log shows no SIGHUP reload for the list change"
echo "   same PID $pid_before, reloaded by SIGHUP"
ctl disable Live
start=$SECONDS
becomes_resolvable "$block_domain" 10 || fail "$block_domain is still blocked 10 s after the block ended"
echo "   resolves again after $((SECONDS - start)) s"

echo "5. switching a filter off waits for the cooldown ($cooldown s)"
ctl filters disable Loosen
start=$SECONDS
sleep 5
is_blocked "$filter_domain" || fail "$filter_domain is not blocked $((SECONDS - start)) s after its filter was switched off"
ctl status | grep -q "Loosen: loosening change applies at" || fail "cornctl status does not show the waiting change"
becomes_resolvable "$filter_domain" $((cooldown + 15)) || fail "$filter_domain is still blocked after the cooldown"
(( SECONDS - start >= cooldown - 1 )) || fail "$filter_domain resolved after $((SECONDS - start)) s, before the cooldown"
echo "   resolves after $((SECONDS - start)) s"

echo "6. the resolver keeps blocking with the daemon gone"
ctl enable Live
becomes_blocked "$block_domain" 10 || fail "$block_domain is not blocked after the block started again"
stop
sleep 3
is_blocked "$block_domain" || fail "$block_domain is not blocked with the daemon gone"
pf_refuses udp 53 "plain DNS to 8.8.8.8 with the daemon gone" plain_udp

echo "7. the browser policies are written, put back and restored"
# plist_value FILE KEYPATH prints the value (empty when missing).
plist_value() { plutil -extract "$2" raw -o - "$1" 2>/dev/null || true; }
for f in "$gecko_policy" "$chromium_policy"; do
  [[ -f "$f" ]] || fail "$f was not written"
  [[ "$(stat -f %Sf "$f")" == *uchg* ]] || fail "$f is not uchg"
  if (echo "# tampered" >>"$f") 2>/dev/null; then fail "root could append to $f"; fi
done
[[ "$(plist_value "$gecko_policy" EnterprisePoliciesEnabled)" == true ]] || fail "the Gecko file lacks EnterprisePoliciesEnabled"
[[ "$(plist_value "$gecko_policy" DNSOverHTTPS.Enabled)" == false ]] || fail "the Gecko file doesn't turn DoH off"
[[ "$(plist_value "$chromium_policy" DnsOverHttpsMode)" == off ]] || fail "the Chromium file doesn't turn DoH off"
[[ "$(plist_value "$chromium_policy" 'ExtensionSettings.*.blocked_permissions.1')" == vpnProvider ]] \
  || fail "the Chromium file doesn't block VPN extensions"
[[ "$(plist_value "$chromium_policy" HomepageLocation)" == "https://example.com/" ]] || fail "the Chromium file lost its foreign key"
[[ -f "$store/policies/originals/pl.mateusz.corncontrol.test.chromium.plist.orig" ]] || fail "no .orig kept for the Chromium file"
[[ -f "$store/policies/originals/pl.mateusz.corncontrol.test.gecko.none" ]] || fail "no .none kept for the Gecko file"
start_daemon
for _ in $(seq 60); do ctl status | grep -q "resolver: running" && break; sleep 1; done
chflags nouchg "$gecko_policy"
rm "$gecko_policy"
start=$SECONDS
for _ in $(seq 40); do [[ -f "$gecko_policy" ]] && break; sleep 1; done
[[ -f "$gecko_policy" ]] || fail "the removed Gecko file is not back 40 s later"
[[ "$(stat -f %Sf "$gecko_policy")" == *uchg* ]] || fail "the Gecko file put back is not uchg"
echo "   the removed file is back after $((SECONDS - start)) s"
stop
jq 'del(.configuration.filters[] | select(.resolver != null))' "$store/state.json" >"$work/state.json" \
  || fail "can't take Protection out of $store/state.json"
cat "$work/state.json" >"$store/state.json"
start_daemon
start=$SECONDS
for _ in $(seq $((cooldown + 45))); do
  [[ ! -e "$gecko_policy" ]] && cmp -s "$chromium_policy" "$work/chromium-policy-seed.plist" && break
  sleep 1
done
[[ ! -e "$gecko_policy" ]] || fail "the Gecko file, which wasn't there before, is still there $((SECONDS - start)) s after Protection went"
cmp -s "$chromium_policy" "$work/chromium-policy-seed.plist" || fail "the Chromium file is not the seeded one again"
[[ "$(stat -f %Sf "$chromium_policy")" != *uchg* ]] || fail "the restored Chromium file is still uchg"
(( SECONDS - start >= cooldown - 1 )) || fail "the policies were restored after $((SECONDS - start)) s, before the cooldown"
echo "   restored after $((SECONDS - start)) s"
stop

echo "resolver-live: ok"
