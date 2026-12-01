#!/usr/bin/env bash
# Live check of the dev agent against a dev daemon in a GUI session, with Safari:
#   1. tier 1 (Apple Events): Safari shows the block page within 2 s of opening a youtube.com/shorts
#      tab, and a /watch tab stays on /watch;
#   2. Calculator (in the "Calculator" block) is closed within 3 s of launch, and launches normally
#      once the block is disabled;
#   3. tier 2 (Accessibility): the agent restarted with the test switch `--tier2 com.apple.Safari`
#      does the same through the address bar.
# What Safari shows is read through Accessibility by Agent/Tests/safari-front.swift, so the process
# running this check needs the Accessibility permission too. Every tab the check opens is closed again,
# also when an assertion fails: the EXIT trap closes Safari's front tab if it still shows the video the
# check opened (tabs that were open before are never touched).
# Needs the grants "CornControlAgent -> Safari" (Automation) and Accessibility for CornControlAgent;
# without them the agent closes Safari (tier 4) and steps 1 or 3 fail. Steps 1 and 3 need a real Short
# (YouTube sends other IDs from /shorts/ to /watch at once; set SHORT_ID to another one if this one is
# gone) and YouTube's consent page already answered in Safari.
# Leaves screenshots in OUT (default: a temp dir, printed at the end).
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
mkdir -p "$out"
store="$work/store"
short="${SHORT_ID:-t3jNQlXaEz8}"
pid=""
# The video ID in the tab the check opened and hasn't closed yet; empty when no test tab is open.
owned=""

cleanup() {
  pkill -f "$agent/Contents/MacOS/CornControlAgent" 2>/dev/null || true
  if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  if [[ -n "$owned" && -x "$work/safari-front" ]]; then
    if "$work/safari-front" close-if "$owned" >/dev/null; then echo "cleanup: closed the test tab ($owned)" >&2
    else echo "cleanup: Safari's front tab is not the test tab ($owned), left it" >&2; fi
  fi
  pkill -x Calculator 2>/dev/null || true
  # Keep the work dir only when the screenshots live in it.
  if [[ "$out" != "$work" ]]; then rm -rf "$work"; fi
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- agent log" >&2; cat "$store/agent.log" >&2 || true; exit 1; }
ctl() { "$cornctl" --dev "$store" "$@"; }
alive() { pgrep -x "$1" >/dev/null; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
front() { "$work/safari-front" "$@"; }
watch_id="aqz-KE-bpKQ"
watch_url="https://www.youtube.com/watch?v=$watch_id"
blocked_short="blocked.html?url=https%3A%2F%2Fwww.youtube.com%2Fshorts%2F$short"

# Opens the Short; Safari must show the block page for it within 2 s, logged by the agent via TIER.
check_short() {
  local tier="$1" shot="$2" u="" took start pattern
  start=$(now_ms)
  owned="$short"
  open -a Safari "https://www.youtube.com/shorts/$short"
  while (($(now_ms) - start < 5000)); do
    u="$(front url)"
    [[ "$u" == *"$blocked_short"* ]] && break
    sleep 0.05
  done
  took=$(($(now_ms) - start))
  [[ "$u" == *"$blocked_short"* ]] || fail "$tier: Safari shows '$u', not the block page, 5 s after opening the Short (consent page not answered, or $short is no Short?)"
  [[ "$u" =~ ^(file://.*/CornControlAgent\.app/Contents/Resources/blocked\.html|http://127\.0\.0\.1:[0-9]+/blocked\.html)\?url= ]] || fail "$tier: unexpected page $u"
  echo "$tier: Safari showed the block page ${took} ms after the Short was opened"
  ((took <= 2000)) || fail "$tier took ${took} ms (more than 2 s)"
  pattern="redirected com\.apple\.Safari \(pid [0-9]+\) via $tier: https://www\.youtube\.com/shorts/$short"
  for _ in $(seq 30); do grep -qE "$pattern" "$store/agent.log" && break; sleep 0.1; done
  grep -E "$pattern" "$store/agent.log" || fail "the block page was not reached via $tier"
  sleep 1
  shoot "$out/$shot"
  front close-if "$blocked_short" >/dev/null || fail "could not close the block page tab"
  owned=""
}

# Opens the watch page; after 4 s Safari must still show it.
check_watch() {
  local tier="$1" shot="$2" u
  owned="$watch_id"
  open -a Safari "$watch_url"
  sleep 4
  u="$(front url)"
  [[ "$u" == "$watch_url"* ]] || fail "$tier: Safari shows '$u' instead of the watch page"
  if grep -qE "via $tier: https://www\.youtube\.com/watch" "$store/agent.log"; then fail "$tier redirected or closed the watch tab"; fi
  alive Safari || fail "Safari was closed on $tier"
  shoot "$out/$shot"
  front close-if "$watch_url" >/dev/null || fail "could not close the watch tab"
  owned=""
}
# Captures Safari's front window only, so dialogs of other apps don't cover the page.
shoot() {
  local id
  id="$(swift -e 'import CoreGraphics
let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
if let w = l.first(where: { ($0["kCGWindowOwnerName"] as? String) == "Safari" && ($0["kCGWindowLayer"] as? Int) == 0 }) { print(w["kCGWindowNumber"]!) }' 2>/dev/null || true)"
  if [[ -n "$id" ]]; then screencapture -x -o -l"$id" "$1"; else screencapture -x "$1"; fi
}

swiftc -O -o "$work/safari-front" "$root/Agent/Tests/safari-front.swift"
open -a Safari
front url >/dev/null || fail "can't read Safari through Accessibility from this process"

"$daemon" --dev "$store" >"$work/daemon.out" 2>&1 &
pid=$!
for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
ctl import --from "$root/Agent/Tests/blocks.json"

# `open` makes the agent its own responsible process, so Automation is asked for its bundle.
start_agent() {
  open -n "$agent" --args --dev "$store" "$@"
  for _ in $(seq 50); do grep -q "policy source updated" "$store/agent.log" 2>/dev/null && break; sleep 0.2; done
}
start_agent

# The 127.0.0.1 fallback page serves blocked.html and nothing else.
local_page="$(grep -o 'http://127\.0\.0\.1:[0-9]*/blocked\.html' "$store/agent.log" | head -1)"
[[ -n "$local_page" ]] || fail "no 127.0.0.1 block page"
curl -fsS "$local_page?url=x&block=y" | grep -q "<title>Blocked</title>" || fail "$local_page did not serve the block page"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "${local_page%/blocked.html}/etc/passwd")" == 404 ]] || fail "the block page server answered another path"

# 1. Tier 1 in Safari.
check_short "tier 1" safari-shorts-blocked.png
check_watch "tier 1" safari-watch-stays.png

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

# 3. Tier 2 in Safari, forced by the test switch.
pkill -f "$agent/Contents/MacOS/CornControlAgent" 2>/dev/null || true
for _ in $(seq 25); do pgrep -f "$agent/Contents/MacOS/CornControlAgent" >/dev/null || break; sleep 0.2; done
: >"$store/agent.log"
start_agent --tier2 com.apple.Safari
open -a Safari  # make Safari's window the focused one before the poll starts
for _ in $(seq 20); do grep -q "com.apple.Safari (pid [0-9]*) uses tier 2" "$store/agent.log" && break; sleep 0.25; done
grep -q "Accessibility allowed" "$store/agent.log" || fail "Accessibility is not allowed for $agent"
grep -q "com.apple.Safari (pid [0-9]*) uses tier 2" "$store/agent.log" || fail "Safari is not on tier 2"
check_short "tier 2" safari-tier2-shorts-blocked.png
check_watch "tier 2" safari-tier2-watch-stays.png

echo "screenshots: $out/safari-shorts-blocked.png $out/safari-watch-stays.png $out/safari-tier2-shorts-blocked.png $out/safari-tier2-watch-stays.png"
echo "dev-live: ok"
