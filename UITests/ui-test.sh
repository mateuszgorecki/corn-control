#!/usr/bin/env bash
# UI test of CornControl.app against a dev daemon (XCUITest, needs a GUI session with Xcode's automation
# mode allowed): creates, edits and unlocks blocks in the app and checks the result with cornctl.
# The sandboxed test runner can't reach the daemon, so this script writes `cornctl status` and `list`
# into a feed file every second and the test reads it.
# Takes about 2 min (a 1-minute delay unlock). Leaves screenshots of the list, the editor (top, bottom,
# a refused save), the unlock sheets (delay, text, a long hidden challenge) and the menu in OUT
# (default: a temp dir, printed at the end), next to the xcresult.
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

cleanup() {
  if [[ -n "$feeder" ]]; then kill "$feeder" 2>/dev/null || true; wait "$feeder" 2>/dev/null || true; fi
  if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  pkill -f "$products/CornControl.app/Contents/MacOS/CornControl" 2>/dev/null || true
  if [[ "$out" != "$work/"* ]]; then rm -rf "$work"; fi
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- daemon log" >&2; cat "$work/daemon.out" >&2 || true; exit 1; }

cd "$root"
command -v xcodegen >/dev/null || fail "xcodegen missing"
xcodegen generate --quiet
# Ad-hoc signed: the UI test runner has to be signed to launch.
xcodebuild -project CornControl.xcodeproj -scheme CornControlUITests -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= -quiet build-for-testing
(cd CornCore && swift build --product cornctl -q)

mkdir -p "$out" "$store"
"$products/corn-controld" --dev "$store" >>"$work/daemon.out" 2>&1 &
pid=$!
for _ in $(seq 50); do "$cornctl" --dev "$store" status >/dev/null 2>&1 && break; sleep 0.2; done
"$cornctl" --dev "$store" status >/dev/null || fail "dev daemon did not answer"

feed="$work/cornctl.txt"
while :; do
  { "$cornctl" --dev "$store" status; "$cornctl" --dev "$store" list; } >"$feed.tmp" 2>&1 || true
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
for name in list editor editor-schedule-lock editor-refused unlock-delay unlock-text unlock-long unlock-hidden menu; do
  file="$(jq -r --arg n "$name" '.[].attachments[] | select(.suggestedHumanReadableName | startswith($n + "_")) | .exportedFileName' \
    "$work/attachments/manifest.json" | head -1)"
  [[ -n "$file" ]] || fail "screenshot $name missing"
  cp "$work/attachments/$file" "$out/$name.png"
done

out_status="$("$cornctl" --dev "$store" status)"; echo "$out_status"
grep -q "Focus: blocking" <<<"$out_status" || fail "Focus should be active"
ls "$out"/*.png
echo "ui-test: ok (screenshots in $out)"
