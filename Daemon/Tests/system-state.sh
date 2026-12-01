# Saving and restoring what resolver-live.sh changes in pf and launchd. Sourced, not run. pfctl and
# launchctl come from PATH, so Daemon/Tests/system-state-test.sh can check this against fakes without root.
#
# The daemon adds its anchor reference by replacing only pf's filter rules (pfctl -m -R), or loads
# /etc/pf.conf when nothing was loaded; the restore therefore puts back the filter and NAT rules on their
# own (-R, -N) and never reloads options or tables, then checks rules, NAT, tables and the on/off state
# against what was saved.

# pf_snapshot DIR: pf's filter rules, NAT rules, tables and on/off state as pfctl shows them, into DIR.
# Fails when any of them can't be read.
pf_snapshot() {
  local dir=$1 rules nat tables info on
  rules="$(pfctl -s rules 2>/dev/null)" || return 1
  nat="$(pfctl -s nat 2>/dev/null)" || return 1
  tables="$(pfctl -s Tables 2>/dev/null)" || return 1
  info="$(pfctl -s info 2>/dev/null)" || return 1
  if grep -q 'Status: Enabled' <<<"$info"; then on=1
  elif grep -q 'Status: Disabled' <<<"$info"; then on=0
  else return 1
  fi
  printf '%s\n' "$rules" >"$dir/pf-rules.txt"
  printf '%s\n' "$nat" >"$dir/pf-nat.txt"
  printf '%s\n' "$tables" >"$dir/pf-tables.txt"
  echo "$on" >"$dir/pf-enabled.txt"
}

# pf_save DIR: a snapshot plus the files to load it back from (normalization before filter rules, as pf
# wants them). Fails when pf can't be read; the caller must not change pf then.
pf_save() {
  local dir=$1
  pf_snapshot "$dir" || return 1
  { grep -E '^scrub' "$dir/pf-rules.txt" || true; grep -vE '^scrub' "$dir/pf-rules.txt" || true; } >"$dir/pf-rules.conf"
  cp "$dir/pf-nat.txt" "$dir/pf-nat.conf"
}

# pf_restore DIR: loads the saved filter and NAT rules back, turns pf off if it was off, then compares
# what pf shows with the saved snapshot. Prints every problem and fails if there is one.
pf_restore() {
  local dir=$1 problems="" after
  pfctl -q -m -R -f "$dir/pf-rules.conf" 2>/dev/null || problems+="loading the saved filter rules failed"$'\n'
  pfctl -q -m -N -f "$dir/pf-nat.conf" 2>/dev/null || problems+="loading the saved NAT rules failed"$'\n'
  if [[ "$(cat "$dir/pf-enabled.txt")" == 0 ]] && pfctl -s info 2>/dev/null | grep -q 'Status: Enabled'; then
    pfctl -q -d 2>/dev/null || problems+="turning pf off again failed"$'\n'
  fi
  after="$dir/after"
  mkdir -p "$after"
  if pf_snapshot "$after"; then
    for part in rules nat tables enabled; do
      cmp -s "$dir/pf-$part.txt" "$after/pf-$part.txt" \
        || problems+="pf's $part differ from before the test ($dir/pf-$part.txt, $after/pf-$part.txt)"$'\n'
    done
  else
    problems+="pf can't be read after the restore"$'\n'
  fi
  [[ -z "$problems" ]] && return 0
  printf 'RESTORE FAILED: %s' "$problems" | sed '2,$s/^/RESTORE FAILED: /' >&2
  return 1
}

# launchd_state LABEL: "disabled", "enabled" or "none" (no override) for a system job. Fails when launchd
# can't be asked.
launchd_state() {
  local out
  out="$(launchctl print-disabled system 2>/dev/null)" || return 1
  out="$(sed 's/^[[:space:]]*//' <<<"$out")"
  if grep -qxF -e "\"$1\" => disabled" -e "\"$1\" => true" <<<"$out"; then echo disabled
  elif grep -qxF -e "\"$1\" => enabled" -e "\"$1\" => false" <<<"$out"; then echo enabled
  else echo none
  fi
}

# launchd_restore LABEL STATE: puts a job that was disabled back to disabled (the daemon enables a
# disabled job before loading it), then checks the override is what it was. Prints a problem and fails
# otherwise.
launchd_restore() {
  local now
  if [[ "$2" == disabled ]]; then
    launchctl disable "system/$1" 2>/dev/null || { echo "RESTORE FAILED: launchctl disable system/$1" >&2; return 1; }
  fi
  now="$(launchd_state "$1")" || { echo "RESTORE FAILED: can't read launchd's overrides for $1" >&2; return 1; }
  [[ "$now" == "$2" ]] || { echo "RESTORE FAILED: launchd has $1 $now, before the test it was $2" >&2; return 1; }
}
