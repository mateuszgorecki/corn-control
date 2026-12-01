#!/usr/bin/env bash
# Live check of tier 4 (a browser the agent can't read at all) with Firefox, in a GUI session. Run it
# while CornControlAgent has NO Accessibility permission: Firefox has no tab URL in its scripting
# dictionary (no tier 1), so without Accessibility (no tier 2) it is fully unreadable.
#   1. with only the "Example site" allowance (allowances.json) on and Firefox in front, the agent
#      counts the web allowance because the front browser tab is unreadable;
#   2. once the "Shorts" block (blocks.json, a path rule) is on, the agent closes Firefox within 5 s.
# The check opens Firefox itself (it gets closed in step 2) and never touches other apps' windows.
# Removing the grant for the run, as an admin (the system TCC.db; keep the row to put it back):
#   db="/Library/Application Support/com.apple.TCC/TCC.db"
#   sudo sqlite3 "$db" ".mode insert access" "select * from access where service='kTCCServiceAccessibility' and client='pl.mateusz.corncontrol.agent'" >ax-row.sql
#   sudo sqlite3 "$db" "delete from access where service='kTCCServiceAccessibility' and client='pl.mateusz.corncontrol.agent'"
#   Agent/Tests/tier4-live.sh
#   sudo sqlite3 "$db" <ax-row.sql
#
#   Agent/Tests/tier4-live.sh
#
# Run checks.sh (or xcodebuild) and `swift build --product cornctl` in CornCore first.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
products="$root/.build/xcode/Build/Products/Debug"
daemon="$products/corn-controld"
agent="$products/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app"
cornctl="$root/CornCore/.build/debug/cornctl"
[[ -d /Applications/Firefox.app ]] || { echo "FAIL: Firefox is not in /Applications" >&2; exit 1; }
work="$(mktemp -d -t corn-control-tier4)"
store="$work/store"
pid=""

cleanup() {
  pkill -f "$agent/Contents/MacOS/CornControlAgent" 2>/dev/null || true
  if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- agent log" >&2; cat "$store/agent.log" >&2 || true; exit 1; }
ctl() { "$cornctl" --dev "$store" "$@"; }
firefox() { pgrep -x firefox >/dev/null; }

"$daemon" --dev "$store" >"$work/daemon.out" 2>&1 &
pid=$!
for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
ctl import --from "$root/Agent/Tests/allowances.json"
open -a Firefox
for _ in $(seq 40); do firefox && break; sleep 0.25; done
firefox || fail "Firefox did not start"

open -n "$agent" --args --dev "$store" --assume-active
for _ in $(seq 50); do grep -q "policy source updated" "$store/agent.log" 2>/dev/null && break; sleep 0.2; done
grep -q "agent started, Accessibility not allowed" "$store/agent.log" \
  || fail "the agent has the Accessibility permission: remove its row for this run (see the header)"
open -a Firefox  # in front, so its tab is what the user looks at
for _ in $(seq 40); do grep -qE "org\.mozilla\.firefox \(pid [0-9]+\) uses tier 4" "$store/agent.log" && break; sleep 0.25; done
grep -E "org\.mozilla\.firefox \(pid [0-9]+\) uses tier 4" "$store/agent.log" || fail "Firefox is not on tier 4"

# 1. The unreadable front tab counts toward web allowances.
for _ in $(seq 40); do grep -q "counting allowance of Example site (front browser tab unreadable)" "$store/agent.log" && break; sleep 0.25; done
grep "counting allowance of Example site (front browser tab unreadable)" "$store/agent.log" \
  || fail "the agent does not count the web allowance for Firefox's unreadable tab"
firefox || fail "Firefox was closed with no path rule on"

# 2. A path rule closes the unreadable browser.
start=$(date +%s)
ctl import --from "$root/Agent/Tests/blocks.json"
for _ in $(seq 50); do firefox || break; sleep 0.1; done
firefox && fail "Firefox is still running 5 s after the Shorts path rule was imported"
grep -E "closing browser .* \(pid [0-9]+\): tier 4 .* while a path rule is active" "$store/agent.log" \
  || fail "Firefox quit, but not through the agent's tier 4"
echo "Firefox closed $(($(date +%s) - start)) s after the path rule was imported"
echo "tier4-live: ok"
