# Saving and restoring what resolver-live.sh changes in pf and launchd. Sourced, not run. pfctl and
# launchctl come from PATH, so Daemon/Tests/system-state-test.sh can check this against fakes without root.
#
# The daemon touches only the main ruleset's filter rules (adding its anchor reference with pfctl -m -R),
# its own anchor, and pf's enabled state through an enable reference whose token it keeps in a file. The
# restore undoes exactly that: it empties the anchor, loads the saved filter rules back (-R) and releases
# those tokens (-X). It never loads NAT, tables, options or pf.conf. The snapshot it then compares covers
# everything a load could have touched: filter, NAT and dummynet rules, every anchor with its rules, NAT
# rules, dummynet rules and tables, table contents, options (timeouts, limits, skipped interfaces, debug
# level, the log interface without its counters) and whether pf is on. The daemon's anchor may stay listed,
# empty and unreferenced, as macOS keeps it (pf_left_empty_anchor). pf_dns_packets reads the anchor's
# rule counters, so the test can tell that its probes hit the daemon's DNS rules.

# pf_snapshot DIR: pf's state as pfctl shows it, into DIR/pf-*.txt. Fails when any of it can't be read.
pf_snapshot() {
  local dir=$1 info ifaces on anchors a
  pfctl -s rules >"$dir/pf-rules.txt" 2>/dev/null || return 1
  pfctl -s nat >"$dir/pf-nat.txt" 2>/dev/null || return 1
  pfctl -s dummynet >"$dir/pf-dummynet.txt" 2>/dev/null || return 1
  pf_tables "" >"$dir/pf-tables.txt" || return 1
  anchors="$(pfctl -s Anchors -v 2>/dev/null)" || return 1
  : >"$dir/pf-anchors.txt"
  while IFS= read -r a; do
    a="$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' <<<"$a")"
    [[ -n "$a" ]] || continue
    {
      echo "== anchor $a"
      pfctl -a "$a" -s rules 2>/dev/null || return 1
      pfctl -a "$a" -s nat 2>/dev/null || return 1
      pfctl -a "$a" -s dummynet 2>/dev/null || return 1
      pf_tables "$a" || return 1
    } >>"$dir/pf-anchors.txt" || return 1
  done <<<"$anchors"
  info="$(pfctl -s info 2>/dev/null)" || return 1
  ifaces="$(pfctl -s Interfaces -v 2>/dev/null)" || return 1
  {
    pfctl -s timeouts 2>/dev/null || return 1
    pfctl -s memory 2>/dev/null || return 1
    # Only the skip flags: interfaces coming and going (VPNs, bridges) are not pf's state.
    grep 'skip' <<<"$ifaces" || true
    grep -o 'Debug: [A-Za-z]*' <<<"$info" || true
    # The configured loginterface names itself in the stats header; its counters keep changing.
    grep -o 'Interface Stats for [^[:space:]]*' <<<"$info" || true
  } >"$dir/pf-options.txt" || return 1
  if grep -q 'Status: Enabled' <<<"$info"; then on=1
  elif grep -q 'Status: Disabled' <<<"$info"; then on=0
  else return 1
  fi
  echo "$on" >"$dir/pf-enabled.txt"
}

# pf_tables ANCHOR: the tables of an anchor ("" for the main ruleset) with their flags and addresses.
pf_tables() {
  local opt=() names t
  [[ -n "$1" ]] && opt=(-a "$1")
  names="$(pfctl ${opt[@]+"${opt[@]}"} -s Tables 2>/dev/null)" || return 1
  pfctl ${opt[@]+"${opt[@]}"} -s Tables -v 2>/dev/null || return 1
  while IFS= read -r t; do
    t="$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' <<<"$t")"
    [[ -n "$t" ]] || continue
    echo "-- table $t"
    pfctl ${opt[@]+"${opt[@]}"} -t "$t" -T show 2>/dev/null || return 1
  done <<<"$names"
}

# pf_save DIR: a snapshot plus the filter rules to load back (normalization first, as pf wants it).
# Fails when pf can't be read; the caller must not change pf then.
pf_save() {
  local dir=$1
  pf_snapshot "$dir" || return 1
  { grep -E '^scrub' "$dir/pf-rules.txt" || true; grep -vE '^scrub' "$dir/pf-rules.txt" || true; } >"$dir/pf-rules.conf"
}

# pf_restore DIR ANCHOR TOKENS: empties ANCHOR (its rules and tables, nothing global), loads the saved
# filter rules back, releases the enable references listed in the file TOKENS (if it exists; the token is
# each line's first field), then
# compares pf with the saved snapshot. Prints every problem and fails if there is one.
pf_restore() {
  local dir=$1 anchor=$2 tokens=$3 problems="" after token part
  pfctl -q -a "$anchor" -F rules 2>/dev/null || problems+="emptying the anchor $anchor's rules failed"$'\n'
  pfctl -q -a "$anchor" -F Tables 2>/dev/null || problems+="emptying the anchor $anchor's tables failed"$'\n'
  pfctl -q -m -R -f "$dir/pf-rules.conf" 2>/dev/null || problems+="loading the saved filter rules failed"$'\n'
  if [[ -f "$tokens" ]]; then
    while read -r token _; do
      [[ -n "$token" ]] || continue
      pfctl -X "$token" >/dev/null 2>&1 || problems+="releasing the pf enable reference $token failed"$'\n'
    done <"$tokens"
  fi
  after="$dir/after"
  mkdir -p "$after"
  if pf_snapshot "$after"; then
    for part in rules nat dummynet tables anchors options enabled; do
      cmp -s "$dir/pf-$part.txt" "$after/pf-$part.txt" && continue
      if [[ "$part" == anchors ]] && pf_left_empty_anchor "$dir" "$after" "$anchor"; then
        echo "note: pf still lists the anchor $anchor, empty and unreferenced (macOS keeps an anchor once created; pfctl can't delete it)"
        continue
      fi
      problems+="pf's $part differ from before the test ($dir/pf-$part.txt, $after/pf-$part.txt)"$'\n'
    done
  else
    problems+="pf can't be read after the restore"$'\n'
  fi
  [[ -z "$problems" ]] && return 0
  printf 'RESTORE FAILED: %s' "$problems" | sed '2,$s/^/RESTORE FAILED: /' >&2
  return 1
}

# pf_left_empty_anchor BEFORE AFTER ANCHOR: whether the only difference between the snapshots' anchors is
# ANCHOR listed after but not before, with no rules, NAT, dummynet or tables, and not referenced from the
# main ruleset after. macOS keeps listing an anchor once it existed, even emptied and unreferenced, and
# pfctl has no command to delete one, so that is all a restore can do.
pf_left_empty_anchor() {
  local before=$1 after=$2 anchor=$3 ref
  grep -qxF "== anchor $anchor" "$before/pf-anchors.txt" && return 1
  # Every anchor the main ruleset names (anchor, nat-anchor, rdr-anchor, scrub-anchor, dummynet-anchor…).
  # ANCHOR itself, a path under it, or a wildcard that selects it ("*" at the root) is a reference;
  # another anchor's wildcard ("com.apple/*") isn't.
  while IFS= read -r ref; do
    ref="${ref#*anchor \"}"; ref="${ref%\"}"
    [[ "$ref" == "$anchor" || "$ref" == "$anchor/"* || "$ref" == "*" ]] && return 1
  done < <(cat "$after/pf-rules.txt" "$after/pf-nat.txt" "$after/pf-dummynet.txt" | grep -o 'anchor "[^"]*"')
  # ANCHOR's section must be its header alone; the rest must match the saved anchors exactly.
  awk -v head="== anchor $anchor" '
    $0 == head { mine = 1; seen = 1; next }
    /^== anchor / { mine = 0 }
    mine { bad = 1 }
    !mine { print }
    END { if (!seen || bad) exit 1 }
  ' "$after/pf-anchors.txt" >"$after/pf-anchors-without-$anchor.txt" || return 1
  cmp -s "$before/pf-anchors.txt" "$after/pf-anchors-without-$anchor.txt"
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

# pf_dns_packets ANCHOR ACTION PROTO PORT: how many packets the ANCHOR's DNS rule for PROTO (tcp, udp) and
# PORT (53, 853) has matched, from its counters (pfctl -vsr). ACTION "block" is the rule refusing that port
# to any address, "pass" the one letting it reach <dns_ok>. pfctl writes one rule per protocol and port,
# the port by number or by its /etc/services name. Fails when pf can't be read or the rule isn't there, so
# a missing rule (or one without counters) never counts as zero.
pf_dns_packets() {
  local anchor=$1 action=$2 proto=$3 port=$4 to name out
  case "$action" in
    block) to="any" ;;
    pass) to="<dns_ok>" ;;
    *) return 1 ;;
  esac
  case "$port" in
    53) name=domain ;;
    853) name=domain-s ;;
    *) name=$port ;;
  esac
  out="$(pfctl -a "$anchor" -v -s rules 2>/dev/null)" || return 1
  awk -v action="$action" -v proto="$proto" -v to="$to" -v port="$port" -v name="$name" '
    /^[^[:space:]]/ {
      rule = ($1 == action && index($0, " proto " proto " ") > 0 \
        && (index($0 " ", " to " to " port = " port " ") > 0 || index($0 " ", " to " to " port = " name " ") > 0))
      next
    }
    rule && /Packets:/ { found = 1; for (i = 1; i < NF; i++) if ($i == "Packets:") sum += $(i + 1) }
    END { if (!found) exit 1; print sum + 0 }
  ' <<<"$out"
}
