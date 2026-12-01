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
# $FAKE/on, $FAKE/loginterface and $FAKE/tokens (enable references). It understands -s, -a, -t/-T show, -F rules|Tables,
# -R|-N -f FILE, -E, -X and -d. A file $FAKE/fail-<what> makes that call fail (what: a -s modifier,
# load, or release).
cat >"$bin/pfctl" <<'EOF'
#!/usr/bin/env bash
echo "pfctl $*" >>"$FAKE/calls"
anchor=main show="" file="" part="" table="" flush="" release=""
while (( $# )); do
  case "$1" in
    -a) anchor=$2; shift ;;
    -s) show=$2; shift ;;
    -f) file=$2; shift ;;
    -t) table=$2; shift ;;
    -T) shift ;;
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
    *) cat "$FAKE/$anchor.$show" 2>/dev/null || true ;;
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
