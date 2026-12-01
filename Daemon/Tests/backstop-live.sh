#!/usr/bin/env bash
# Live check of the daemon's process backstop with no agent running, in a GUI session:
#   1. Calculator under a blocking rule ("Calculator now") is closed by the daemon within 5 s of launch,
#      and launches normally once the block is disabled;
#   2. a fresh daemon with Calculator under an allowance with time left ("Calculator allowance"): it stays
#      open while the agent has been silent for less than 60 s, then the daemon counts the allowance as
#      used up and closes it.
# The dev daemon runs unprivileged and may only close this user's processes; that is all this needs.
# Takes about 1.5 minutes.
#
#   Daemon/Tests/backstop-live.sh [CORN_CONTROLD] [CORNCTL]
#
# Defaults: the xcodebuild Debug product in .build/xcode and `swift build` of cornctl.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
daemon="${1:-$root/.build/xcode/Build/Products/Debug/corn-controld}"
cornctl="${2:-$root/CornCore/.build/debug/cornctl}"
work="$(mktemp -d -t corn-control-backstop)"
store=""
pid=""

stop() { if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi; }
cleanup() { stop; pkill -x Calculator 2>/dev/null || true; rm -rf "$work"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- daemon log" >&2; cat "$work"/daemon-*.out >&2 || true; exit 1; }
ctl() { "$cornctl" --dev "$store" "$@"; }
alive() { pgrep -x "$1" >/dev/null; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
# Whether the daemon logs a line matching $1 in log $2 within 3 s (the dev launcher follows its log every 0.5 s).
logged() { for _ in $(seq 30); do grep -qE "$1" "$work/daemon-$2.out" && return 0; sleep 0.1; done; return 1; }

# Starts a daemon on a fresh store named $1 with the fixture imported.
start() {
  store="$work/$1"
  "$daemon" --dev "$store" >"$work/daemon-$1.out" 2>&1 &
  pid=$!
  for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
  ctl import --from "$root/Daemon/Tests/backstop.json"
}

# Waits up to $1 s for Calculator to be closed; prints how long it ran in ms.
closed_within() {
  local start; start=$(now_ms)
  while (($(now_ms) - start < $1 * 1000)); do alive Calculator || break; sleep 0.1; done
  ! alive Calculator || return 1
  echo $(($(now_ms) - start))
}

launch_calculator() {
  open -a Calculator
  for _ in $(seq 50); do alive Calculator && return 0; sleep 0.1; done
  fail "Calculator did not start"
}

! pgrep -x CornControlAgent >/dev/null || fail "an agent is running; this check needs the daemon alone"
pkill -x Calculator 2>/dev/null || true

# 1. A blocking rule: closed within a few seconds.
start blocking
ctl enable "Calculator now"
launch_calculator
took=$(closed_within 5) || fail "Calculator still runs 5 s after launch under a blocking rule"
echo "blocking rule: Calculator closed ${took} ms after launch"
logged "closing Calculator \(pid [0-9]+, .*\): blocked by Calculator now" blocking || fail "the daemon did not log closing Calculator"
ctl disable "Calculator now"
launch_calculator
sleep 5
alive Calculator || fail "Calculator was closed after its block was disabled"
pkill -x Calculator
stop

# 2. An allowance with time left: open until the daemon's 60 s of agent silence, then closed.
t0=$(now_ms)
start allowance
ctl enable "Calculator allowance"
ctl status | grep -q "Calculator allowance: allowance, 30 min left" || fail "status: $(ctl status)"
launch_calculator
while (($(now_ms) - t0 < 50000)); do
  alive Calculator || fail "Calculator was closed $((($(now_ms) - t0) / 1000)) s after the daemon started, with allowance left"
  sleep 0.5
done
took=$(closed_within 30) || fail "Calculator still runs $((($(now_ms) - t0) / 1000)) s after the daemon started"
after=$((($(now_ms) - t0) / 1000))
echo "allowance: Calculator closed ${after} s after the daemon started (silence limit 60 s)"
((after >= 59)) || fail "Calculator was closed after ${after} s, before the agent counted as silent"
logged "no usage reports from the agent for 60 s" allowance || fail "the daemon did not log the silence"
logged "closing Calculator \(pid [0-9]+, .*\): blocked by Calculator allowance" allowance || fail "the daemon did not log closing Calculator"
ctl status | grep -q "Calculator allowance: blocking, allowance used up" || fail "status: $(ctl status)"
grep -E "closing|force-killing|no usage reports" "$work"/daemon-*.out
echo "backstop-live: ok"
