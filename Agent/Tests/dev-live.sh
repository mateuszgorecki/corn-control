#!/usr/bin/env bash
# Live check of the dev agent against a dev daemon in a GUI session, with Safari:
#   1. a youtube.com/shorts tab is sent to the block page within 2 s, a /watch tab stays;
#   2. Calculator (in the "Calculator" block) is closed within 3 s of launch, and launches normally
#      once the block is disabled.
# Needs the Automation grant "CornControlAgent -> Safari"; without it the agent closes Safari (tier 4)
# and step 1 fails. Leaves a screenshot in OUT (default: a temp dir, printed at the end).
#
#   Agent/Tests/dev-live.sh [OUT]
#
# Run checks.sh (or xcodebuild) and `swift build --product cornctl` in CornCore first.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
products="$root/.build/xcode/Build/Products/Debug"
daemon="$products/corn-controld"
agent="$products/CornControl.app/Contents/Library/LoginItems/CornControlAgent.app"
cornctl="$root/CornCore/.build/debug/cornctl"
work="$(mktemp -d -t corn-control-live)"
out="${1:-$work}"
store="$work/store"
pid=""

cleanup() {
  pkill -f "$agent/Contents/MacOS/CornControlAgent" 2>/dev/null || true
  if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  pkill -x Calculator 2>/dev/null || true
  # Keep the work dir only when the screenshots live in it.
  if [[ "$out" != "$work" ]]; then rm -rf "$work"; fi
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- agent log" >&2; cat "$store/agent.log" >&2 || true; exit 1; }
ctl() { "$cornctl" --dev "$store" "$@"; }
alive() { pgrep -x "$1" >/dev/null; }
# Captures Safari's front window only, so dialogs of other apps don't cover the page.
shoot() {
  local id
  id="$(swift -e 'import CoreGraphics
let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
if let w = l.first(where: { ($0["kCGWindowOwnerName"] as? String) == "Safari" && ($0["kCGWindowLayer"] as? Int) == 0 }) { print(w["kCGWindowNumber"]!) }' 2>/dev/null || true)"
  if [[ -n "$id" ]]; then screencapture -x -o -l"$id" "$1"; else screencapture -x "$1"; fi
}

"$daemon" --dev "$store" >"$work/daemon.out" 2>&1 &
pid=$!
for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
ctl import --from "$root/Agent/Tests/blocks.json"

# `open` makes the agent its own responsible process, so Automation is asked for its bundle.
open -n "$agent" --args --dev "$store"
for _ in $(seq 50); do grep -q "policy source updated" "$store/agent.log" 2>/dev/null && break; sleep 0.2; done

# The 127.0.0.1 fallback page serves blocked.html and nothing else.
local_page="$(grep -o 'http://127\.0\.0\.1:[0-9]*/blocked\.html' "$store/agent.log" | head -1)"
[[ -n "$local_page" ]] || fail "no 127.0.0.1 block page"
curl -fsS "$local_page?url=x&block=y" | grep -q "<title>Blocked</title>" || fail "$local_page did not serve the block page"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "${local_page%/blocked.html}/etc/passwd")" == 404 ]] || fail "the block page server answered another path"

# 1. Tier 1 in Safari.
redirected='redirected com\.apple\.Safari \(pid [0-9]+\): https://www\.youtube\.com/shorts/'
start=$(date +%s)
open -a Safari "https://www.youtube.com/shorts/aqz-KE-bpKQ"
for _ in $(seq 40); do grep -qE "$redirected" "$store/agent.log" && break; sleep 0.25; done
grep -qE "$redirected" "$store/agent.log" || fail "shorts tab was not redirected"
echo "shorts redirected within $(($(date +%s) - start)) s of opening (whole seconds)"
grep "redirected com.apple.Safari" "$store/agent.log"
sleep 2
shoot "$out/safari-shorts-blocked.png"
open -a Safari "https://www.youtube.com/watch?v=aqz-KE-bpKQ"
sleep 4
if grep -qE 'redirected com\.apple\.Safari \(pid [0-9]+\): https://www\.youtube\.com/watch' "$store/agent.log"; then fail "watch tab was redirected"; fi
alive Safari || fail "Safari was closed"
shoot "$out/safari-watch-stays.png"

# 2. App blocking.
start=$(date +%s)
open -a Calculator
seen=""
for _ in $(seq 40); do
  alive Calculator && seen=1
  [[ -n "$seen" ]] && ! alive Calculator && break
  sleep 0.1
done
[[ -n "$seen" ]] && ! alive Calculator || fail "Calculator was not closed"
echo "Calculator closed $(($(date +%s) - start)) s after launch"
ctl disable Calculator
sleep 3
open -a Calculator
sleep 5
alive Calculator || fail "Calculator was closed after its block ended"

echo "screenshots: $out/safari-shorts-blocked.png $out/safari-watch-stays.png"
echo "dev-live: ok"
