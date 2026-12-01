#!/usr/bin/env bash
# Live check of the agent's settings pane guard, in a GUI session. It only opens panes and changes nothing
# in them:
#   1. with no locked block (the dev store's built-in filters, Protection among them), the Date & Time pane
#      stays open;
#   2. once a locked block ("Locked page", locked-block.json) is on, System Settings showing Date & Time is
#      closed;
#   3. the Network pane stays open while that block is on;
#   4. opening Date & Time again closes System Settings in under 2 s from the moment the pane's extension
#      starts, and the extension is gone too.
# Quit System Settings before the run; the check opens and closes it itself.
#
#   [PRODUCTS=dir] [CORNCTL=path] Agent/Tests/settings-guard-live.sh
#
# Run checks.sh (or xcodebuild) and `swift build --product cornctl` in CornCore first.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
products="${PRODUCTS:-$root/.build/xcode/Build/Products/Debug}"
daemon="$products/corn-controld"
[[ -x "$daemon" ]] || daemon="$products/CornControl.app/Contents/MacOS/corn-controld"
agent="$products/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app"
cornctl="${CORNCTL:-$root/CornCore/.build/debug/cornctl}"
pane_ext="/System/Library/ExtensionKit/Extensions/DateAndTime Extension.appex/"
date_time="x-apple.systempreferences:com.apple.Date-Time-Settings.extension"
network="x-apple.systempreferences:com.apple.Network-Settings.extension"
work="$(mktemp -d -t corn-control-settings-guard)"
store="$work/store"
pid=""

settings() { pgrep -x "System Settings" >/dev/null; }
pane() { pgrep -f "$pane_ext" >/dev/null; }
now() { perl -MTime::HiRes=time -e 'printf "%.2f\n", time'; }
cleanup() {
  pkill -f "$agent/Contents/MacOS/CornControlAgent" 2>/dev/null || true
  if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  osascript -e 'tell application "System Settings" to quit' >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- agent log" >&2; cat "$store/agent.log" >&2 || true; exit 1; }
ctl() { "$cornctl" --dev "$store" "$@"; }
# Waits up to $1 tenths of a second for the command in the remaining arguments to succeed.
wait_for() { local n=$1; shift; for _ in $(seq "$n"); do "$@" && return 0; sleep 0.1; done; "$@"; }
gone() { ! "$@"; }

settings && fail "System Settings is running: quit it before the run"
"$daemon" --dev "$store" >"$work/daemon.out" 2>&1 &
pid=$!
wait_for 100 ctl status >/dev/null 2>&1 || fail "the dev daemon did not answer"
open -n "$agent" --args --dev "$store"
wait_for 100 grep -q "policy source updated" "$store/agent.log" 2>/dev/null || fail "the agent did not get the policy"

# 1. No locked block: the pane stays open.
open "$date_time"
wait_for 100 pane || fail "the Date & Time pane's extension did not start"
sleep 3
settings || fail "System Settings was closed with no locked block on"
grep -q "closing System Settings" "$store/agent.log" && fail "the agent closed System Settings with no locked block on"

# 2. A locked block closes the pane that is already open (the agent reads the daemon every 2 s).
ctl import --from "$root/Agent/Tests/locked-block.json"
wait_for 60 gone settings || fail "System Settings still shows Date & Time 6 s after a locked block went on"
grep -E "closing System Settings .*: Date & Time open while Locked page is locked" "$store/agent.log" \
  || fail "System Settings quit, but not through the agent's guard"
wait_for 20 gone pane || fail "the Date & Time pane's extension is still running after System Settings was closed"

# 3. Other panes are never touched.
open "$network"
wait_for 100 settings || fail "System Settings did not open on Network"
sleep 3
settings || fail "System Settings was closed on the Network pane"

# 4. Opening Date & Time is closed in under 2 s.
before=$(grep -c "closing System Settings" "$store/agent.log")
open "$date_time"
wait_for 100 pane || fail "the Date & Time pane's extension did not start"
start=$(now)
wait_for 40 gone settings || fail "System Settings still shows Date & Time 4 s after the pane opened"
took=$(perl -e "printf '%.2f', $(now) - $start")
perl -e "exit($took < 2 ? 0 : 1)" || fail "System Settings closed $took s after the pane opened (limit 2 s)"
(( $(grep -c "closing System Settings" "$store/agent.log") > before )) || fail "System Settings quit, but not through the agent's guard"
wait_for 20 gone pane || fail "the Date & Time pane's extension is still running after System Settings was closed"
echo "System Settings closed $took s after the Date & Time pane opened"
echo "settings-guard-live: ok"
