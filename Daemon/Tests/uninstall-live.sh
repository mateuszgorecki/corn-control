#!/usr/bin/env bash
# Root live check of `cornctl uninstall`. Run it in a test VM only: the daemon installs dnscrypt-proxy, loads
# a pf anchor, points every network service's DNS at 127.0.0.1 and writes the browser policies, then the
# uninstall takes all of that down; the test puts back whatever is left.
#
# A Debug daemon runs in its root test mode (`--system`: the real resolver, pf and DNS settings, under the
# test names pl.mateusz.corncontrol.dnscrypt-proxy.test and corn_controld_test, the test preference
# domains, store in a temporary directory) with a short cooldown (`--cooldown`, which only Debug builds
# accept). The configuration has Protection, the filter "Loosen" (on, delay lock of 1 minute) and the
# block "Live" (off at first, delay lock of 1 minute). It checks that:
#   1. the daemon starts the resolver, loads its anchor, pins DNS and writes the browser policies (uchg);
#   2. the uninstall is refused under the locked filter alone, then (with Live switched on) under the
#      locked active block alone once the filter is unlocked, each time naming it and saying why;
#   3. with Live unlocked and switched off, the uninstall is accepted while Protection and Loosen are on:
#      `cornctl status` says when Protection goes away, and until then the resolver, pf, DNS and the
#      policies stay up and Loosen's domain stays blocked; `cornctl uninstall --cancel` stops it, and
#      nothing goes down after the cooldown would have ended;
#   4. asked again, the uninstall survives a daemon restart during the wait (the same wait start in the
#      saved cooldown, still waiting, still blocking) and finishes no sooner than the cooldown;
#   5. then the launchd job is gone and nothing listens on port 53, the anchor is empty and unreferenced, pf
#      is on or off as before, no network service uses 127.0.0.1, the Chromium policy file seeded before
#      the start is back byte for byte without uchg and the Gecko file, which wasn't there, is removed,
#      nothing in the store is uchg, and the store holds only the tombstone (`state.json`) and
#      `clock.json` (plus `heartbeat.json`, which the running daemon keeps writing, and the dev launcher's
#      own `daemon.log` and plist);
#   6. the tombstone survives a restart: still uninstalled, no blocks, nothing set up again.
# Loosen's unlock lasts 15 minutes; the steps after it take about 5, so it never closes during a wait.
# Before anything changes it saves pf (rules, anchors, tables, options, on/off), the test job's launchd
# override and every network service's DNS servers, and refuses to run when it can't. Afterwards, also on
# failure or Ctrl-C, it takes down what is still up, puts back the DNS servers, removes the test policy
# files and compares pf with what it saved. A restore that doesn't match fails the run and keeps the saved
# state in its work directory.
# Needs internet access (GitHub, the filtering upstream). Takes about 8 minutes.
#
#   sudo [PRODUCTS=dir] Daemon/Tests/uninstall-live.sh [CORN_CONTROLD] [CORNCTL]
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
cooldown=45
filter_domain=example.net    # blocked by the filter "Loosen"
managed="/Library/Managed Preferences"
gecko_policy="$managed/pl.mateusz.corncontrol.test.gecko.plist"
chromium_policy="$managed/pl.mateusz.corncontrol.test.chromium.plist"
work="$(mktemp -d /private/var/tmp/corn-control-uninstall.XXXXXX)"
store="$work/store"
resolver="$store/resolver"
pid=""
# Until the pre-flight checks pass nothing on the system has been touched, so only the work dir goes.
trap 'rm -rf "$work"' EXIT
# An interrupt goes through exit too, so the EXIT trap (this one, later cleanup) always runs.
trap 'exit 130' INT TERM HUP

services() { networksetup -listallnetworkservices | tail -n +2 | sed 's/^\*//'; }
dns_of() { networksetup -getdnsservers "$1" 2>/dev/null | grep -v '^(' | grep -v "There aren't any" || true; }
pf_on() { pfctl -s info 2>/dev/null | grep -q 'Status: Enabled'; }

stop() { if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi; }
# The daemon's pf enable references, kept apart: the uninstall removes the store's copy when it releases
# them, and the cleanup needs them if it didn't.
keep_tokens() { if [[ -s "$resolver/pf-enable-tokens.txt" ]]; then cp "$resolver/pf-enable-tokens.txt" "$work/pf-enable-tokens.txt"; fi; }
cleanup() {
  set +e
  stop
  launchctl bootout "system/$label" 2>/dev/null
  local restored=1 tokens="$work/no-tokens"
  # The store's references when the uninstall didn't get to them; the kept copy only when pf is still on
  # though it was off before (releasing a reference that is gone would fail the restore).
  if [[ -f "$resolver/pf-enable-tokens.txt" ]]; then
    tokens="$resolver/pf-enable-tokens.txt"
  elif [[ -f "$work/pf-enable-tokens.txt" && "$(cat "$pf_saved/pf-enabled.txt")" == 0 ]] && pf_on; then
    tokens="$work/pf-enable-tokens.txt"
  fi
  pf_restore "$pf_saved" "$anchor" "$tokens" || restored=0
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
  echo "--- daemon log" >&2; tail -n 80 "$work/daemon.out" >&2 || true
  echo "--- dnscrypt-proxy log" >&2; tail -n 20 "$resolver/dnscrypt-proxy.log" >&2 || true
  exit 1
}
ctl() { "$cornctl" --dev "$store" "$@"; }
dq() { dig +short +time=2 +tries=1 "@$1" "$2" A 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' || true; }
resolves() { [[ -n "$(dq 127.0.0.1 "$1")" ]]; }
# NAME gets dnscrypt-proxy's block answer at 127.0.0.1 (NOERROR with the "locally blocked" HINFO), while
# an unrelated allowed name resolves at the same time, so a dead resolver doesn't pass for a block.
is_blocked() {
  local out
  out="$(dig +time=2 +tries=1 @127.0.0.1 "$1" A 2>/dev/null)" || return 1
  grep -q 'status: NOERROR' <<<"$out" && grep -q 'locally blocked' <<<"$out" && resolves apple.com
}
# The refusal of `cornctl uninstall`; fails the test when the uninstall was accepted instead.
refusal() {
  local out
  if out="$(ctl uninstall 2>&1)"; then fail "the uninstall was accepted: $out"; fi
  echo "$out"
}
# The start times of the waits in the saved cooldown (the dictionary is encoded as [id, value, …]).
waits() { jq -c '[.pending[]? | objects | .since] | sort' "$store/resolver-cooldown.json" 2>/dev/null || echo none; }

# Everything the daemon sets up is up: the resolver answers and blocks Loosen's domain, the anchor holds
# its rules and is referenced, DNS is pinned, the policies are written and uchg.
everything_up() {
  local svc f
  ctl status | grep -q "resolver: running" || fail "$1: the resolver is not running: $(ctl status | grep resolver)"
  launchctl print "system/$label" >/dev/null 2>&1 || fail "$1: the launchd job $label is not loaded"
  is_blocked "$filter_domain" || fail "$1: $filter_domain (filter Loosen) does not get the block answer"
  pfctl -a "$anchor" -s rules 2>/dev/null | grep -q dns_ok || fail "$1: the anchor $anchor holds no DNS rules"
  pfctl -s rules 2>/dev/null | grep -qF "anchor \"$anchor\"" || fail "$1: the main ruleset doesn't reference $anchor"
  while IFS= read -r svc; do
    [[ -n "$svc" ]] || continue
    [[ "$(dns_of "$svc")" == 127.0.0.1 ]] || fail "$1: $svc does not use 127.0.0.1"
  done < <(services)
  for f in "$gecko_policy" "$chromium_policy"; do
    [[ -f "$f" ]] || fail "$1: $f is not there"
    [[ "$(stat -f %Sf "$f")" == *uchg* ]] || fail "$1: $f is not uchg"
  done
}

# The same signs of corn-control-macos.sh's resolver the daemon checks (ScriptInstall).
script_label=local.corn-control.dnscrypt-proxy
launchctl print "system/$script_label" >/dev/null 2>&1 \
  && fail "corn-control-macos.sh's resolver is installed ($script_label is loaded); run this on a machine without it"
for f in /Library/LaunchDaemons/local.corn-control.dnscrypt-proxy.plist /usr/local/corn-control/bin/dnscrypt-proxy \
  /usr/local/corn-control/etc/dnscrypt-proxy.toml; do
  [[ -e "$f" ]] && fail "corn-control-macos.sh's resolver is installed ($f); run this on a machine without it"
done
launchctl print "system/$label" >/dev/null 2>&1 && fail "$label is loaded; run this on a machine without it"
for f in "$gecko_policy" "$chromium_policy"; do
  [[ -e "$f" ]] && fail "$f exists before the test; remove it (chflags nouchg, rm) or run this on a clean machine"
done
managed_existed=0
[[ -d "$managed" ]] && managed_existed=1
if lsof -nP -iUDP:53 2>/dev/null | awk 'NR>1 && $9 ~ /:53$/' | grep -q .; then fail "something already listens on port 53"; fi

# From here on the system changes; cleanup puts back each network service's DNS servers, pf's filter
# rules, whether pf was on, and the test job's launchd override. Nothing starts unless all of it was saved.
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

# A Chromium policy file with a foreign key, as an admin might have left it, kept to compare after the
# uninstall.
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
      "continuousBreak": { "none": {} }, "lock": { "delay": { "minutes": 1 } }
    }
  ],
  "filters": [
    {
      "id": "5E5E0000-0000-4000-8000-0000000000F1", "name": "Protection",
      "extraDomains": ["use-application-dns.net"],
      "resolver": { "upstream": "cleanbrowsing-adult", "bootstrap": ["185.228.168.10", "185.228.169.11"], "safeSearch": true }
    },
    {
      "id": "5E5E0000-0000-4000-8000-0000000000F2", "name": "Loosen", "extraDomains": ["example.net"],
      "lock": { "delay": { "minutes": 1 } }
    }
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
ctl filters | grep -q "Loosen" || fail "the filter Loosen was not imported: $(ctl filters)"

echo "1. the daemon sets everything up"
for _ in $(seq 120); do ctl status | grep -q "resolver: running" && break; sleep 1; done
ctl status | grep -q "resolver: running" || fail "the resolver is not running after 2 minutes: $(ctl status | grep resolver)"
for _ in $(seq 40); do [[ -f "$gecko_policy" ]] && is_blocked "$filter_domain" && break; sleep 1; done
everything_up "set up"
keep_tokens

echo "2. the uninstall is refused under a locked filter, then under a locked active block"
out="$(refusal)"
grep -q "the Loosen filter is on and locked; uninstall after unlocking it" <<<"$out" \
  || fail "the refusal doesn't name the locked filter Loosen with the reason: $out"
grep -q "Live" <<<"$out" && fail "the refusal names the block Live, which is off: $out"
ctl status | grep -q "uninstalling is not possible now: the Loosen filter is on and locked" \
  || fail "cornctl status doesn't say why: $(ctl status)"
echo "   refused: $out"
ctl enable Live
grep -q "Live is active and locked" <<<"$(refusal)" || fail "the refusal doesn't name the active locked block Live"
ctl filters unlock Loosen
start=$SECONDS
# Waits for the filter's delay (1 minute, ended by the next minute tick).
for _ in $(seq 75); do grep -q Loosen <<<"$(refusal)" || break; sleep 2; done
out="$(refusal)"
grep -q Loosen <<<"$out" && fail "the filter Loosen is still locked $((SECONDS - start)) s after its unlock"
grep -q "Live is active and locked; uninstall once it ends or after unlocking" <<<"$out" \
  || fail "the refusal doesn't name the locked block Live with the reason: $out"
echo "   refused: $out"

echo "3. accepted with Protection on: it waits for the cooldown ($cooldown s) and can be cancelled"
ctl unlock Live
start=$SECONDS
off=0
for _ in $(seq 75); do if ctl disable Live >/dev/null 2>&1; then off=1; break; fi; sleep 2; done
(( off )) || fail "the block Live can't be switched off $((SECONDS - start)) s after its unlock"
keep_tokens
out="$(ctl uninstall 2>&1)" || fail "the uninstall was refused with nothing locked: $out"
asked=$SECONDS
echo "$out" | sed 's/^/   /'
grep -q "uninstalling: Protection goes away at" <<<"$out" || fail "cornctl uninstall doesn't say when Protection goes away: $out"
sleep 5
ctl status | grep -q "uninstalling: Protection goes away at" || fail "cornctl status doesn't show the waiting uninstall: $(ctl status)"
everything_up "while the uninstall waits"
out="$(ctl uninstall --cancel 2>&1)" || fail "cornctl uninstall --cancel failed: $out"
grep -q "uninstalling cancelled" <<<"$out" || fail "the cancel doesn't say it stopped the uninstall: $out"
ctl status | grep -q "uninstall" && fail "cornctl status still shows an uninstall after the cancel: $(ctl status)"
left=$(( cooldown + 15 - (SECONDS - asked) ))
if (( left > 0 )); then sleep "$left"; fi
ctl status | grep -q "uninstall" && fail "an uninstall shows up again after the cancel: $(ctl status)"
everything_up "$((SECONDS - asked)) s after the cancelled uninstall was asked for"
ctl filters | grep -q "Loosen" || fail "the cancel lost the filter Loosen: $(ctl filters)"
echo "   cancelled; everything still up $((SECONDS - asked)) s after it was asked for"

echo "4. asked again, the uninstall survives a daemon restart during the wait"
keep_tokens
out="$(ctl uninstall 2>&1)" || fail "the uninstall was refused the second time: $out"
asked=$SECONDS
grep -q "uninstalling: Protection goes away at" <<<"$out" || fail "cornctl uninstall doesn't say when Protection goes away: $out"
sleep 3
before="$(waits)"
[[ "$before" != none && "$before" != "[]" ]] || fail "the saved cooldown holds no wait: $before"
stop
sleep 3
start_daemon
ctl status | grep -q "uninstalling: Protection goes away at" || fail "the uninstall did not survive the restart: $(ctl status)"
[[ "$(waits)" == "$before" ]] || fail "the restart changed when the waits started: $before -> $(waits)"
for _ in $(seq 30); do ctl status | grep -q "resolver: running" && break; sleep 1; done
everything_up "after the restart during the wait"
echo "   still waiting after the restart (waits started at $before)"
for _ in $(seq $(( cooldown + 90 ))); do ctl status | grep -q "^uninstalled at " && break; sleep 1; done
ctl status | grep -q "^uninstalled at " || fail "the uninstall did not finish $((SECONDS - asked)) s after it was asked for: $(ctl status)"
took=$((SECONDS - asked))
(( took >= cooldown - 1 )) || fail "the uninstall finished after $took s, before the cooldown"
# The status flips a moment before the daemon writes its last line, so wait for it.
for _ in $(seq 50); do grep -q "uninstalled: the services can be unregistered" "$work/daemon.out" && break; sleep 0.1; done
grep -q "uninstalled: the services can be unregistered" "$work/daemon.out" || fail "the daemon didn't log the end of the uninstall"
echo "   uninstalled after $took s"

# What an uninstalled machine looks like; $1 says when.
everything_down() {
  local svc servers was name extra
  launchctl print "system/$label" >/dev/null 2>&1 && fail "$1: the launchd job $label is still loaded"
  if lsof -nP -iUDP:53 2>/dev/null | awk 'NR>1 && $9 ~ /:53$/' | grep -q .; then fail "$1: something still listens on port 53"; fi
  [[ -z "$(pfctl -a "$anchor" -s rules 2>/dev/null)" ]] || fail "$1: the anchor $anchor still holds rules"
  pfctl -s rules 2>/dev/null | grep -qF "anchor \"$anchor\"" && fail "$1: the main ruleset still references $anchor"
  if pf_on; then was=1; else was=0; fi
  [[ "$was" == "$(cat "$pf_saved/pf-enabled.txt")" ]] || fail "$1: pf is $was (1 = on), before the test it was $(cat "$pf_saved/pf-enabled.txt")"
  while IFS=$'\t' read -r svc servers; do
    [[ -n "$svc" ]] || continue
    [[ "$(dns_of "$svc")" == *127.0.0.1* ]] && fail "$1: $svc still uses 127.0.0.1"
    if [[ -z "${servers// /}" && -n "$(dns_of "$svc")" ]]; then fail "$1: $svc had automatic DNS before, now $(dns_of "$svc" | tr '\n' ' ')"; fi
  done <"$dns_saved"
  [[ ! -e "$gecko_policy" ]] || fail "$1: the Gecko file, which wasn't there before, is still there"
  cmp -s "$chromium_policy" "$work/chromium-policy-seed.plist" || fail "$1: the Chromium file is not the seeded one again"
  [[ "$(stat -f %Sf "$chromium_policy")" != *uchg* ]] || fail "$1: the restored Chromium file is still uchg"
  [[ -z "$(find "$store" -flags +uchg 2>/dev/null)" ]] || fail "$1: uchg files in the store: $(find "$store" -flags +uchg)"
  extra=""
  while IFS= read -r name; do
    case "$name" in
      state.json | clock.json | heartbeat.json | daemon.log) ;;
      *.plist) grep -q -- "--dev-serve" "$store/$name" || extra+=" $name" ;;
      *) extra+=" $name" ;;
    esac
  done < <(ls -A "$store")
  [[ -z "$extra" ]] || fail "$1: the store holds more than the tombstone and clock.json:$extra"
  [[ -f "$store/clock.json" ]] || fail "$1: clock.json is gone"
  jq -e '.uninstall.done != null and (.configuration.blocks | length) == 0 and (.configuration.filters | length) == 0' \
    "$store/state.json" >/dev/null || fail "$1: state.json is not the tombstone: $(cat "$store/state.json")"
}

echo "5. everything is down and the store holds only the tombstone"
everything_down "after the uninstall"
echo "   no job, no anchor, DNS unpinned, policies restored, no uchg; store: $(ls -A "$store" | tr '\n' ' ')"

echo "6. the tombstone survives a restart"
stop
start_daemon
ctl status | grep -q "^uninstalled at " || fail "the tombstone did not survive a restart: $(ctl status)"
ctl list | grep -q "^no blocks$" || fail "an uninstalled daemon has blocks: $(ctl list)"
# Long enough for a guard pass and the start's takedown, which must set nothing up.
sleep 10
everything_down "10 s after a restart from the tombstone"
stop

echo "uninstall-live: ok (finished $took s after it was asked for, cooldown $cooldown s)"
