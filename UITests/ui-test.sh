#!/usr/bin/env bash
# UI test of CornControl.app against a dev daemon (XCUITest, needs a GUI session with Xcode's automation
# mode allowed): creates, edits and unlocks blocks, switches filters and adds an allowlist entry in the
# app, and checks the result with cornctl. The daemon starts with three synthetic filters whose lists
# come from a local fixture server (127.0.0.1, no internet), and one real stop: the "Apps" block is
# switched on, Calculator launched and closed by the daemon's process backstop, then the block is
# switched off again; the Statistics view shows that stop.
# The sandboxed test runner can't reach the daemon, so this script writes `cornctl status`, `list` and
# `filters` into a feed file every second and the test reads it.
# Takes about 2.5 min (a 1-minute delay unlock). Leaves screenshots of the list, the editor (top, bottom,
# a locked block's stricter-only editor, an unlocked one with Lock again), the list with an unlocked block, the unlock sheets (delay, text, a long hidden challenge), the menu, the app menu, the filters, the
# filter editor, a filter's unlock sheet and the statistics (an opened group, chart tooltips) in OUT (default: a temp dir, printed at the end), next to the
# xcresult.
#
#   UITests/ui-test.sh [OUT]
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
derived="$root/.build/xcode-ui"
products="$derived/Build/Products/Debug"
cornctl="$root/CornCore/.build/debug/cornctl"
work="$(mktemp -d -t corn-control-ui)"
out="${1:-$work/shots}"
store="$work/store"
pid=""
feeder=""
server=""
calculator=""

cleanup() {
  if [[ -n "$feeder" ]]; then kill "$feeder" 2>/dev/null || true; wait "$feeder" 2>/dev/null || true; fi
  if [[ -n "$server" ]]; then kill -TERM "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; fi
  if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  pkill -f "$products/CornControl.app/Contents/MacOS/CornControl" 2>/dev/null || true
  if [[ -n "$calculator" ]]; then pkill -x Calculator 2>/dev/null || true; fi
  if [[ "$out" != "$work/"* ]]; then rm -rf "$work"; fi
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- daemon log" >&2; cat "$work/daemon.out" >&2 || true; exit 1; }

cd "$root"
command -v xcodegen >/dev/null || fail "xcodegen missing"
command -v python3 >/dev/null || fail "python3 is needed for the fixture list server"
xcodegen generate --quiet
# Ad-hoc signed: the UI test runner has to be signed to launch.
xcodebuild -project CornControl.xcodeproj -scheme CornControlUITests -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= -quiet build-for-testing
(cd CornCore && swift build --product cornctl -q)

mkdir -p "$out" "$store" "$work/lists"

# Fixture lists on a free port of 127.0.0.1: 2, 3 and 1 entries.
printf '# synthetic\nbypass-one.example\nbypass-two.example\n' >"$work/lists/protection.txt"
printf '0.0.0.0 ads-one.example\n0.0.0.0 ads-two.example\n0.0.0.0 partner.example\n' >"$work/lists/ads.txt"
printf 'custom-one.example\n' >"$work/lists/custom.txt"
python3 -u -m http.server 0 --bind 127.0.0.1 --directory "$work/lists" >"$work/server.out" 2>&1 &
server=$!
port=""
for _ in $(seq 50); do
  port="$(sed -nE 's/.*port ([0-9]+).*/\1/p' "$work/server.out" | head -1)"
  [[ -n "$port" ]] && break
  sleep 0.1
done
[[ -n "$port" ]] || fail "the fixture list server did not start: $(cat "$work/server.out")"

cat >"$work/filters.json" <<EOF
{
  "version": 1,
  "blocks": [
    {
      "id": "0E6C1D8A-0000-4000-8000-0000000000A1", "name": "Apps", "enabled": false, "mode": "continuous",
      "web": [], "exceptions": [],
      "apps": [{ "bundle": { "id": "com.apple.calculator", "path": "/System/Applications/Calculator.app" } }],
      "segments": [], "continuousBreak": { "none": {} }, "lock": { "none": {} }
    }
  ],
  "filters": [
    {
      "id": "C0C00000-0000-4000-8000-000000000004", "name": "Protection", "enabled": true,
      "sources": [{ "url": "http://127.0.0.1:$port/protection.txt", "format": "domains" }],
      "extraDomains": ["canary.example"],
      "resolver": { "upstream": "fixture-upstream", "bootstrap": ["192.0.2.53"], "safeSearch": true }
    },
    {
      "id": "C0C00000-0000-4000-8000-000000000002", "name": "Ads & trackers", "enabled": false,
      "sources": [{ "url": "http://127.0.0.1:$port/ads.txt", "format": "hosts" }]
    },
    {
      "id": "5E5E0000-0000-4000-8000-0000000000F3", "name": "Custom", "enabled": true,
      "sources": [{ "url": "http://127.0.0.1:$port/custom.txt", "format": "domains" }],
      "lock": { "randomText": { "length": 6, "kind": "characters", "hidden": false, "clearOnError": true } }
    }
  ]
}
EOF

"$products/corn-controld" --dev "$store" >>"$work/daemon.out" 2>&1 &
pid=$!
for _ in $(seq 50); do "$cornctl" --dev "$store" status >/dev/null 2>&1 && break; sleep 0.2; done
"$cornctl" --dev "$store" status >/dev/null || fail "dev daemon did not answer"
"$cornctl" --dev "$store" import --from "$work/filters.json" || fail "the fixture filters were not imported"

# One real stop for the statistics: the daemon's backstop closes Calculator while "Apps" is on. Another
# dev daemon (a second UI test, whose Focus block holds Calculator) could close it first.
pgrep -x Calculator >/dev/null && fail "Calculator is running; quit it first (the statistics need a fresh launch)"
# shellcheck disable=SC2009  # pgrep can't drop the processes of our own store by their arguments
others="$(ps -axo pid=,command= | grep "[c]orn-controld --dev" | grep -vF "$store" | awk '{print $1}' | xargs || true)"
[[ -z "$others" ]] || fail "another dev corn-controld runs (pid $others); its backstop could close Calculator first"
"$cornctl" --dev "$store" enable Apps >/dev/null || fail "the Apps block was not switched on"
calculator=1
open -a Calculator
closed=""
for _ in $(seq 100); do
  if "$cornctl" --dev "$store" stats --days 1 | grep -q "^Apps: 1 stop (0 sites, 1 app)"; then closed=1; break; fi
  sleep 0.1
done
[[ -n "$closed" ]] || fail "the daemon counted no stop of Calculator: $("$cornctl" --dev "$store" stats --days 1)"
"$cornctl" --dev "$store" disable Apps >/dev/null || fail "the Apps block was not switched off"
for _ in $(seq 50); do pgrep -x Calculator >/dev/null || break; sleep 0.1; done
pgrep -x Calculator >/dev/null && fail "Calculator still runs"

feed="$work/cornctl.txt"
while :; do
  { "$cornctl" --dev "$store" status; "$cornctl" --dev "$store" list; "$cornctl" --dev "$store" filters; } >"$feed.tmp" 2>&1 || true
  mv "$feed.tmp" "$feed"
  sleep 1
done &
feeder=$!

rm -rf "$out/ui-test.xcresult"
TEST_RUNNER_CORN_DEV_DIR="$store" TEST_RUNNER_CORNCTL_FEED="$feed" \
  xcodebuild -project CornControl.xcodeproj -scheme CornControlUITests -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
  -resultBundlePath "$out/ui-test.xcresult" -quiet test-without-building \
  || fail "UI test failed (result bundle: $out/ui-test.xcresult)"

# Screenshots: the test's named attachments, out of the result bundle.
xcrun xcresulttool export attachments --path "$out/ui-test.xcresult" --output-path "$work/attachments" >/dev/null
for name in list list-unlocked editor editor-schedule-lock editor-locked editor-unlocked unlock-delay unlock-text unlock-long unlock-hidden menu \
  app-menu filters filter-editor filter-unlock statistics statistics-expanded statistics-tooltip statistics-tooltip-top \
  statistics-tooltip-left statistics-tooltip-right; do
  file="$(jq -r --arg n "$name" '.[].attachments[] | select(.suggestedHumanReadableName | startswith($n + "_")) | .exportedFileName' \
    "$work/attachments/manifest.json" | head -1)"
  [[ -n "$file" ]] || fail "screenshot $name missing"
  cp "$work/attachments/$file" "$out/$name.png"
done

out_status="$("$cornctl" --dev "$store" status)"; echo "$out_status"
grep -q "Focus: blocking" <<<"$out_status" || fail "Focus should be active"
out_filters="$("$cornctl" --dev "$store" filters)"; echo "$out_filters"
grep -q "Ads & trackers: off" <<<"$out_filters" || fail "Ads & trackers should be off"
grep -q "allowlist: partner.example" <<<"$out_filters" || fail "Ads & trackers should allow partner.example"
grep -q "Custom: on" <<<"$out_filters" || fail "Custom should still be on"
out_stats="$("$cornctl" --dev "$store" stats)"; echo "$out_stats"
grep -q "^Apps: 1 stop (0 sites, 1 app)" <<<"$out_stats" || fail "Apps should keep its one stop"
ls "$out"/*.png
echo "ui-test: ok (screenshots in $out)"
