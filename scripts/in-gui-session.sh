#!/usr/bin/env bash
# Runs a command inside the user's GUI (Aqua) launchd session and waits for it. For shells in launchd's
# Background session (ssh, headless agents): their Mach lookups don't reach the dev daemons that the live
# checks bootstrap into gui/$UID, so e.g. `cornctl --dev` can't reach them. Needs a logged-in GUI session.
#
#   scripts/in-gui-session.sh LOG COMMAND [ARGS…]
#
# Runs COMMAND from the current folder with this PATH, writes its output to LOG, prints LOG when it is done
# and exits with the command's status (kept next to LOG in LOG.status while it runs).
set -euo pipefail
(($# >= 2)) || { echo "usage: $0 LOG COMMAND [ARGS…]" >&2; exit 2; }
log="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
shift
status="$log.status"
label="pl.mateusz.corncontrol.in-gui-session.$$"
dir="$(mktemp -d -t corn-control-in-gui-session)"
cleanup() { launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true; rm -rf "$dir" "$status" "$status.tmp"; }
trap cleanup EXIT
# The command and its arguments go to the job as a script, so no quoting reaches the plist.
{
  printf 'cd %q || exit 1\n' "$PWD"
  printf 'export PATH=%q\n' "$PATH"
  printf '%q ' "$@"
  printf '>%q 2>&1\n' "$log"
  printf 'echo "$?" >%q\n' "$status.tmp"
  printf 'mv %q %q\n' "$status.tmp" "$status"
} >"$dir/run.sh"
cat >"$dir/job.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$dir/run.sh</string></array>
  <key>RunAtLoad</key><true/>
</dict></plist>
EOF
: >"$log"
rm -f "$status" "$status.tmp"
launchctl bootstrap "gui/$(id -u)" "$dir/job.plist"
until [[ -s "$status" ]]; do sleep 1; done
cat "$log"
code="$(cat "$status")"
echo "$(basename "$1"): exit $code"
exit "$code"
