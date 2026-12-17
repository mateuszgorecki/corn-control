#!/usr/bin/env bash
# Live check of the dev agent against a dev daemon in a GUI session, in every browser installed:
#   1. each browser on the tier it picks itself — Safari and Chrome on tier 1 (Apple Events), Firefox
#      and Zen on tier 2 (Accessibility): a youtube.com/shorts tab shows the block page within 2 s of
#      being opened, and a /watch tab stays on /watch;
#      for the browsers on tier 1, what the front tab URL getter answers on a loaded page and on a new
#      blank tab (from the agent's log); a loaded page must answer with its URL;
#   2. Calculator (in the "Calculator" block) is closed within 3 s of launch, and launches normally
#      once the block is disabled;
#   3. Safari on tier 2, forced by the agent's test switch `--tier2 com.apple.Safari`.
# Yab (dev.serafim.fast) runs in 1. on whatever tier the agent picks for it; the tier and every line the
# agent logs about Yab (tier, redirects, held-back readings) are printed. Its checks:
#   a. a youtube.com/shorts tab shows the block page within 2 s of being opened;
#   b. in that same tab, ⌘L, `youtube.com` and Return (keys sent by browser-front): youtube.com's home
#      page loads within 10 s and stays for 10 s, no block page and no redirect logged; a /watch tab stays;
#   c. Yab is never closed during the run (same pid at the end, no "closing browser" line for it).
# Safari is required; Chrome, Firefox, Zen and Yab are checked when they are in /Applications or
# ~/Applications (each skipped one is printed). LIVE_BROWSERS="safari yab" limits the run to some of them.
# What a browser shows is read through Accessibility by Agent/Tests/browser-front.swift, so the process
# running this check needs the Accessibility permission too. Every tab the check opens carries a
# fragment unique to the run (#cornlive…), and only tabs carrying it are ever closed: by the check
# itself, and by the EXIT trap when an assertion fails, which visits every tab of that browser's front
# window to find them (tabs that were open before are never closed).
# Needs Accessibility for CornControlAgent and the Automation grants "CornControlAgent -> Safari" and
# "-> Google Chrome"; without them the agent falls back to another tier and the check fails
# (ALLOW_TIER_FALLBACK=1 checks a browser whose Automation is denied on tier 2 instead, with a warning,
# which is no proof of its tier 1). Needs a
# real Short (YouTube sends other IDs from /shorts/ to /watch at once; set SHORT_ID to another one if
# this one is gone), each browser past its first-run screens and YouTube's consent page answered in it.
# Leaves screenshots in OUT (default: a temp dir, printed at the end).
#
#   Agent/Tests/dev-live.sh [OUT]
#   LIVE_BROWSERS=yab Agent/Tests/dev-live.sh [OUT]    Safari's tier 2 step and Calculator still run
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
# The fragment every test tab of this run carries; `owned` is the bundle ID and fragment of the test tab
# that is open now ("" when none is).
mark="cornlive$$x$RANDOM"
serial=0
owned=""
shots=()

cleanup() {
  pkill -f "$agent/Contents/MacOS/CornControlAgent" 2>/dev/null || true
  if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  if [[ -n "$owned" && -x "$work/browser-front" ]]; then
    echo "cleanup: ${owned% *}: $("$work/browser-front" ${owned% *} close-marked "$mark") of this run" >&2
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
front() { "$work/browser-front" "$@"; }
watch_id="aqz-KE-bpKQ"

# name, app, bundle ID, process name (for `alive`), the tier it should pick itself, the blocked page.
# Chrome gets a page of the test-only "Live page" block instead of the Short: a Chrome policy of the
# legacy DNS installer blocks youtube.com/shorts inside Chrome, so the agent never sees the Short there.
all=(
  "safari|Safari|com.apple.Safari|Safari|tier 1|short"
  "chrome|Google Chrome|com.google.Chrome|Google Chrome|tier 1|live-page"
  "firefox|Firefox|org.mozilla.firefox|firefox|tier 2|short"
  "zen|Zen|app.zen-browser.zen|zen|tier 2|short"
  "yab|Yab|dev.serafim.fast|yab|any|short"
)
# The URL of a blocked page kind, and how it shows up inside the block page's URL.
page_url() { if [[ "$1" == short ]]; then echo "https://www.youtube.com/shorts/$short"; else echo "https://example.com/cornlive-blocked"; fi; }
page_quoted() { page_url "$1" | sed -e 's/:/%3A/g' -e 's#/#%2F#g'; }
wanted="${LIVE_BROWSERS:-safari chrome firefox zen yab}"
yab_pid=""
# Where app $1 is installed: /Applications, else ~/Applications ("" when in neither). `open -a` gets
# this path, so a copy of the same name elsewhere is never the one launched.
path_of() {
  local d
  for d in /Applications "$HOME/Applications"; do [[ -d "$d/$1.app" ]] && { echo "$d/$1.app"; return; }; done
  echo ""
}

# Takes the next fragment of this run for a tab of bundle $1: sets `tag` and `owned`.
own() {
  serial=$((serial + 1))
  tag="$mark$serial"
  owned="$1 $tag"
}

# Waits until the agent settled on a tier for `bundle` and sets `tier` to it; another tier than `want`
# ("any": whichever it picks) fails, unless ALLOW_TIER_FALLBACK=1 and the browser fell from tier 1 to
# tier 2 for want of Automation.
await_tier() {
  local bundle="$1" want="$2" line pattern
  pattern="${bundle//./\\.} \(pid [0-9]+\) uses tier"
  for _ in $(seq 40); do grep -qE "$pattern" "$store/agent.log" && break; sleep 0.25; done
  sleep 1.5  # a tier 1 refusal comes back with the first scan
  line="$(grep -E "$pattern" "$store/agent.log" | tail -1)"
  tier="$(grep -oE "uses tier [0-9]" <<<"$line" | cut -c6-)"
  [[ "$tier" == "$want" || ("$want" == any && -n "$tier") ]] && return
  if [[ "$want" == "tier 1" && "$tier" == "tier 2" && "$line" == *"Automation denied"* && "${ALLOW_TIER_FALLBACK:-}" == 1 ]]; then
    echo "WARN: $bundle has no Automation grant for CornControlAgent, so tier 1 is NOT checked; checking tier 2 instead" >&2
    return
  fi
  fail "$bundle is not on $want: ${line:-no tier logged}"
}

# Opens a blocked page (the Short, or the live page); the browser must show the block page for it
# within 2 s, logged by the agent via TIER. With KEEP (6th argument) the block page's tab stays open
# and `owned` keeps naming it.
check_short() {
  local name="$1" app="$2" bundle="$3" tier="$4" kind="${5:-short}" keep="${6:-}" u="" took start pattern url tag blocked_short page shown
  page="$(page_url "$kind")"
  blocked_short="blocked.html?url=$(page_quoted "$kind")"
  own "$bundle"
  url="$page#$tag"
  start=$(now_ms)
  open -a "$(path_of "$app")" "$url"
  while (($(now_ms) - start < 5000)); do
    u="$(front "$bundle" url)"
    [[ "$u" == *"$blocked_short"*"$tag"* ]] && break
    sleep 0.05
  done
  took=$(($(now_ms) - start))
  [[ "$u" == *"$blocked_short"*"$tag"* ]] || fail "$name $tier: shows '$u', not the block page, 5 s after opening $page (consent page not answered, or $short is no Short?)"
  [[ "$u" =~ ^(file://.*/CornControlAgent\.app/Contents/Resources/blocked\.html|http://127\.0\.0\.1:[0-9]+/blocked\.html)\?url= ]] || fail "$name $tier: unexpected page $u"
  echo "$name $tier: showed the block page ${took} ms after $page was opened (${u%%\?*})"
  ((took <= 2000)) || fail "$name $tier took ${took} ms (more than 2 s)"
  # The log names host and path only (no scheme, `www.`, query or fragment).
  shown="${page#https://}"
  shown="${shown#www.}"
  pattern="redirected ${bundle//./\\.} \(pid [0-9]+\) via $tier: ${shown//./\\.} by rule "
  for _ in $(seq 30); do grep -qE "$pattern" "$store/agent.log" && break; sleep 0.1; done
  grep -E "$pattern" "$store/agent.log" || fail "$name: the block page was not reached via $tier"
  sleep 1
  shoot "$app" "$out/$name-${tier// /}-blocked.png"
  [[ -n "$keep" ]] && return
  front "$bundle" close-if "$tag" >/dev/null || fail "$name: could not close the block page tab"
  owned=""
}

# The case reported in Yab: in the tab check_short kept open on the block page of a Short, ⌘L,
# `youtube.com` and Return. youtube.com's home page must load within 10 s and stay 10 s, with no
# redirect or closed tab logged for the browser meanwhile. The tab then loses its marker, so it is sent
# back to a marked page before it is closed (a failure on the way leaves it open).
check_typed_home() {
  local name="$1" app="$2" bundle="$3" tier="$4" u="" start lines tag="${owned#* }"
  local home='^https://(www\.)?youtube\.com/?([?#].*)?$'
  lines=$(wc -l <"$store/agent.log")
  front "$bundle" type youtube.com || fail "$name: could not type youtube.com into the bar"
  start=$(now_ms)
  while (($(now_ms) - start < 10000)); do
    u="$(front "$bundle" url)"
    [[ "$u" =~ $home ]] && break
    sleep 0.1
  done
  [[ "$u" =~ $home ]] || fail "$name $tier: shows '$u', not youtube.com's home page, 10 s after youtube.com was typed in the block page's tab"
  echo "$name $tier: youtube.com's home page loaded $(($(now_ms) - start)) ms after youtube.com was typed in the block page's tab"
  start=$(now_ms)
  while (($(now_ms) - start < 10000)); do
    u="$(front "$bundle" url)"
    # An empty reading is no answer (Accessibility mid-update); anything else must still be the home page.
    [[ -z "$u" || "$u" =~ $home ]] || fail "$name $tier: youtube.com's home page turned into '$u' $(($(now_ms) - start)) ms after it loaded"
    sleep 0.25
  done
  if tail -n +$((lines + 1)) "$store/agent.log" | grep -E "(redirected|closed a tab of) ${bundle//./\\.} "; then
    fail "$name: $tier redirected or closed a tab after youtube.com was typed"
  fi
  echo "$name $tier: youtube.com's home page stayed 10 s, no redirect logged"
  shoot "$app" "$out/$name-${tier// /}-home-stays.png"
  front "$bundle" type "https://example.com/#$tag" || fail "$name: could not type into the bar"
  for _ in $(seq 40); do [[ "$(front "$bundle" url)" == *"$tag" ]] && break; sleep 0.25; done
  front "$bundle" close-if "$tag" >/dev/null || fail "$name: could not close the typed-in tab"
  owned=""
}

# Every line the agent logged about Yab (its pid is in the held-back lines, its bundle ID elsewhere).
yab_log() {
  grep -E "dev\.serafim\.fast|pid $yab_pid " "$store/agent.log" | sed 's/^/yab log: /' || echo "yab log: (none)"
}

# Yab was never closed: the pid from before the agent started still runs, and no tier 4 closing is logged.
yab_kept() {
  [[ -z "$yab_pid" ]] && return
  kill -0 "$yab_pid" 2>/dev/null || { yab_log; fail "Yab (pid $yab_pid) was closed during the run ($1)"; }
  if grep -E "closing browser dev\.serafim\.fast" "$store/agent.log"; then fail "the agent closed Yab ($1)"; fi
}

# Opens the watch page; 3 s after it loaded (10 s at most) the browser must still show it.
check_watch() {
  local name="$1" app="$2" bundle="$3" tier="$4" process="$5" u url tag
  own "$bundle"
  url="https://www.youtube.com/watch?v=$watch_id#$tag"
  open -a "$(path_of "$app")" "$url"
  for _ in $(seq 40); do
    u="$(front "$bundle" url)"
    [[ "$u" == "https://www.youtube.com/watch?v=$watch_id"*"$tag" ]] && break
    sleep 0.25
  done
  sleep 3
  u="$(front "$bundle" url)"
  [[ "$u" == "https://www.youtube.com/watch?v=$watch_id"*"$tag" ]] || fail "$name $tier: shows '$u' instead of the watch page"
  if grep -qE "${bundle//./\\.} \(pid [0-9]+\) via $tier: https://www\.youtube\.com/watch" "$store/agent.log"; then fail "$name: $tier redirected or closed the watch tab"; fi
  alive "$process" || fail "$name was closed on $tier"
  shoot "$app" "$out/$name-${tier// /}-watch-stays.png"
  front "$bundle" close-if "$tag" >/dev/null || fail "$name: could not close the watch tab"
  owned=""
}

# The kind of answer the agent last logged for `bundle`'s tier 1 front tab URL getter.
last_answer() {
  grep -E "${1//./\\.} \(pid [0-9]+\) tier 1 front tab URL: " "$store/agent.log" | tail -1 | sed -E 's/.*tier 1 front tab URL: //'
}

# Tier 1's URL getter on a loaded page and on a new blank tab. Only the kind of change is logged, so
# the last line after a few scans is the current answer. A loaded page that answers like an empty tab
# ("no such object", -1728/-1719) fails: FrontTab would take it for an empty tab.
probe_getter() {
  local name="$1" app="$2" bundle="$3" tag loaded blank before u
  own "$bundle"
  open -a "$(path_of "$app")" "https://example.com/#$tag"
  for _ in $(seq 40); do [[ "$(front "$bundle" url)" == *"$tag" ]] && break; sleep 0.25; done
  sleep 2.5
  loaded="$(last_answer "$bundle")"
  front "$bundle" close-if "$tag" >/dev/null || fail "$name: could not close the probe tab"
  owned=""
  before="$(front "$bundle" new-tab)" || fail "$name: could not open a new tab"
  sleep 2.5
  blank="$(last_answer "$bundle")"
  u="$(front "$bundle" url)"
  # The new tab carries no marker: close it only while it is the extra, front tab and shows no page.
  if [[ "$(front "$bundle" tabs)" == $((before + 1)) && ! "$u" =~ ^(https?|file): ]]; then
    front "$bundle" close-front >/dev/null || fail "$name: could not close the new tab"
  else
    fail "$name: the new tab is not in front (front shows '$u'), left it"
  fi
  echo "$name tier 1 URL getter: loaded page -> $loaded; new blank tab -> $blank"
  [[ "$loaded" == "a https: URL" ]] || fail "$name: a loaded page answered '$loaded' instead of its URL"
}

# Captures the browser's front window only, so dialogs of other apps don't cover the page.
shoot() {
  local id
  id="$(swift -e 'import CoreGraphics
let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
if let w = l.first(where: { ($0["kCGWindowOwnerName"] as? String) == CommandLine.arguments[1] && ($0["kCGWindowLayer"] as? Int) == 0 }) { print(w["kCGWindowNumber"]!) }' "$1" 2>/dev/null || true)"
  if [[ -n "$id" ]]; then screencapture -x -o -l"$id" "$2"; else screencapture -x "$2"; fi
  shots+=("$2")
}

swiftc -O -o "$work/browser-front" "$root/Agent/Tests/browser-front.swift"
browsers=()
for b in "${all[@]}"; do
  IFS='|' read -r name app _ _ _ _ <<<"$b"
  [[ " $wanted " == *" $name "* ]] || continue
  if [[ -z "$(path_of "$app")" ]]; then
    [[ "$name" == safari ]] && fail "Safari is not installed"
    echo "skipped: $app is in neither /Applications nor ~/Applications"
    continue
  fi
  browsers+=("$b")
done
for b in "${browsers[@]}"; do
  IFS='|' read -r name app bundle process _ _ <<<"$b"
  open -a "$(path_of "$app")"
  for _ in $(seq 40); do [[ -n "$(front "$bundle" url 2>/dev/null; front "$bundle" bar 2>/dev/null)" ]] && break; sleep 0.25; done
  front "$bundle" tabs >/dev/null || fail "can't read $app through Accessibility from this process"
  if [[ "$name" == yab ]]; then
    yab_pid="$(pgrep -x "$process" | head -1)"
    [[ -n "$yab_pid" ]] || fail "Yab does not run after open -a $(path_of "$app")"
    echo "yab: $(path_of "$app"), pid $yab_pid"
  fi
done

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
grep -q "Accessibility allowed" "$store/agent.log" || fail "Accessibility is not allowed for $agent"

# The 127.0.0.1 fallback page serves blocked.html and nothing else.
local_page="$(grep -o 'http://127\.0\.0\.1:[0-9]*/blocked\.html' "$store/agent.log" | head -1)"
[[ -n "$local_page" ]] || fail "no 127.0.0.1 block page"
curl -fsS "$local_page?url=x&block=y" | grep -q "<title>Blocked</title>" || fail "$local_page did not serve the block page"
[[ "$(curl -s -o /dev/null -w '%{http_code}' "${local_page%/blocked.html}/etc/passwd")" == 404 ]] || fail "the block page server answered another path"

# 1. Each browser on the tier it picks.
for b in "${browsers[@]}"; do
  IFS='|' read -r name app bundle process tier kind <<<"$b"
  open -a "$(path_of "$app")"  # make its window the focused one before the poll reads it
  await_tier "$bundle" "$tier"
  if [[ "$name" == yab ]]; then
    echo "yab: the agent picked $(grep -oE "dev\.serafim\.fast \(pid [0-9]+\) uses tier.*" "$store/agent.log" | tail -1 | sed -E 's/.*uses //')"
    check_short "$name" "$app" "$bundle" "$tier" "$kind" keep
    check_typed_home "$name" "$app" "$bundle" "$tier"
    check_watch "$name" "$app" "$bundle" "$tier" "$process"
    [[ "$tier" == "tier 1" ]] && echo "yab tier 1 URL getter: last answer $(last_answer "$bundle")"
    yab_kept "after its checks"
    yab_log
    continue
  fi
  check_short "$name" "$app" "$bundle" "$tier" "$kind"
  check_watch "$name" "$app" "$bundle" "$tier" "$process"
  if [[ "$tier" == "tier 1" ]]; then probe_getter "$name" "$app" "$bundle"
  else echo "$name: no tier 1 URL getter ($(grep -oE "${bundle//./\\.} \(pid [0-9]+\) uses $tier.*" "$store/agent.log" | tail -1 | sed -E 's/.*uses //'))"; fi
done
grep -E "refused (file|http) block page" "$store/agent.log" || echo "no browser refused the file:// block page"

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
if [[ " $wanted " == *" safari "* ]]; then
  pkill -f "$agent/Contents/MacOS/CornControlAgent" 2>/dev/null || true
  for _ in $(seq 25); do pgrep -f "$agent/Contents/MacOS/CornControlAgent" >/dev/null || break; sleep 0.2; done
  : >"$store/agent.log"
  start_agent --tier2 com.apple.Safari
  open -a Safari  # make Safari's window the focused one before the poll starts
  await_tier com.apple.Safari "tier 2"
  check_short safari Safari com.apple.Safari "tier 2"
  check_watch safari Safari com.apple.Safari "tier 2" Safari
fi

yab_kept "at the end of the run"
echo "screenshots: ${shots[*]}"
echo "dev-live: ok"
