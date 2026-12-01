#!/usr/bin/env bash
# Checks Daemon/Tests/system-state.sh (what resolver-live.sh uses to save and restore pf and launchd)
# against fake pfctl and launchctl commands. No root needed; changes nothing on the system.
#
#   Daemon/Tests/system-state-test.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/corn-control-system-state.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
fake="$tmp/fake"
bin="$tmp/bin"
mkdir -p "$fake" "$bin"
export FAKE="$fake"

# A pfctl that keeps pf in files: $FAKE/<anchor>.<what> (anchor "main" for the main ruleset; what: rules,
# nat, dummynet, Tables), $FAKE/table.<anchor>.<name>, $FAKE/anchors, $FAKE/timeouts, $FAKE/memory,
# $FAKE/on, $FAKE/loginterface and $FAKE/tokens (enable references). It understands -s, -a, -v, -t/-T show,
# -F rules|Tables, -R|-N -f FILE, -E, -X and -d. With $FAKE/sticky, anchors stay listed once they were
# (as on macOS). Rule files may hold counter lines ("  [ Evaluations: …"),
# shown only with -v. A file $FAKE/fail-<what> makes that call fail (what: a -s modifier,
# load, or release).
cat >"$bin/pfctl" <<'EOF'
#!/usr/bin/env bash
echo "pfctl $*" >>"$FAKE/calls"
anchor=main show="" file="" part="" table="" flush="" release="" verbose=""
while (( $# )); do
  case "$1" in
    -a) anchor=$2; shift ;;
    -s) show=$2; shift ;;
    -f) file=$2; shift ;;
    -t) table=$2; shift ;;
    -T) shift ;;
    -v) verbose=1 ;;
    -F) flush=$2; shift ;;
    -X) release=$2; shift ;;
    -R) part=rules ;;
    -N) part=nat ;;
    -E) n=$(( $(wc -l <"$FAKE/tokens") + 4242 )); echo "$n" >>"$FAKE/tokens"; echo 1 >"$FAKE/on"
        echo "pf enabled"; echo "Token : $n" ;;
    -d) echo 0 >"$FAKE/on" ;;
  esac
  shift
done
if [[ -n "$release" ]]; then
  [[ -e "$FAKE/fail-release" ]] && exit 1
  grep -qx "$release" "$FAKE/tokens" || exit 1
  grep -vx "$release" "$FAKE/tokens" >"$FAKE/tokens.new" || true; mv "$FAKE/tokens.new" "$FAKE/tokens"
  [[ -s "$FAKE/tokens" ]] || echo 0 >"$FAKE/on"
elif [[ -n "$table" ]]; then
  cat "$FAKE/table.$anchor.$table"
elif [[ -n "$show" ]]; then
  [[ -e "$FAKE/fail-$show" ]] && exit 1
  case "$show" in
    info) case "$(cat "$FAKE/on")" in 1) echo "Status: Enabled for 0 days    Debug: Urgent" ;;
            0) echo "Status: Disabled    Debug: Urgent" ;; *) echo "Debug: Urgent" ;; esac
          if [[ -s "$FAKE/loginterface" ]]; then
            # Counters that change on every call, like a live interface's.
            printf '\nInterface Stats for %-16s %5s %16s\n  Bytes In  %20s %20s\n' "$(cat "$FAKE/loginterface")" IPv4 IPv6 "$RANDOM" 0
          fi ;;
    Anchors) cat "$FAKE/anchors" ;;
    timeouts|memory) cat "$FAKE/$show" ;;
    Interfaces) printf 'lo0 (skip)\nen0\n' ;;
    Tables) cat "$FAKE/$anchor.Tables" 2>/dev/null || true ;;
    *) if [[ -n "$verbose" ]]; then cat "$FAKE/$anchor.$show" 2>/dev/null || true
       else grep -v '^  \[' "$FAKE/$anchor.$show" 2>/dev/null || true; fi ;;
  esac
elif [[ -n "$flush" ]]; then
  : >"$FAKE/$anchor.$flush"
  # An anchor that is empty and no longer referenced is gone.
elif [[ -n "$file" ]]; then
  [[ -e "$FAKE/fail-load" ]] && exit 1
  [[ -n "$part" ]] || exit 2  # only partial loads are expected
  grep -v '^$' "$file" >"$FAKE/$anchor.$part" || true
fi
# The fake's rule for anchors: listed while referenced from the main rules or holding rules or tables.
: >"$FAKE/anchors.new"
for f in "$FAKE"/*.rules; do
  a="$(basename "$f" .rules)"; [[ "$a" == main ]] && continue
  if grep -qF "anchor \"$a\"" "$FAKE/main.rules" || [[ -s "$f" || -s "$FAKE/$a.Tables" ]]; then echo "  $a" >>"$FAKE/anchors.new"; fi
done
# With $FAKE/sticky it behaves like macOS: an anchor once listed stays listed, empty or not.
if [[ -e "$FAKE/sticky" ]]; then
  while IFS= read -r a; do grep -qxF "$a" "$FAKE/anchors.new" || echo "$a" >>"$FAKE/anchors.new"; done <"$FAKE/anchors"
fi
mv "$FAKE/anchors.new" "$FAKE/anchors"
EOF
# A launchctl that keeps the system domain's overrides in $FAKE/overrides (`"label" => state` lines).
cat >"$bin/launchctl" <<'EOF'
#!/usr/bin/env bash
echo "launchctl $*" >>"$FAKE/calls"
case "$1" in
  print-disabled) printf 'disabled services = {\n'; sed 's/^/\t/' "$FAKE/overrides"; printf '}\n' ;;
  enable|disable)
    label="${2#system/}"
    { grep -vF "\"$label\" =>" "$FAKE/overrides" || true; echo "\"$label\" => ${1}d"; } >"$FAKE/o.new"
    mv "$FAKE/o.new" "$FAKE/overrides" ;;
esac
EOF
chmod +x "$bin/pfctl" "$bin/launchctl"
export PATH="$bin:$PATH"
# shellcheck source=system-state.sh
source "$here/system-state.sh"

failures=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1" >&2; failures=$((failures + 1)); fi; }

anchor=corn_controld_test
tokens="$tmp/pf-enable-tokens.txt"
# A pf like a running Mac's: com.apple anchors with rules, NAT and a table of their own, a main table
# with addresses, a dummynet anchor reference, options; off unless a test turns it on.
reset() {
  rm -rf "${fake:?}"/* "$tokens"
  printf 'scrub-anchor "com.apple/*" all fragment reassemble\nanchor "com.apple/*" all\nblock drop in quick from <bad_hosts> to any\n' >"$fake/main.rules"
  printf 'nat-anchor "com.apple/*" all\nrdr-anchor "com.apple/*" all\n' >"$fake/main.nat"
  printf 'dummynet-anchor "com.apple/*" all\n' >"$fake/main.dummynet"
  printf 'dummynet in on en0 all pipe 1\n' >"$fake/com.apple.dummynet"
  echo en0 >"$fake/loginterface"
  printf 'bad_hosts\n' >"$fake/main.Tables"
  printf '192.0.2.1\n192.0.2.2\n' >"$fake/table.main.bad_hosts"
  printf 'anchor "250.ApplicationFirewall" all\n' >"$fake/com.apple.rules"
  printf 'nat on en0 from 10.0.0.0/24 to any -> (en0)\n' >"$fake/com.apple.nat"
  printf 'sharing\n' >"$fake/com.apple.Tables"
  printf '10.0.0.1\n' >"$fake/table.com.apple.sharing"
  printf '  com.apple\n' >"$fake/anchors"
  printf 'tcp.first 120s\n' >"$fake/timeouts"
  printf 'states hard limit 10000\n' >"$fake/memory"
  echo 0 >"$fake/on"
  : >"$fake/tokens"
  printf '"com.example.other" => disabled\n' >"$fake/overrides"
  rm -rf "$tmp/saved"; mkdir -p "$tmp/saved"
}
# What the daemon does: references its anchor (filter rules only), fills it, and enables a pf that is off
# with an enable reference whose token it keeps.
daemon_runs() {
  echo "anchor \"$anchor\" all" >>"$fake/main.rules"
  printf 'pass out quick proto { tcp, udp } to <dns_ok> port { 53, 853 }\n' >"$fake/$anchor.rules"
  printf 'dns_ok\n' >"$fake/$anchor.Tables"
  printf '192.0.2.10\n' >"$fake/table.$anchor.dns_ok"
  printf '  com.apple\n  %s\n' "$anchor" >"$fake/anchors"
  # The daemon's file: "<token> <pid> <boot>" per line.
  if [[ "$(cat "$fake/on")" == 0 ]]; then pfctl -E | sed -n 's/^Token : \(.*\)/\1 4321 1700000000/p' >>"$tokens"; fi
}

# Saving refuses when any part of pf can't be read.
for part in rules nat dummynet Tables Anchors timeouts memory Interfaces info; do
  reset; touch "$fake/fail-$part"
  check "saving refuses when pfctl -s $part fails" '! pf_save "$tmp/saved"'
done
reset; echo "garbage" >"$fake/on"
check "saving refuses when pf's state can't be told" '! pf_save "$tmp/saved"'

# The snapshot covers what a load could touch.
reset; pf_save "$tmp/saved"
check "the snapshot has table contents, anchors, dummynet and options" \
  'grep -qx "192.0.2.2" "$tmp/saved/pf-tables.txt" && grep -qx "== anchor com.apple" "$tmp/saved/pf-anchors.txt" \
   && grep -qx "10.0.0.1" "$tmp/saved/pf-anchors.txt" && grep -q "dummynet-anchor" "$tmp/saved/pf-dummynet.txt" \
   && grep -qx "dummynet in on en0 all pipe 1" "$tmp/saved/pf-anchors.txt" \
   && grep -q "tcp.first" "$tmp/saved/pf-options.txt" && grep -q "lo0 (skip)" "$tmp/saved/pf-options.txt" \
   && grep -qx "Interface Stats for en0" "$tmp/saved/pf-options.txt" && ! grep -q "Bytes" "$tmp/saved/pf-options.txt"'

# pf off: what the daemon did is undone and pf is off again by releasing its reference, not by -d.
reset
pf_save "$tmp/saved"
daemon_runs
check "the daemon's reference is kept" '[[ -s "$tokens" && "$(cat "$fake/on")" == 1 ]]'
: >"$fake/calls"
check "restoring works" 'pf_restore "$tmp/saved" "$anchor" "$tokens" 2>"$tmp/err"'
check "pf is off again" '[[ "$(cat "$fake/on")" == 0 ]]'
check "our anchor is gone, com.apple's stays" '[[ "$(cat "$fake/anchors")" == "  com.apple" ]]'
check "only our anchor is emptied and only filter rules are loaded" \
  '[[ "$(grep -E " -F | -f " "$fake/calls")" == "pfctl -q -a $anchor -F rules
pfctl -q -a $anchor -F Tables
pfctl -q -m -R -f $tmp/saved/pf-rules.conf" ]]'
check "pf is turned off only by releasing the reference (the line's token)" 'grep -qx "pfctl -X 4242" "$fake/calls" && ! grep -qE "^pfctl (-q )?-(d|e)$" "$fake/calls"'

# pf on (someone else's): the daemon takes no reference and pf stays on.
reset; echo 1 >"$fake/on"
pf_save "$tmp/saved"
daemon_runs
check "a pf that was on is restored without errors" 'pf_restore "$tmp/saved" "$anchor" "$tokens" 2>"$tmp/err"'
check "and stays on" '[[ "$(cat "$fake/on")" == 1 ]]'

# Anything that changed outside the daemon's part fails the restore and says what.
for change in \
  'echo "192.0.2.3" >>"$fake/table.main.bad_hosts"|tables' \
  'echo "extra" >>"$fake/main.Tables"; : >"$fake/table.main.extra"|tables' \
  'echo "pass all" >>"$fake/com.apple.rules"|anchors' \
  'echo "10.0.0.2" >>"$fake/table.com.apple.sharing"|anchors' \
  ': >"$fake/main.dummynet"|dummynet' \
  ': >"$fake/com.apple.dummynet"|anchors' \
  'echo en1 >"$fake/loginterface"|options' \
  ': >"$fake/loginterface"|options' \
  ': >"$fake/main.nat"|nat' \
  'echo "tcp.first 60s" >"$fake/timeouts"|options' \
  'echo "states hard limit 5" >"$fake/memory"|options'; do
  reset
  pf_save "$tmp/saved"
  daemon_runs
  eval "${change%|*}"
  check "a change to pf's ${change#*|} is caught: ${change%|*}" \
    '! pf_restore "$tmp/saved" "$anchor" "$tokens" 2>"$tmp/err" && grep -q "pf.s ${change#*|} differ" "$tmp/err"'
done

# macOS keeps listing the test anchor once it existed, though it is empty and unreferenced: only that passes.
reset; touch "$fake/sticky"
pf_save "$tmp/saved"
daemon_runs
check "the empty, unreferenced test anchor left listed passes" \
  'pf_restore "$tmp/saved" "$anchor" "$tokens" >"$tmp/out" 2>"$tmp/err" && grep -q "  $anchor" "$fake/anchors" \
   && grep -q "note: pf still lists the anchor $anchor" "$tmp/out"'
check "a second run with that anchor already listed passes too" \
  ': >"$tokens"; pf_save "$tmp/saved" && grep -qx "== anchor $anchor" "$tmp/saved/pf-anchors.txt" && daemon_runs \
   && pf_restore "$tmp/saved" "$anchor" "$tokens" >"$tmp/out" 2>"$tmp/err" && ! grep -q note "$tmp/out"'
# The exception is that anchor alone, empty and unreferenced: the snapshot after a restore that left more fails.
for change in \
  'echo "pass all" >"$fake/$anchor.rules"|holding a rule' \
  'echo "nat on en0 from any to any -> (en0)" >"$fake/$anchor.nat"|holding NAT' \
  'echo "dummynet in all pipe 2" >"$fake/$anchor.dummynet"|holding dummynet' \
  'echo dns_ok >"$fake/$anchor.Tables"; : >"$fake/table.$anchor.dns_ok"|holding an empty table' \
  'echo "anchor \"$anchor\" all" >>"$fake/main.rules"|still referenced from the filter rules' \
  'echo "nat-anchor \"$anchor/*\" all" >>"$fake/main.nat"|still referenced from NAT' \
  'echo "  other" >>"$fake/anchors"|beside another empty anchor'; do
  reset; touch "$fake/sticky"
  pf_save "$tmp/saved"
  daemon_runs
  pf_restore "$tmp/saved" "$anchor" "$tokens" >/dev/null 2>&1
  eval "${change%|*}"
  rm -rf "$tmp/left"; mkdir -p "$tmp/left"; pf_snapshot "$tmp/left"
  check "the test anchor left ${change#*|} fails" '! pf_left_empty_anchor "$tmp/saved" "$tmp/left" "$anchor"'
done
for wildcard in 'anchor "*" all|rules' 'nat-anchor "*" all|nat'; do
  reset; touch "$fake/sticky"
  echo "${wildcard%|*}" >>"$fake/main.${wildcard#*|}"
  pf_save "$tmp/saved"
  daemon_runs
  check "the test anchor left selected by a root wildcard (${wildcard%|*}) fails" \
    '! pf_restore "$tmp/saved" "$anchor" "$tokens" >"$tmp/out" 2>"$tmp/err" && grep -q "pf.s anchors differ" "$tmp/err" && ! grep -q note "$tmp/out"'
done
reset; touch "$fake/sticky"
pf_save "$tmp/saved"
daemon_runs
echo "dummynet in all pipe 2" >"$fake/$anchor.dummynet"
check "a restore that leaves the test anchor with dummynet rules fails" \
  '! pf_restore "$tmp/saved" "$anchor" "$tokens" >"$tmp/out" 2>"$tmp/err" && grep -q "pf.s anchors differ" "$tmp/err" && ! grep -q note "$tmp/out"'
reset; touch "$fake/sticky"
pf_save "$tmp/saved"
echo "  other" >>"$fake/anchors"
check "any other empty anchor left listed fails" \
  '! pf_restore "$tmp/saved" "$anchor" "$tokens" >"$tmp/out" 2>"$tmp/err" && grep -q "pf.s anchors differ" "$tmp/err"'

# A failed restore step is reported, never passed over.
reset
pf_save "$tmp/saved"
daemon_runs
touch "$fake/fail-load"
check "a failed load fails the restore" '! pf_restore "$tmp/saved" "$anchor" "$tokens" 2>"$tmp/err"'
check "and says what failed" 'grep -q "RESTORE FAILED: loading the saved filter rules failed" "$tmp/err" && grep -q "RESTORE FAILED: pf.s rules differ" "$tmp/err"'
reset
pf_save "$tmp/saved"
daemon_runs
touch "$fake/fail-release"
check "a reference that can't be released fails the restore" \
  '! pf_restore "$tmp/saved" "$anchor" "$tokens" 2>"$tmp/err" && grep -q "releasing the pf enable reference 4242 failed" "$tmp/err" && grep -q "pf.s enabled differ" "$tmp/err"'

# The DNS rules' counters, as macOS's pfctl -vsr shows the daemon's anchor: one rule per protocol and
# port, ports by name where /etc/services has one, the DoH block rule on 853 too.
counters() { printf '  [ Evaluations: 900       Packets: %-8s  Bytes: 0           States: 0     ]\n  [ Inserted: uid 0 pid 4321 ]\n' "$1"; }
reset
{
  echo 'pass out quick proto tcp from any to <dns_ok> port = domain flags S/SA keep state'; counters 1
  echo 'pass out quick proto tcp from any to <dns_ok> port = domain-s flags S/SA keep state'; counters 2
  echo 'pass out quick proto udp from any to <dns_ok> port = domain keep state'; counters 3
  echo 'pass out quick proto udp from any to <dns_ok> port = 853 keep state'; counters 4
  echo 'block return out quick on ! lo0 proto tcp from any to any port = domain'; counters 5
  echo 'block return out quick on ! lo0 proto tcp from any to any port = domain-s'; counters 6
  echo 'block return out quick on ! lo0 proto udp from any to any port = domain'; counters 7
  echo 'block return out quick on ! lo0 proto udp from any to any port = 853'; counters 8
  echo 'block return out quick proto tcp from any to <doh> port = https'; counters 90
  echo 'block return out quick proto tcp from any to <doh> port = domain-s'; counters 91
  echo 'block return out quick proto udp from any to <doh> port = 853'; counters 92
} >"$fake/$anchor.rules"
check "the block rule's packets for plain DNS over UDP" '[[ "$(pf_dns_packets "$anchor" block udp 53)" == 7 ]]'
check "the block rule's packets for plain DNS over TCP" '[[ "$(pf_dns_packets "$anchor" block tcp 53)" == 5 ]]'
check "the block rule's packets for DoT, not the DoH rule's" '[[ "$(pf_dns_packets "$anchor" block tcp 853)" == 6 ]]'
check "a port pfctl shows by number" '[[ "$(pf_dns_packets "$anchor" block udp 853)" == 8 ]]'
check "the pass rule's packets to the bootstrap addresses" '[[ "$(pf_dns_packets "$anchor" pass udp 53)" == 3 ]]'
check "a rule shown with the port's number is matched too" \
  'sed -i "" "s/to any port = domain\$/to any port = 53/" "$fake/$anchor.rules" && [[ "$(pf_dns_packets "$anchor" block udp 53)" == 7 ]]'
check "a missing rule is an error, not zero" \
  'grep -v "^block return out quick on ! lo0 proto udp" "$fake/$anchor.rules" >"$tmp/r" && mv "$tmp/r" "$fake/$anchor.rules" \
   && ! pf_dns_packets "$anchor" block udp 53'
touch "$fake/fail-rules"
check "unreadable counters are an error" '! pf_dns_packets "$anchor" block tcp 53'
reset
check "an empty anchor is an error" '! pf_dns_packets "$anchor" block tcp 53'
check "the snapshot never holds counters" \
  'daemon_runs; counters 5 >>"$fake/$anchor.rules"; pf_save "$tmp/saved" && grep -q "dns_ok" "$tmp/saved/pf-anchors.txt" \
   && ! grep -q Evaluations "$tmp/saved/pf-anchors.txt"'

# launchd: a disabled test job is disabled again; one without an override is left without one.
reset
label=pl.mateusz.corncontrol.dnscrypt-proxy.test
printf '"%s" => disabled\n"com.example.other" => enabled\n' "$label" >"$fake/overrides"
check "a disabled job is seen as disabled" '[[ "$(launchd_state "$label")" == disabled ]]'
check "another job's override is not taken for ours" '[[ "$(launchd_state "$label.x")" == none ]]'
launchctl enable "system/$label"  # what the daemon does before loading it
check "the job is disabled again" 'launchd_restore "$label" disabled 2>"$tmp/err" && [[ "$(launchd_state "$label")" == disabled ]]'
reset
check "a job without an override needs nothing" 'launchd_restore "$label" none 2>"$tmp/err" && ! grep -q "launchctl disable" "$fake/calls"'
launchctl enable "system/$label"
check "an override left behind fails the restore" '! launchd_restore "$label" none 2>"$tmp/err" && grep -q "RESTORE FAILED" "$tmp/err"'

(( failures == 0 )) || { echo "system-state-test: $failures failed" >&2; exit 1; }
echo "system-state-test: ok"
