#!/usr/bin/env bash
# Live check that a request to a window of a stalled app gives up within the agent's Accessibility
# timeout (1 s), not the system default (1.5 s for this stalled app on macOS 26, more for others).
# Needs the Accessibility permission for the process running it. `--app-only` shows the old
# behaviour: a timeout on the app element only, which leaves its windows on the default.
#
#   Agent/Tests/ax-timeout/check.sh [--app-only]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
work="$(mktemp -d -t corn-control-ax-timeout)"
stall_pid=""
cleanup() {
  if [[ -n "$stall_pid" ]]; then kill "$stall_pid" 2>/dev/null || true; wait "$stall_pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
swiftc -O -o "$work/stall" "$here/stall.swift"
swiftc -O -parse-as-library -o "$work/probe" "$root/Agent/Sources/AXClient.swift" "$here/probe.swift"
"$work/stall" "$work/ready" 8 &
stall_pid=$!
read -r took err < <("$work/probe" "$stall_pid" "$work/ready" "$@")
echo "request to the stalled window: ${took} s (AXError $err)"
awk -v t="$took" 'BEGIN { exit !(t < 1.3) }' || { echo "FAIL: longer than 1.3 s, so the 1 s timeout did not apply" >&2; exit 1; }
echo "ax-timeout: ok"
