#!/usr/bin/env bash
# Live check of allowances with the dev agent and a dev daemon in a GUI session:
#   1. a block with a 1-minute allowance on example.com: the page in Safari stays usable while the
#      allowance lasts, and the block page appears after about a minute of use;
#   2. a block with a 1-minute allowance on Calculator: it stays open while the allowance lasts and is
#      closed after about a minute in front;
#   3. `cornctl status` shows the minutes left, then "allowance used up";
#   4. the agent posts an "allowance used up" notification for each block, once; the notification centre
#      lists it as delivered (the agent reads it back and logs it); a restarted agent doesn't post it again.
#      If notifications are not allowed for CornControlAgent (System Settings > Notifications), the check
#      notes it and checks instead that the refused notice is not counted as posted: a restarted agent
#      tries it again. REQUIRE_NOTIFICATIONS=1 fails the check when notifications are not allowed.
# Step 2 accepts the close from the agent or from the daemon's process backstop, whichever is first, and
# prints which one it was. BACKSTOP=off starts the daemon with its dev test switch `--no-backstop`, so only
# the agent can close Calculator: the check then requires the agent's own close at the end of the allowance.
# The agent runs with the dev test switch `--assume-active`, so no input events are needed. The
# allowances reset per week, so the check doesn't depend on midnight (Monday 00:00 still resets them).
# Needs the same grants as dev-live.sh (Automation and Accessibility for CornControlAgent, Accessibility
# for the process running the check). Takes about 3 minutes. Every tab it opens is closed again.
#
#   [PRODUCTS=dir] [CORNCTL=path] [BACKSTOP=off] [AGENT_LOG=path] [REQUIRE_NOTIFICATIONS=1] Agent/Tests/allowance-live.sh
#
# PRODUCTS is a folder holding the built CornControl.app (default: the xcodebuild Debug products in
# .build/xcode); the daemon is PRODUCTS/corn-controld when there is one, else the one inside the app, and
# the agent is the one inside the app. It must be a Debug build: `--assume-active` is ignored in Release.
# CORNCTL defaults to `swift build`'s cornctl in CornCore (the dev daemon accepts any local client).
# AGENT_LOG keeps a copy of the agent's log (e.g. to see which tier read Safari when Automation for the
# agent is denied: the site must run out the same way).
# Run checks.sh (or xcodebuild) and `swift build --product cornctl` in CornCore first.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
products="${PRODUCTS:-$root/.build/xcode/Build/Products/Debug}"
daemon="$products/corn-controld"
[[ -x "$daemon" ]] || daemon="$products/CornControl.app/Contents/MacOS/corn-controld"
agent="$products/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app"
cornctl="${CORNCTL:-$root/CornCore/.build/debug/cornctl}"
backstop="${BACKSTOP:-on}"
[[ "$backstop" == on || "$backstop" == off ]] || { echo "FAIL: BACKSTOP is on or off, not '$backstop'" >&2; exit 1; }
for f in "$daemon" "$agent/Contents/MacOS/CornControlAgent" "$cornctl"; do
  [[ -x "$f" ]] || { echo "FAIL: missing $f" >&2; exit 1; }
done
work="$(mktemp -d -t corn-control-allowance)"
store="$work/store"
pid=""
# Text identifying the tab the check opened and hasn't closed yet; empty when no test tab is open.
owned=""
site="https://example.com/"
blocked_site="blocked.html?url=https%3A%2F%2Fexample.com"

cleanup() {
  pkill -f "$agent/Contents/MacOS/CornControlAgent" 2>/dev/null || true
  if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  if [[ -n "$owned" && -x "$work/browser-front" ]]; then
    if "$work/browser-front" com.apple.Safari close-if "$owned" >/dev/null; then echo "cleanup: closed the test tab" >&2
    else echo "cleanup: Safari's front tab is not the test tab, left it" >&2; fi
  fi
  pkill -x Calculator 2>/dev/null || true
  if [[ -n "${AGENT_LOG:-}" ]]; then cat "$store/agent-before-restart.log" "$store/agent.log" >"$AGENT_LOG" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- agent log" >&2; cat "$store/agent.log" >&2 || true; echo "--- daemon log" >&2; cat "$work/daemon.out" >&2 || true; exit 1; }
ctl() { "$cornctl" --dev "$store" "$@"; }
alive() { pgrep -x "$1" >/dev/null; }
front() { "$work/browser-front" com.apple.Safari "$@"; }

swiftc -O -o "$work/browser-front" "$root/Agent/Tests/browser-front.swift"
open -a Safari
front url >/dev/null || fail "can't read Safari through Accessibility from this process"

echo "daemon: $daemon"
echo "agent: $agent"
codesign -dv "$agent" 2>&1 | grep -E "^(Identifier|TeamIdentifier|Signature)=" || true
switches=()
[[ "$backstop" == on ]] || switches=(--no-backstop)
"$daemon" --dev "$store" ${switches[@]+"${switches[@]}"} >"$work/daemon.out" 2>&1 &
pid=$!
for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
ctl import --from "$root/Agent/Tests/allowances.json"
if [[ "$backstop" == off ]]; then
  grep -q "test switch: process backstop off" "$store/daemon.log" || fail "the daemon did not take --no-backstop"
  echo "daemon: process backstop off, only the agent closes apps"
else
  echo "daemon: $(grep -oE "backstop: (dev|team-signed) build" "$store/daemon.log" | head -1)"
fi

open -n "$agent" --args --dev "$store" --assume-active
for _ in $(seq 50); do grep -q "policy source updated" "$store/agent.log" 2>/dev/null && break; sleep 0.2; done
grep -q "test switch: the user counts as active" "$store/agent.log" || fail "the agent did not take --assume-active"
out="$(ctl status)"; echo "$out"
grep -q "Example site: allowance, 1 min left" <<<"$out" || fail "Example site should start with 1 min left"
grep -q "Calculator: allowance, 1 min left" <<<"$out" || fail "Calculator should start with 1 min left"

# 1. The site: usable for a while, then the block page.
start=$(date +%s)
owned="example.com"
open -a Safari "$site"
sleep 25
u="$(front url)"
[[ "$u" == "$site"* ]] || fail "Safari shows '$u' 25 s into a 1-minute allowance, not $site"
grep -q "counting allowance of Example site" "$store/agent.log" || fail "the agent is not counting the site"
ctl status | grep -E "Example site: allowance, 1 min left" >/dev/null || fail "status should still show the allowance"
u=""
while (($(date +%s) - start < 100)); do
  u="$(front url)"
  [[ "$u" == *"$blocked_site"* ]] && break
  sleep 0.5
done
took=$(($(date +%s) - start))
[[ "$u" == *"$blocked_site"* ]] || fail "Safari still shows '$u' $took s after opening the site"
echo "site: the block page appeared ${took} s after the site was opened"
((took >= 55)) || fail "the block page appeared after ${took} s, before the minute was used"
# The daemon has the agent's last seconds after its next report (every 5 s).
for _ in $(seq 20); do ctl status >"$work/status"; grep -q "Example site: blocking, allowance used up" "$work/status" && break; sleep 0.5; done
grep -q "Example site: blocking, allowance used up" "$work/status" || fail "status: $(cat "$work/status")"
front close-if "$blocked_site" >/dev/null || fail "could not close the block page tab"
owned=""

# 2. The app: open while the allowance lasts, closed once it is used up.
start=$(date +%s)
open -a Calculator
sleep 25
alive Calculator || fail "Calculator was closed 25 s into its 1-minute allowance"
grep -q "counting allowance of Calculator" "$store/agent.log" || fail "the agent is not counting Calculator"
while (($(date +%s) - start < 100)); do
  alive Calculator || break
  sleep 0.5
done
took=$(($(date +%s) - start))
! alive Calculator || fail "Calculator still runs $took s into its 1-minute allowance"
echo "app: Calculator was closed ${took} s after it was opened"
((took >= 55)) || fail "Calculator was closed after ${took} s, before the minute was used"
# The agent and the daemon's backstop both close it: the daemon learns the use from the agent's 5 s reports
# and may count the allowance as used up a moment before the agent's own tick, then close it first.
closer=""
for _ in $(seq 30); do
  if grep -qE "closing Calculator \(pid [0-9]+\): blocked by Calculator" "$store/agent.log"; then closer=agent; break; fi
  if grep -qE "closing Calculator \(pid [0-9]+, .*\): blocked by Calculator" "$store/daemon.log"; then closer=daemon; break; fi
  sleep 0.1
done
[[ -n "$closer" ]] || fail "neither the agent nor the daemon logged closing Calculator"
echo "app: closed by the $closer"
if [[ "$backstop" == off ]]; then
  [[ "$closer" == agent ]] || fail "the backstop is off, but the $closer closed Calculator"
  ! grep -qE "closing Calculator" "$store/daemon.log" || fail "the daemon closed Calculator with its backstop off"
fi
open -a Calculator
for _ in $(seq 50); do alive Calculator && break; sleep 0.1; done
for _ in $(seq 50); do alive Calculator || break; sleep 0.1; done
! alive Calculator || fail "Calculator stays open after its allowance was used up"
for _ in $(seq 20); do ctl status >"$work/status"; grep -q "Calculator: blocking, allowance used up" "$work/status" && break; sleep 0.5; done
cat "$work/status"
grep -q "Calculator: blocking, allowance used up" "$work/status" || fail "status should show Calculator's allowance used up"
# 4. Notifications: posted once per used-up allowance and listed by the notification centre.
denied=""
if grep -q "notifications not allowed" "$store/agent.log"; then
  [[ "${REQUIRE_NOTIFICATIONS:-}" != 1 ]] || fail "notifications are not allowed for CornControlAgent"
  denied=1
  echo "NOTE: notifications are not allowed for CornControlAgent here; checking the post attempts only" >&2
fi
for name in "Example site" Calculator; do
  grep -q "notice due: $name: allowance used up" "$store/agent.log" || fail "no notice for $name's used-up allowance"
  (($(grep -c "notice due: $name: allowance used up" "$store/agent.log") == 1)) || fail "$name's notice was due twice"
  if [[ -n "$denied" ]]; then
    pattern="notification out/[^ ]+ not posted: .*UNErrorDomain error 1"
  else
    pattern="notification out/[^ ]+ delivered: $name: allowance used up"
  fi
  # The notice's key, from "notice due: … (key)"; the post result is logged under it.
  key="$(grep "notice due: $name: allowance used up" "$store/agent.log" | sed -E 's/.*\((out\/[^)]+)\)$/\1/')"
  for _ in $(seq 20); do grep -E "$pattern" "$store/agent.log" | grep -qF "notification $key " && break; sleep 0.5; done
  grep -E "$pattern" "$store/agent.log" | grep -F "notification $key " || fail "no logged post result for $name's notice ($key)"
done
cp "$store/agent.log" "$store/agent-before-restart.log"
pkill -f "$agent/Contents/MacOS/CornControlAgent"
for _ in $(seq 50); do pgrep -f "$agent/Contents/MacOS/CornControlAgent" >/dev/null || break; sleep 0.1; done
open -n "$agent" --args --dev "$store" --assume-active
for _ in $(seq 50); do grep -q "policy source updated" "$store/agent.log" 2>/dev/null && break; sleep 0.2; done
grep -q "policy source updated" "$store/agent.log" || fail "the restarted agent didn't reach the daemon"
sleep 4
if [[ -n "$denied" ]]; then
  # Nothing was posted, so nothing counts as posted: the restarted agent tries each notice again.
  for name in "Example site" Calculator; do
    grep -q "notice due: $name: allowance used up" "$store/agent.log" || fail "the restarted agent didn't try $name's refused notice again"
  done
  echo "notifications: due once, refused by the system (not allowed), tried again after a restart"
else
  ! grep -q "notice due:" "$store/agent.log" || fail "the restarted agent posted a notice again: $(grep "notice due:" "$store/agent.log")"
  echo "notifications: due once, delivered, not repeated after a restart"
fi
echo "allowance-live: ok (backstop $backstop; Calculator closed by the $closer)"
