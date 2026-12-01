#!/usr/bin/env bash
# Root live check of `cornctl migrate`. Run it in a test VM only: it installs corn-control-macos.sh for real
# (unlocked), migrates from it to a Debug daemon in its root test mode, then removes everything.
#
# The daemon runs with `--system` (the real resolver, pf and DNS settings under the test names
# pl.mateusz.corncontrol.dnscrypt-proxy.test and corn_controld_test, store in a temporary directory, the test
# preference domains). The script is the real one, at its real paths. It checks that:
#   1. the script installs and blocks a domain from its adult list;
#   2. `cornctl migrate` is refused while the script is locked (`corn-control-lock`), with the reason;
#   3. once unlocked, the migration goes through: a probe asks 127.0.0.1 for apple.com every 0.5 s and sees
#      at most one gap, no longer than MAX_GAP seconds (default 20; the measured gap is printed), and the
#      adult domain never resolves;
#   4. afterwards `cornctl status` says `resolver: running`, the script's jobs, files, links and pf anchor
#      are gone, DNS still goes through 127.0.0.1 and the adult domain is still blocked;
#   5. the Chrome policy file seeded before the script is back byte for byte (from the script's own
#      `.orig`), the script's other policy files are gone and the test domains are written (the test mode
#      writes only those; that the production daemon keeps the seeded file as its original is a unit test);
#   6. the user's extra domain and allowed name are in the Adult filter, and the script's blocked page is
#      the block "From the script".
# Afterwards it removes the test daemon's resolver, both pf anchors, the script (if anything is left) and
# the seeded file, puts back every network service's DNS servers, the saved filter rules and pf on/off.
# The script reloads /etc/pf.conf when it installs, so only the filter rules and pf on/off are compared
# with before; NAT, tables and options differences are printed as notes.
# Needs internet access (GitHub, the lists, the filtering upstream). Takes about 5 minutes.
#
#   sudo [PRODUCTS=dir] [MAX_GAP=seconds] Daemon/Tests/migration-live.sh [CORN_CONTROLD] [CORNCTL]
#
# Defaults: the xcodebuild Debug product in .build/xcode and `swift build` of cornctl.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "FAIL: run with sudo (this test installs corn-control-macos.sh and changes pf and DNS)" >&2; exit 1; }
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
max_gap="${MAX_GAP:-20}"

label=pl.mateusz.corncontrol.dnscrypt-proxy.test
anchor=corn_controld_test
prefix=/usr/local/corn-control
script_labels=(local.corn-control.dnscrypt-proxy local.corn-control.guard local.corn-control.update)
managed="/Library/Managed Preferences"
production_domains=(org.mozilla.firefox app.zen-browser.zen com.google.Chrome org.chromium.Chromium com.brave.Browser com.microsoft.Edge)
test_domains=(pl.mateusz.corncontrol.test.gecko pl.mateusz.corncontrol.test.chromium)
chrome_policy="$managed/com.google.Chrome.plist"
extra_domain=corn-control-extra.example.com
allowed_domain=corn-control-allowed.example.com
work="$(mktemp -d /private/var/tmp/corn-control-migration.XXXXXX)"
store="$work/store"
pid=""
probe_pid=""
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM HUP

services() { networksetup -listallnetworkservices | tail -n +2 | sed 's/^\*//'; }
dns_of() { networksetup -getdnsservers "$1" 2>/dev/null | grep -v '^(' | grep -v "There aren't any" || true; }
dq() { dig +short +time=1 +tries=1 "@$1" "$2" A 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' || true; }
resolves() { [[ -n "$(dq 127.0.0.1 "$1")" ]]; }
now() { perl -MTime::HiRes=time -e 'printf "%.2f\n", time'; }
ctl() { "$cornctl" --dev "$store" "$@"; }
stop() { if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi; }
stop_probe() { if [[ -n "$probe_pid" ]]; then kill -TERM "$probe_pid" 2>/dev/null || true; wait "$probe_pid" 2>/dev/null || true; probe_pid=""; fi; }

# Takes the script off the machine the way the README's "Remove everything" does (nothing when it's gone).
remove_script() {
  local l cmd dom
  for l in "${script_labels[@]}"; do
    launchctl bootout "system/$l" 2>/dev/null
    chflags nouchg "/Library/LaunchDaemons/$l.plist" 2>/dev/null
    rm -f "/Library/LaunchDaemons/$l.plist"
  done
  pfctl -q -a corn_control -F rules 2>/dev/null
  pfctl -q -a corn_control -F Tables 2>/dev/null
  for dom in "${production_domains[@]}"; do
    chflags nouchg "$managed/$dom.plist" 2>/dev/null
    rm -f "$managed/$dom.plist"
  done
  [[ -d "$prefix" ]] && chflags -R nouchg "$prefix"
  rm -rf "$prefix"
  for cmd in corn-control-lock corn-control-unlock corn-control-update-blocklist; do
    [[ -L "/usr/local/bin/$cmd" ]] && rm -f "/usr/local/bin/$cmd"
  done
}

cleanup() {
  set +e
  stop_probe
  stop
  launchctl bootout "system/$label" 2>/dev/null
  remove_script
  local restored=1 part dom
  pfctl -q -a "$anchor" -F rules 2>/dev/null
  pfctl -q -a "$anchor" -F Tables 2>/dev/null
  pfctl -q -m -R -f "$pf_saved/pf-rules.conf" 2>/dev/null || { echo "RESTORE FAILED: loading the saved filter rules" >&2; restored=0; }
  if [[ -f "$store/resolver/pf-enable-tokens.txt" ]]; then
    while read -r token _; do [[ -n "$token" ]] && pfctl -X "$token" >/dev/null 2>&1; done <"$store/resolver/pf-enable-tokens.txt"
  fi
  # The script's pfctl -E reference was never saved, so a pf that was off goes off by force.
  [[ "$(cat "$pf_saved/pf-enabled.txt")" == 0 ]] && pfctl -d >/dev/null 2>&1
  launchd_restore "$label" "$label_was" || restored=0
  while IFS=$'\t' read -r svc servers; do
    [[ -n "$svc" ]] || continue
    # shellcheck disable=SC2086 # one argument per saved server
    if [[ -n "${servers// /}" ]]; then networksetup -setdnsservers "$svc" $servers; else networksetup -setdnsservers "$svc" Empty; fi
  done <"$dns_saved"
  dscacheutil -flushcache; killall -HUP mDNSResponder 2>/dev/null
  for dom in "${test_domains[@]}"; do
    chflags nouchg "$managed/$dom.plist" 2>/dev/null
    rm -f "$managed/$dom.plist"
  done
  (( managed_existed )) || rmdir "$managed" 2>/dev/null
  killall cfprefsd 2>/dev/null
  mkdir -p "$pf_saved/after"
  if pf_snapshot "$pf_saved/after"; then
    for part in rules enabled; do
      cmp -s "$pf_saved/pf-$part.txt" "$pf_saved/after/pf-$part.txt" \
        || { echo "RESTORE FAILED: pf's $part differ from before the test" >&2; restored=0; }
    done
    for part in nat dummynet tables anchors options; do
      cmp -s "$pf_saved/pf-$part.txt" "$pf_saved/after/pf-$part.txt" \
        || echo "note: pf's $part differ from before the test (the script reloads /etc/pf.conf; emptied anchors stay listed)"
    done
  else
    echo "RESTORE FAILED: pf can't be read after the test" >&2
    restored=0
  fi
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
  echo "--- daemon log" >&2; tail -n 60 "$work/daemon.out" >&2 || true
  echo "--- dnscrypt-proxy log" >&2; tail -n 20 "$store/resolver/dnscrypt-proxy.log" >&2 || true
  exit 1
}

# Nothing of the script, of the daemon's test names or of the production policy domains may be there.
for l in "${script_labels[@]}" "$label"; do
  launchctl print "system/$l" >/dev/null 2>&1 && fail "$l is loaded; run this on a machine without it"
done
[[ -e "$prefix" ]] && fail "$prefix exists; run this on a machine without corn-control-macos.sh"
for dom in "${production_domains[@]}" "${test_domains[@]}"; do
  [[ -e "$managed/$dom.plist" ]] && fail "$managed/$dom.plist exists before the test; run this on a clean machine"
done
managed_existed=0
[[ -d "$managed" ]] && managed_existed=1
if lsof -nP -iUDP:53 2>/dev/null | awk 'NR>1 && $9 ~ /:53$/' | grep -q .; then fail "something already listens on port 53"; fi

pf_saved="$work/pf-before"
mkdir -p "$pf_saved"
pf_save "$pf_saved" || fail "can't read all of pf's state, so the test couldn't put it back"
label_was="$(launchd_state "$label")" || fail "can't read launchd's overrides"
dns_saved="$work/dns-before.txt"
: >"$dns_saved"
while IFS= read -r svc; do
  [[ -n "$svc" ]] || continue
  printf '%s\t%s\n' "$svc" "$(dns_of "$svc" | tr '\n' ' ')" >>"$dns_saved"
done < <(services)
trap cleanup EXIT

# A Chrome policy file from before the script (synthetic), kept to compare after the migration.
mkdir -p "$managed"
cat >"$chrome_policy" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>HomepageLocation</key><string>https://example.com/</string>
</dict>
</plist>
EOF
cp -p "$chrome_policy" "$work/chrome-seed.plist"

echo "1. corn-control-macos.sh installs (unlocked) and blocks its adult list"
bash "$root/corn-control-macos.sh" --no-lock >"$work/script.out" 2>&1 || { tail -n 40 "$work/script.out" >&2; fail "the script failed"; }
launchctl print system/local.corn-control.dnscrypt-proxy >/dev/null || fail "the script's resolver is not loaded"
adult_domain="$(grep -m1 -vE '^[[:space:]]*(#|$)' "$prefix/etc/blocked-names.txt" | tr -d '[:space:]')"
[[ -n "$adult_domain" ]] || fail "the script's list is empty"
resolves apple.com || fail "apple.com doesn't resolve through the script's resolver"
resolves "$adult_domain" && fail "$adult_domain (adult list) resolves through the script's resolver"
echo "   adult domain: $adult_domain"
# The user's own lines, as someone would add them.
echo "$extra_domain" >>"$prefix/etc/extra-blocked.txt"
echo "$allowed_domain" >>"$prefix/etc/allowed-names.txt"

cat >"$work/config.json" <<'EOF'
{
  "version": 1,
  "blocks": [],
  "filters": [
    {
      "id": "C0C00000-0000-4000-8000-000000000001", "name": "Adult",
      "sources": [
        { "url": "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/nsfw-onlydomains.txt", "format": "domains" },
        { "url": "https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/porn/hosts", "format": "hosts" }
      ]
    },
    {
      "id": "C0C00000-0000-4000-8000-000000000004", "name": "Protection",
      "sources": [ { "url": "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/doh-onlydomains.txt", "format": "domains" } ],
      "extraDomains": ["use-application-dns.net", "mask.icloud.com", "mask-h2.icloud.com"],
      "resolver": { "upstream": "cleanbrowsing-adult", "bootstrap": ["185.228.168.10", "185.228.169.11"], "safeSearch": true }
    }
  ]
}
EOF
mkdir -p "$store"
"$daemon" --dev "$store" --system --no-backstop >>"$work/daemon.out" 2>&1 &
pid=$!
for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
ctl status >/dev/null || fail "daemon did not answer"
ctl import --from "$work/config.json"
ctl status | grep -q "resolver: not started: corn-control-macos.sh" || fail "the daemon doesn't wait for the script: $(ctl status | grep resolver)"

echo "2. the migration is refused while the script is locked"
"$prefix/bin/corn-control-lock" >/dev/null
out="$(ctl migrate 2>&1)" && fail "the migration started while the script is locked: $out"
grep -q "corn-control-macos.sh is locked" <<<"$out" || fail "the refusal doesn't give the lock as the reason: $out"
grep -q "sudo corn-control-unlock" <<<"$out" || fail "the refusal doesn't say how to unlock: $out"
echo "   refused: $out"
# The unlock command waits 30 minutes; its last step is what this test does by hand.
chflags nouchg "$prefix/etc/locked" "$prefix/etc/locked-files"
while IFS= read -r f; do
  [[ -z "$f" || "$f" == \#* ]] && continue
  [[ -e "$f" ]] && chflags nouchg "$f"
done <"$prefix/etc/locked-files"
rm -f "$prefix/etc/locked"

echo "3. the migration hands over with at most one short gap"
# The daemon refuses until every list has a good copy, so wait for the downloads first.
for _ in $(seq 60); do
  lists="$(ctl filters)"
  grep -q "entries" <<<"$lists" && ! grep -q "no copy yet" <<<"$lists" && break
  sleep 5
done
grep -q "no copy yet" <<<"$(ctl filters)" && fail "the lists were not downloaded within 5 minutes: $(ctl filters)"
# The probe: one line per 0.5 s, "TIME ok|gap leak|-".
probe() {
  while :; do
    local t r l=-
    t="$(now)"
    if resolves apple.com; then r=ok; else r=gap; fi
    resolves "$adult_domain" && l=leak
    echo "$t $r $l"
    sleep 0.5
  done
}
probe >"$work/probe.txt" &
probe_pid=$!
sleep 3
out="$(ctl migrate 2>&1)" || { stop_probe; fail "the migration failed: $out"; }
sleep 5
stop_probe
echo "$out" | sed 's/^/   /'
grep -q "done: the daemon's resolver runs" <<<"$out" || fail "cornctl migrate didn't report the end: $out"
grep -q leak "$work/probe.txt" && fail "$adult_domain resolved during the migration: $(grep leak "$work/probe.txt" | head -3)"
# Gaps: runs of failed probes, from the first failure to the next answer.
gaps="$(awk '$2 == "gap" && start == "" { start = $1 } $2 == "ok" && start != "" { printf "%.1f\n", $1 - start; start = "" }
             END { if (start != "") print "open" }' "$work/probe.txt")"
[[ "$gaps" == *open* ]] && fail "apple.com stopped resolving and didn't come back: $(tail -n 5 "$work/probe.txt")"
count="$(grep -c . <<<"$gaps" || true)"
(( count <= 1 )) || fail "apple.com stopped resolving $count times: $(tr '\n' ' ' <<<"$gaps")s"
gap="${gaps:-0}"
awk -v g="$gap" -v m="$max_gap" 'BEGIN { exit !(g <= m) }' || fail "the handover gap was $gap s, more than $max_gap s"
echo "   $(wc -l <"$work/probe.txt" | tr -d ' ') probes; names didn't resolve for $gap s; $adult_domain never resolved"
grep -E "warm-up answered|names didn't resolve for" "$work/daemon.out" | sed 's/^/   daemon: /'

echo "4. only the daemon is left"
ctl status | grep -q "resolver: running" || fail "the daemon's resolver is not running: $(ctl status | grep resolver)"
launchctl print "system/$label" >/dev/null || fail "the daemon's resolver job $label is not loaded"
for l in "${script_labels[@]}"; do
  launchctl print "system/$l" >/dev/null 2>&1 && fail "the script's job $l is still loaded"
  [[ -e "/Library/LaunchDaemons/$l.plist" ]] && fail "/Library/LaunchDaemons/$l.plist is still there"
done
[[ -e "$prefix" ]] && fail "$prefix is still there"
for cmd in corn-control-lock corn-control-unlock corn-control-update-blocklist; do
  [[ -e "/usr/local/bin/$cmd" || -L "/usr/local/bin/$cmd" ]] && fail "/usr/local/bin/$cmd is still there"
done
pfctl -s rules 2>/dev/null | grep -q '^anchor "corn_control"' && fail "the main ruleset still references corn_control"
[[ -n "$(pfctl -a corn_control -s rules 2>/dev/null)" ]] && fail "the anchor corn_control still holds rules"
pfctl -a "$anchor" -s rules | grep -q dns_ok || fail "the daemon's anchor $anchor holds no DNS rules"
while IFS= read -r svc; do
  [[ -n "$svc" ]] || continue
  [[ "$(dns_of "$svc")" == 127.0.0.1 ]] || fail "$svc does not use 127.0.0.1"
done < <(services)
resolves apple.com || fail "apple.com doesn't resolve after the migration"
resolves "$adult_domain" && fail "$adult_domain resolves after the migration"

echo "5. the policy file from before the script is back, the script's others are gone"
cmp -s "$chrome_policy" "$work/chrome-seed.plist" || fail "$chrome_policy is not the seeded file again"
for dom in org.mozilla.firefox app.zen-browser.zen org.chromium.Chromium com.brave.Browser com.microsoft.Edge; do
  [[ -e "$managed/$dom.plist" ]] && fail "the script's $managed/$dom.plist is still there"
done
for dom in "${test_domains[@]}"; do
  [[ -f "$managed/$dom.plist" ]] || fail "the daemon didn't write $managed/$dom.plist"
done

echo "6. the script's names and page are in the daemon's configuration"
snapshot="$(ctl filters)"
grep -q "$extra_domain" <<<"$snapshot" || fail "$extra_domain is not in the Adult filter: $snapshot"
grep -q "$allowed_domain" <<<"$snapshot" || fail "$allowed_domain is not in the Adult filter's allowlist: $snapshot"
ctl list | grep -q "From the script" || fail "no block \"From the script\": $(ctl list)"
ctl list | grep -q "youtube.com/shorts" || fail "the block doesn't hold youtube.com/shorts: $(ctl list)"
stop

echo "migration-live: ok (handover gap $gap s)"
