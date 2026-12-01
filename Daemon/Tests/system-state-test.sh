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

# A pfctl that keeps the main ruleset in files: `-s rules|nat|Tables|info`, `-R|-N -f FILE`, `-E`, `-d`.
# A file $FAKE/fail-<what> makes that call fail (what: rules, nat, Tables, info, load).
cat >"$bin/pfctl" <<'EOF'
#!/usr/bin/env bash
echo "pfctl $*" >>"$FAKE/calls"
show="" file="" part=""
while (( $# )); do
  case "$1" in
    -s) show=$2; shift ;;
    -f) file=$2; shift ;;
    -R) part=rules ;;
    -N) part=nat ;;
    -E) echo 1 >"$FAKE/on" ;;
    -d) echo 0 >"$FAKE/on" ;;
  esac
  shift
done
if [[ -n "$show" ]]; then
  [[ -e "$FAKE/fail-$show" ]] && exit 1
  case "$show" in
    info) case "$(cat "$FAKE/on")" in 1) echo "Status: Enabled for 0 days" ;; 0) echo "Status: Disabled" ;; *) echo "Debug: Urgent" ;; esac ;;
    *) cat "$FAKE/$show" ;;
  esac
elif [[ -n "$file" ]]; then
  [[ -e "$FAKE/fail-load" ]] && exit 1
  [[ -n "$part" ]] || exit 2  # only partial loads are expected
  grep -v '^$' "$file" >"$FAKE/$part" || true
fi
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

reset() {
  rm -f "$fake"/*
  printf 'scrub-anchor "com.apple/*" all fragment reassemble\nanchor "com.apple/*" all\nanchor "someone_else" all\n' >"$fake/rules"
  printf 'nat on en0 from 10.0.0.0/24 to any -> (en0)\n' >"$fake/nat"
  printf 'bad_hosts\n' >"$fake/Tables"
  echo 0 >"$fake/on"
  printf '"com.example.other" => disabled\n' >"$fake/overrides"
  rm -rf "$tmp/saved"; mkdir -p "$tmp/saved"
}

# Saving refuses when any part of pf can't be read.
for part in rules nat Tables info; do
  reset; touch "$fake/fail-$part"
  check "saving refuses when pfctl -s $part fails" '! pf_save "$tmp/saved"'
done
reset; echo "garbage" >"$fake/on"
check "saving refuses when pf's state can't be told" '! pf_save "$tmp/saved"'

# What the daemon does (anchor reference by -R, pf on) is undone; NAT and tables are never loaded.
reset
check "saving works" 'pf_save "$tmp/saved"'
before_rules="$(cat "$fake/rules")"
echo 'anchor "corn_controld_test"' >>"$fake/rules"
echo 1 >"$fake/on"
: >"$fake/calls"
check "restoring works" 'pf_restore "$tmp/saved" 2>"$tmp/err"'
check "the filter rules are back" '[[ "$(cat "$fake/rules")" == "$before_rules" ]]'
check "pf is off again" '[[ "$(cat "$fake/on")" == 0 ]]'
check "only filter and NAT rules are loaded, options merged" \
  'grep -qx "pfctl -q -m -R -f $tmp/saved/pf-rules.conf" "$fake/calls" && grep -qx "pfctl -q -m -N -f $tmp/saved/pf-nat.conf" "$fake/calls"'
check "nothing loads tables or options or reloads the whole ruleset" \
  '! grep -E "^pfctl .*-f" "$fake/calls" | grep -vE " -(R|N) -f "'

# A pf that was on stays on.
reset; echo 1 >"$fake/on"
pf_save "$tmp/saved"
echo 'anchor "corn_controld_test"' >>"$fake/rules"
check "a pf that was on is restored without errors" 'pf_restore "$tmp/saved" 2>"$tmp/err"'
check "and stays on" '[[ "$(cat "$fake/on")" == 1 ]]'

# A failed restore is reported, never passed over.
reset
pf_save "$tmp/saved"
echo 'anchor "corn_controld_test"' >>"$fake/rules"
touch "$fake/fail-load"
check "a failed load fails the restore" '! pf_restore "$tmp/saved" 2>"$tmp/err"'
check "and says what failed" 'grep -q "RESTORE FAILED: loading the saved filter rules failed" "$tmp/err" && grep -q "RESTORE FAILED: pf.s rules differ" "$tmp/err"'
reset
pf_save "$tmp/saved"
echo 'extra' >>"$fake/Tables"
check "a table left behind fails the restore" '! pf_restore "$tmp/saved" 2>"$tmp/err" && grep -q "pf.s tables differ" "$tmp/err"'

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
