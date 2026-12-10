#!/usr/bin/env bash
# Root live check of the daemon's update restart. Run it in a test VM only: the daemon installs dnscrypt-proxy,
# loads a pf anchor, takes a pf enable reference, points every network service's DNS at 127.0.0.1 and writes the
# browser policies; then its executable is replaced under it, as an update does, and blocking has to stay in
# force throughout.
#
# A Debug daemon runs in its root test mode (`--system`: the real resolver, pf and DNS settings, under the test
# names pl.mateusz.corncontrol.dnscrypt-proxy.test and corn_controld_test, the test preference domains, store in
# a temporary directory) from a copy of its executable, with `--watch-binary` (exit when the executable on disk
# is replaced, as production does; the dev launcher's launchd job then has KeepAlive) and a short cooldown
# (`--cooldown`). The configuration has Protection, the filter "Loosen" (on, delay lock of 1 minute) and the
# block "Live" (on, delay lock of 1 minute). It checks that:
#   1. the daemon sets everything up (resolver, anchor, pf on through one enable reference of its own, DNS pinned,
#      policies and resolver files uchg), and Live and Loosen are locked;
#   2. when the copy is replaced atomically (another copy moved over it), the old daemon says it hands over and
#      exits, launchd starts the new file under a new pid, and the new daemon serves; the binary is replaced once,
#      so the daemon exits once;
#   3. throughout, sampled about every 0.5 s from before the replacement until 20 s after the new daemon
#      answered, pf is enabled, the anchor holds its rules and the main ruleset references it, the daemon's
#      enable reference is listed, Loosen's domain gets the block answer while an allowed name resolves, every
#      network service uses 127.0.0.1 and every file that was uchg still is; one sample without all of it, or
#      more than 10 s between two good samples, fails the run (the longest interval is printed);
#   4. afterwards the token file holds the same references, pf lists no extra one, `cornctl status`,
#      `cornctl filters` and `cornctl list` match what they said before apart from times (Live and Loosen still
#      locked), no outage is recorded and the update mark is cleared from the heartbeat;
#   5. once both are unlocked and Live is off, the uninstall takes everything down after the cooldown: the
#      enable reference is released exactly once (one "released" line for it in the whole log, pf no longer
#      lists it, the token file is gone), the launchd job, the anchor reference and the DNS pin are gone and pf
#      is on or off as before.
# pf must be off before the run (the daemon takes an enable reference only for a pf that is off, and that
# reference is what the handoff has to carry over); the run refuses to start otherwise.
# Before anything changes it saves pf (rules, anchors, tables, options, on/off), the test job's launchd override
# and every network service's DNS servers, and refuses to run when it can't. Afterwards, also on failure or
# Ctrl-C, it takes down what is still up, puts back the DNS servers, removes the test policy files and compares
# pf with what it saved. A restore that doesn't match fails the run and keeps the saved state in its work
# directory.
# Needs internet access (GitHub, the filtering upstream). Takes about 6 minutes.
#
#   sudo [PRODUCTS=dir] Daemon/Tests/update-live.sh [CORN_CONTROLD] [CORNCTL]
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
cooldown=30
filter_domain=example.net    # blocked by the filter "Loosen"
managed="/Library/Managed Preferences"
gecko_policy="$managed/pl.mateusz.corncontrol.test.gecko.plist"
chromium_policy="$managed/pl.mateusz.corncontrol.test.chromium.plist"
work="$(mktemp -d /private/var/tmp/corn-control-update.XXXXXX)"
store="$work/store"
resolver="$store/resolver"
bin="$work/bin/corn-controld"
pid=""
sampler=""
dev_label=""
# Until the pre-flight checks pass nothing on the system has been touched, so only the work dir goes.
trap 'rm -rf "$work"' EXIT
# An interrupt goes through exit too, so the EXIT trap (this one, later cleanup) always runs.
trap 'exit 130' INT TERM HUP

services() { networksetup -listallnetworkservices | tail -n +2 | sed 's/^\*//'; }
dns_of() { networksetup -getdnsservers "$1" 2>/dev/null | grep -v '^(' | grep -v "There aren't any" || true; }
pf_on() { pfctl -s info 2>/dev/null | grep -q 'Status: Enabled'; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }

stop_sampler() {
  if [[ -n "$sampler" ]]; then
    touch "$work/sampler.stop"
    wait "$sampler" 2>/dev/null || true
    sampler=""
  fi
}
# The dev launcher; on SIGTERM it boots its launchd job out, which stops the daemon.
stop() { if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi; }
# The daemon's pf enable references, kept apart: the uninstall removes the store's copy when it releases
# them, and the cleanup needs them if it didn't.
keep_tokens() { if [[ -s "$resolver/pf-enable-tokens.txt" ]]; then cp "$resolver/pf-enable-tokens.txt" "$work/pf-enable-tokens.txt"; fi; }
cleanup() {
  set +e
  stop_sampler
  stop
  # A launcher that died leaves its KeepAlive job behind.
  [[ -n "$dev_label" ]] && launchctl bootout "system/$dev_label" 2>/dev/null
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
# The pid launchd lists for the dev daemon's job, empty while it has none.
daemon_pid() { launchctl print "system/$dev_label" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }'; }
# The tokens of the daemon's pf enable references, sorted, one per line.
held_tokens() { if [[ -f "$resolver/pf-enable-tokens.txt" ]]; then awk 'NF { print $1 }' "$resolver/pf-enable-tokens.txt" | sort; fi; }
# Whether pf lists an enable reference with this token (`pfctl -s References`: the token is the
# fourth field from the end).
pf_lists() { pfctl -s References 2>/dev/null | awk -v t="$1" 'NF >= 4 && $(NF - 3) == t { found = 1 } END { exit !found }'; }
pf_reference_count() { pfctl -s References 2>/dev/null | awk 'NF >= 4 && $(NF - 3) ~ /^[0-9]+$/' | wc -l | tr -d ' '; }
log_count() { grep -cF -- "$1" "$work/daemon.out" || true; }
# `cornctl` output without times: the "at …:" of the status header and anything that looks like a clock time
# or a list's refresh date.
untimed() {
  sed -E '1s/^at .*: ([0-9]+ of [0-9]+ blocks? active)$/\1/; s/refreshed .*/refreshed <time>/; s/[0-9]{1,2}:[0-9]{2}(:[0-9]{2})?( ?[AaPp]\.? ?[Mm]\.?)?/<time>/g'
}

# Everything the daemon sets up is up: the resolver answers and blocks Loosen's domain, the anchor holds
# its rules and is referenced, DNS is pinned, the policies are written and uchg.
everything_up() {
  local svc f
  ctl status | grep -q "resolver: running" || fail "$1: the resolver is not running: $(ctl status | grep resolver)"
  launchctl print "system/$label" >/dev/null 2>&1 || fail "$1: the launchd job $label is not loaded"
  is_blocked "$filter_domain" || fail "$1: $filter_domain (filter Loosen) does not get the block answer"
  pf_on || fail "$1: pf is not enabled"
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

# What is missing of the blocking right now, "; "-separated; nothing when all of it is in force. The sampler's
# check: it never exits, it reports.
missing_now() {
  local out="" svc f token
  pf_on || out+="pf off; "
  pfctl -a "$anchor" -s rules 2>/dev/null | grep -q dns_ok || out+="anchor without rules; "
  pfctl -s rules 2>/dev/null | grep -qF "anchor \"$anchor\"" || out+="anchor not referenced; "
  while IFS= read -r token; do
    [[ -n "$token" ]] || continue
    pf_lists "$token" || out+="enable reference $token not listed; "
  done <"$work/tokens-before.txt"
  is_blocked "$filter_domain" || out+="$filter_domain not blocked or resolver not answering; "
  while IFS=$'\t' read -r svc _; do
    [[ -n "$svc" ]] || continue
    [[ "$(dns_of "$svc")" == 127.0.0.1 ]] || out+="$svc not on 127.0.0.1; "
  done <"$dns_saved"
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    [[ "$(stat -f %Sf "$f" 2>/dev/null)" == *uchg* ]] || out+="$f not uchg; "
  done <"$work/uchg-before.txt"
  printf '%s' "${out%; }"
}
# Samples the blocking about every 0.5 s (each sample takes as long as its checks) until the stop file
# appears: one line per sample, "<ms> ok" or "<ms> bad <what is missing>".
sample() {
  set +e
  local missing
  while [[ ! -e "$work/sampler.stop" ]]; do
    missing="$(missing_now)"
    if [[ -z "$missing" ]]; then echo "$(now_ms) ok"; else echo "$(now_ms) bad $missing"; fi
    sleep 0.5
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
pf_on && fail "pf is on before the test; the daemon takes an enable reference only for a pf that is off, and the test checks that reference across the update (run it where pf is off)"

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

cat >"$work/config.json" <<'EOF'
{
  "version": 1,
  "blocks": [
    {
      "id": "5E5E0000-0000-4000-8000-0000000000B1", "name": "Live", "enabled": true, "mode": "continuous",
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

# The daemon runs from a copy, which the update replaces; the launcher's job points at the copy.
mkdir -p "$store" "$work/bin"
cp "$daemon" "$bin"
"$bin" --dev "$store" --system --cooldown "$cooldown" --no-backstop --watch-binary >>"$work/daemon.out" 2>&1 &
pid=$!
for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
ctl status >/dev/null || fail "daemon did not answer"
plist="$(find "$store" -maxdepth 1 -name 'pl.mateusz.corncontrol.daemon.dev.*.plist' | head -1)"
[[ -n "$plist" ]] || fail "the dev launcher wrote no launchd plist in $store"
dev_label="$(basename "$plist" .plist)"
[[ "$(plutil -extract KeepAlive raw -o - "$plist" 2>/dev/null)" == true ]] || fail "the daemon's launchd job $dev_label has no KeepAlive"
ctl import --from "$work/config.json"
ctl filters | grep -q "Loosen" || fail "the filter Loosen was not imported: $(ctl filters)"

echo "1. the daemon sets everything up and Live and Loosen are locked"
for _ in $(seq 120); do ctl status | grep -q "resolver: running" && break; sleep 1; done
ctl status | grep -q "resolver: running" || fail "the resolver is not running after 2 minutes: $(ctl status | grep resolver)"
for _ in $(seq 40); do [[ -f "$gecko_policy" ]] && is_blocked "$filter_domain" && break; sleep 1; done
everything_up "set up"
keep_tokens
held_tokens >"$work/tokens-before.txt"
[[ -s "$work/tokens-before.txt" ]] || fail "the daemon holds no pf enable reference although pf was off before"
[[ "$(log_count "enabled pf")" == 1 ]] || fail "the daemon enabled pf $(log_count "enabled pf") times, expected once"
while IFS= read -r token; do pf_lists "$token" || fail "pf doesn't list the daemon's enable reference $token"; done <"$work/tokens-before.txt"
references_before="$(pf_reference_count)"
{ printf '%s\n' "$gecko_policy" "$chromium_policy"; find "$store" -flags +uchg -type f; } >"$work/uchg-before.txt"
grep -q "^$store/" "$work/uchg-before.txt" || fail "no file in the store is uchg"
status_before="$(ctl status)"
while IFS= read -r line; do echo "   $line"; done <<<"$status_before"
grep -q "Live: blocking · locked" <<<"$status_before" || fail "Live is not blocking and locked: $status_before"
filters_before="$(ctl filters)"
grep -q "^Loosen: on · locked" <<<"$filters_before" || fail "Loosen is not on and locked: $filters_before"
list_before="$(ctl list)"
outages="$(grep -c "the daemon was not running from " <<<"$status_before" || true)"
old="$(daemon_pid)"
[[ -n "$old" ]] || fail "launchd lists no pid for $dev_label"
served="$(log_count "corn-controld serving")"
echo "   pid $old, pf enable reference(s) $(tr '\n' ' ' <"$work/tokens-before.txt")"

echo "2. the executable is replaced under the running daemon; it hands over and launchd starts the new one"
sample >"$work/samples.txt" &
sampler=$!
sleep 5
cp "$daemon" "$bin.new"
mv -f "$bin.new" "$bin"
swapped=$SECONDS
echo "   replaced $bin; waiting for the daemon to notice (a file event, or the 15 s poll)…"
gone=""
new=""
for _ in $(seq 450); do
  now="$(daemon_pid)"
  [[ -z "$gone" && "$now" != "$old" ]] && gone=$SECONDS
  if [[ -n "$now" && "$now" != "$old" ]]; then new="$now"; break; fi
  sleep 0.2
done
[[ -n "$gone" ]] || fail "the daemon (pid $old) did not exit $((SECONDS - swapped)) s after its executable was replaced"
[[ -n "$new" ]] || fail "launchd did not start the new executable $((SECONDS - gone)) s after the old daemon exited"
for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
ctl status >/dev/null || fail "the new daemon (pid $new) does not answer"
answered=$SECONDS
for _ in $(seq 40); do [[ "$(log_count "corn-controld serving")" -ge $((served + 1)) ]] && break; sleep 0.5; done
[[ "$(log_count "a new corn-controld is on disk: exiting")" == 1 ]] \
  || fail "the old daemon didn't say once that it hands over: $(log_count "a new corn-controld is on disk: exiting") times"
[[ "$(log_count "corn-controld serving")" == $((served + 1)) ]] \
  || fail "expected one start after the replacement, the log has $(( $(log_count "corn-controld serving") - served ))"
echo "   pid $old exited $((gone - swapped)) s after the replacement; pid $new answered $((answered - swapped)) s after it"
# The new daemon's first guard passes run in the sampled window too.
for _ in $(seq 60); do ctl status | grep -q "resolver: running" && break; sleep 1; done
ctl status | grep -q "resolver: running" || fail "the new daemon's resolver is not running: $(ctl status | grep resolver)"
left=$(( 20 - (SECONDS - answered) ))
if (( left > 0 )); then sleep "$left"; fi
stop_sampler

echo "3. blocking stayed in force throughout"
samples="$(wc -l <"$work/samples.txt" | tr -d ' ')"
(( samples >= 20 )) || fail "only $samples samples were taken: $(cat "$work/samples.txt")"
bad="$(grep -c ' bad ' "$work/samples.txt" || true)"
read -r first_ok longest <<<"$(awk '$2 == "ok" { if (last) { d = $1 - last; if (d > max) max = d } else first = $1; last = $1 } END { print first + 0, max + 0 }' "$work/samples.txt")"
(( first_ok > 0 )) || fail "no sample saw everything in force: $(head -5 "$work/samples.txt")"
(( bad == 0 )) || fail "$bad of $samples samples saw a gap in blocking: $(grep ' bad ' "$work/samples.txt" | head -5)"
(( longest <= 10000 )) || fail "$longest ms passed between two good samples (a sample hung), more than 10 s"
echo "   $samples samples over $(( SECONDS - swapped + 5 )) s, none missing anything; longest interval between good samples: $longest ms"

echo "4. the new daemon took over the same state"
everything_up "after the update"
held_tokens >"$work/tokens-after.txt"
cmp -s "$work/tokens-before.txt" "$work/tokens-after.txt" \
  || fail "the pf enable references changed across the update: $(tr '\n' ' ' <"$work/tokens-before.txt") -> $(tr '\n' ' ' <"$work/tokens-after.txt")"
[[ "$(pf_reference_count)" == "$references_before" ]] \
  || fail "pf lists $(pf_reference_count) enable references, $references_before before the update"
[[ "$(log_count "enabled pf")" == 1 ]] || fail "pf was enabled again across the update ($(log_count "enabled pf") times in all)"
status_after="$(ctl status)"
[[ "$(untimed <<<"$status_after")" == "$(untimed <<<"$status_before")" ]] \
  || fail "cornctl status changed across the update: $(diff <(untimed <<<"$status_before") <(untimed <<<"$status_after"))"
[[ "$(grep -c "the daemon was not running from " <<<"$status_after" || true)" == "$outages" ]] || fail "the update restart was recorded as an outage"
[[ "$(untimed < <(ctl filters))" == "$(untimed <<<"$filters_before")" ]] \
  || fail "cornctl filters changed across the update: $(diff <(untimed <<<"$filters_before") <(ctl filters | untimed))"
[[ "$(ctl list)" == "$list_before" ]] || fail "the configuration changed across the update: $(diff <(echo "$list_before") <(ctl list))"
grep -q '"updateExit"' "$store/heartbeat.json" && fail "the new daemon kept the update mark"
echo "   same references, status, filters and blocks; Live and Loosen still locked; no outage"

echo "5. the uninstall takes everything down and releases the reference once"
ctl unlock Live
ctl filters unlock Loosen
start=$SECONDS
off=0
# Both delays are 1 minute, ended by the next minute tick.
for _ in $(seq 75); do if ctl disable Live >/dev/null 2>&1; then off=1; break; fi; sleep 2; done
(( off )) || fail "the block Live can't be switched off $((SECONDS - start)) s after its unlock"
accepted=0
for _ in $(seq 45); do if out="$(ctl uninstall 2>&1)"; then accepted=1; break; fi; sleep 2; done
(( accepted )) || fail "the uninstall is still refused $((SECONDS - start)) s after the unlocks: $out"
asked=$SECONDS
for _ in $(seq $(( cooldown + 90 ))); do ctl status | grep -q "^uninstalled at " && break; sleep 1; done
ctl status | grep -q "^uninstalled at " || fail "the uninstall did not finish $((SECONDS - asked)) s after it was asked for: $(ctl status)"
for _ in $(seq 50); do grep -q "uninstalled: the services can be unregistered" "$work/daemon.out" && break; sleep 0.1; done
while IFS= read -r token; do
  [[ "$(log_count "released pf enable reference $token")" == 1 ]] \
    || fail "the enable reference $token was released $(log_count "released pf enable reference $token") times, expected once"
  pf_lists "$token" && fail "pf still lists the enable reference $token after the uninstall"
done <"$work/tokens-before.txt"
[[ "$(log_count "released pf enable reference")" == "$(wc -l <"$work/tokens-before.txt" | tr -d ' ')" ]] \
  || fail "the daemons released $(log_count "released pf enable reference") references, they held $(wc -l <"$work/tokens-before.txt" | tr -d ' ')"
[[ ! -e "$resolver/pf-enable-tokens.txt" ]] || fail "the token file is still there after the uninstall"
[[ "$(log_count "a new corn-controld is on disk: exiting")" == 1 ]] || fail "the new daemon exited again for an unchanged binary"
launchctl print "system/$label" >/dev/null 2>&1 && fail "the launchd job $label is still loaded"
pfctl -s rules 2>/dev/null | grep -qF "anchor \"$anchor\"" && fail "the main ruleset still references $anchor"
[[ -z "$(pfctl -a "$anchor" -s rules 2>/dev/null)" ]] || fail "the anchor $anchor still holds rules"
if pf_on; then fail "pf is still on after the uninstall, it was off before"; fi
while IFS=$'\t' read -r svc _; do
  [[ -n "$svc" ]] || continue
  [[ "$(dns_of "$svc")" == *127.0.0.1* ]] && fail "$svc still uses 127.0.0.1 after the uninstall"
done <"$dns_saved"
echo "   uninstalled $((SECONDS - asked)) s after it was asked for; reference released once, pf off as before"
stop

echo "update-live: ok (longest interval between good samples $longest ms; the new daemon answered $((answered - swapped)) s after the swap)"
