#!/usr/bin/env bash
# Live check of SMAppService registration (GUI session): builds a signed Debug app, copies it to a temp
# folder, launches it without --dev so it registers corn-controld (LaunchDaemon) and CornControlAgent
# (LaunchAgent), and reports each service's state from the app's log: `running` (enabled) or
# `waiting for approval…` (requiresApproval; allowing it needs a click in System Settings → Login Items).
# At the end it unregisters both (`--unregister-services`, Debug builds only: the same
# `ServicesModel.unregisterAll` the app runs once the daemon says it is uninstalled), quits the app and
# removes the copy; if unregistering fails, the script fails and keeps the copy for a retry. Installs nothing by hand: no launchctl, no files in /Library.
#
#   SIGN_IDENTITY=<name or SHA-1> App/Tests/services-live.sh     (default "-": ad-hoc)
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
derived="$root/.build/xcode-services"
identity="${SIGN_IDENTITY:--}"
work="$(mktemp -d -t corn-control-services)"
copy="$work/CornControl.app"
out="$work/app.out"

# Unregistering is part of the check: when it fails, the script fails and keeps the copy, because the
# services can only be unregistered from the bundle they were registered from.
cleanup() {
  local status=$?
  pkill -f "$copy/Contents/MacOS/CornControl" 2>/dev/null || true
  if [[ -x "$copy/Contents/MacOS/CornControl" ]] && ! "$copy/Contents/MacOS/CornControl" --unregister-services; then
    echo "FAIL: unregistering failed; the app stays at $copy, retry with:" >&2
    echo "  \"$copy/Contents/MacOS/CornControl\" --unregister-services && rm -rf \"$work\"" >&2
    exit 1
  fi
  pkill -f "$copy/" 2>/dev/null || true
  rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

cd "$root"
xcodegen generate --quiet
xcodebuild -project CornControl.xcodeproj -scheme CornControl -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" DEVELOPMENT_TEAM= -quiet build
ditto "$derived/Build/Products/Debug/CornControl.app" "$copy"
codesign -dv "$copy" 2>&1 | grep -E '^(Identifier|TeamIdentifier|CodeDirectory)' || true

: >"$out"
open -n --stdout "$out" --stderr "$out" "$copy"
states() { grep -E '^(service|registered|register) (daemon|agent)' "$out" || true; }
for _ in $(seq 30); do
  s="$(states)"
  grep -q '^service daemon: ' <<<"$s" && grep -q '^service agent: ' <<<"$s" && break
  sleep 1
done
sleep 2  # let the registration settle into its final state
s="$(states)"
echo "$s"
daemon="$(grep '^service daemon: ' <<<"$s" | tail -1 || true)"
agent="$(grep '^service agent: ' <<<"$s" | tail -1 || true)"
[[ -n "$daemon" && -n "$agent" ]] || { cat "$out" >&2; fail "the app reported no service states"; }
for line in "$daemon" "$agent"; do
  case "$line" in
    *": running"|*": waiting for approval"*) ;;
    *) fail "not registered: $line" ;;
  esac
done
echo "services-live: ok ($daemon; $agent)"
