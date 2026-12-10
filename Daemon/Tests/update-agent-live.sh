#!/usr/bin/env bash
# Live check of a daemon swap (an update) while the agent runs and a block with paths is on: the running agent
# keeps reporting to the new daemon, so the new daemon never calls it silent and never closes browsers.
# The dev daemon runs from a copy with `--watch-binary` under the dev launcher's KeepAlive job, the agent as a
# launchd job of this user (`--dev`), and a fake browser (a bundle with a Gecko engine file around a small
# compiled program; a copy of /bin/sleep is killed at launch by recent macOS) stands for an open browser.
# It checks that:
#   1. the daemon says at its start how long it waits for the agent, and the agent connects and reports (the
#      daemon logs the agent's version);
#   2. after the daemon's executable is replaced, the new daemon says it waits for the agent and logs the
#      agent's version (its first report) within REPORT_LIMIT seconds (default 10) of serving, from the same
#      agent process;
#   3. for SILENCE_WATCH seconds (default 75, longer than the silence limit) after the swap the new daemon never
#      says the agent is silent and closes no browser.
# Only the daemon under test's log decides: another corn-controld of this user (a dev daemon of another
# checkout) may close the fake browser on its own; the script says so when it happens.
# Needs a GUI session (as backstop-live.sh). Takes about 2 minutes. KEEP=1 keeps the work folder.
#
#   [PRODUCTS=dir] Daemon/Tests/update-agent-live.sh [CORN_CONTROLD] [CORNCTL]
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
products="${PRODUCTS:-$root/.build/xcode/Build/Products/Debug}"
app="$products/CornControl.app"
daemon="$products/corn-controld"
[[ -x "$daemon" ]] || daemon="$app/Contents/MacOS/corn-controld"
daemon="${1:-$daemon}"
cornctl="${2:-${CORNCTL:-$root/CornCore/.build/debug/cornctl}}"
agent="$app/Contents/Library/LoginItems/CornControlAgent.app/Contents/MacOS/CornControlAgent"
report_limit="${REPORT_LIMIT:-10}"
watch="${SILENCE_WATCH:-75}"
[[ -x "$daemon" && -x "$cornctl" && -x "$agent" ]] || { echo "FAIL: no daemon, cornctl or agent in $products" >&2; exit 1; }
work="$(cd "$(mktemp -d -t corn-control-update-agent)" && pwd -P)"
tag="${work##*/}"
store="$work/store"
pid=""
fake=""
agent_label="corn-control-update-agent.$tag"
stop_agent() { launchctl bootout "gui/$(id -u)/$agent_label" 2>/dev/null || true; }
stop() { if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi; }
cleanup() {
  stop_agent
  stop
  if [[ -n "$fake" ]]; then kill "$fake" 2>/dev/null || true; fi
  pkill -f "$tag/" 2>/dev/null || true
  if [[ -n "${KEEP:-}" ]]; then echo "work folder kept: $work"; else rm -rf "$work"; fi
}
trap cleanup EXIT
fail() {
  echo "FAIL: $*" >&2
  echo "--- daemon log" >&2; cat "$work/daemon.out" >&2 || true
  echo "--- agent log" >&2; cat "$store/agent.log" >&2 || true
  exit 1
}
ctl() { "$cornctl" --dev "$store" "$@"; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
count() { grep -c "$1" "$work/daemon.out" || true; }
agent_pid() { launchctl print "gui/$(id -u)/$agent_label" | sed -n 's/^[[:space:]]*pid = //p'; }

mkdir -p "$store" "$work/bin"
cp "$daemon" "$work/bin/corn-controld"
"$work/bin/corn-controld" --dev "$store" --watch-binary >>"$work/daemon.out" 2>&1 &
pid=$!
for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
ctl import --from "$root/Daemon/Tests/backstop-browsers.json" >/dev/null || fail "import refused"
ctl enable "Video paths" >/dev/null

browser="$work/browser/Fake Browser.app"
mkdir -p "$browser/Contents/MacOS"
printf '#include <unistd.h>\nint main(void) { for (;;) pause(); }\n' | cc -x c - -o "$browser/Contents/MacOS/fake-browser"
: >"$browser/Contents/MacOS/XUL"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string org.example.fake-browser" "$browser/Contents/Info.plist" >/dev/null
cat >"$work/agent.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$agent_label</string>
  <key>ProgramArguments</key><array><string>$agent</string><string>--dev</string><string>$store</string></array>
  <key>KeepAlive</key><true/>
  <key>RunAtLoad</key><true/>
</dict></plist>
EOF
launchctl bootstrap "gui/$(id -u)" "$work/agent.plist" || fail "can't start the agent as a launchd job"

echo "1. the daemon waits for the agent; the agent connects and reports"
[[ "$(count "daemon just started: waiting for the agent until")" == 1 ]] || fail "the daemon did not say how long it waits for the agent"
for _ in $(seq 100); do [[ "$(count "the agent runs")" -ge 1 ]] && break; sleep 0.2; done
[[ "$(count "the agent runs")" -ge 1 ]] || fail "the daemon never logged the agent's version (no report arrived)"
first_agent="$(agent_pid)"
echo "   agent pid $first_agent: $(grep -m1 "the agent runs" "$work/daemon.out")"
"$browser/Contents/MacOS/fake-browser" &
fake=$!

echo "2. the daemon's executable is replaced; the agent reports to the new daemon within $report_limit s"
# launchd starts a job again no sooner than 10 s after its last start (ThrottleInterval).
sleep 11
served="$(count "corn-controld serving")"
reports="$(count "the agent runs")"
cp "$daemon" "$work/bin/corn-controld.new"
mv -f "$work/bin/corn-controld.new" "$work/bin/corn-controld"
swapped="$(now_ms)"
for _ in $(seq 400); do [[ "$(count "corn-controld serving")" -gt "$served" ]] && break; sleep 0.05; done
[[ "$(count "corn-controld serving")" -gt "$served" ]] || fail "no new daemon started"
serving="$(now_ms)"
echo "   the new daemon serves $(( serving - swapped )) ms after the swap"
[[ "$(count "daemon just started: waiting for the agent until")" == 2 ]] || fail "the new daemon did not say it waits for the agent"
for _ in $(seq $(( report_limit * 10 + 20 ))); do [[ "$(count "the agent runs")" -gt "$reports" ]] && break; sleep 0.1; done
[[ "$(count "the agent runs")" -gt "$reports" ]] || fail "the agent did not report to the new daemon within $report_limit s"
heard=$(( $(now_ms) - serving ))
(( heard <= report_limit * 1000 )) || fail "the agent's first report reached the new daemon after $heard ms"
echo "   the agent's first report reached the new daemon $heard ms after it started serving"
[[ "$(agent_pid)" == "$first_agent" ]] || fail "the agent was restarted; the check is about the running one"

echo "3. for $watch s the new daemon never calls the agent silent and closes no browser"
sleep "$watch"
! grep -qE "the agent is silent|closing browsers|closing fake-browser|force-killing" "$work/daemon.out" \
  || fail "the new daemon called the agent silent or closed a browser"
if ! kill -0 "$fake" 2>/dev/null; then
  echo "   note: the fake browser is gone, but not by this daemon (another corn-controld of this user closes browsers)"
fi
grep -E "waiting for the agent|the agent runs|a new corn-controld is on disk" "$work/daemon.out" | sed 's/^/   /'
echo "update-agent-live: ok (first report ${heard} ms after the new daemon served, agent pid $first_agent throughout)"
