#!/usr/bin/env bash
# Live check that the browser backstop holds against an agent kill loop and against browsers whose bundle was
# deleted or moved away while they run (dev daemon, a block with paths on).
#   1. Kill loop: the agent runs as a launchd job of this user with KeepAlive. Once it has reported, every new
#      agent is sent SIGTERM shortly after it starts (alternately ~0.8 s, before its first tick, and ~3 s,
#      before its first regular report), so only final reports reach the daemon. The daemon must close the
#      fake browser (a bundle with a Gecko engine file) within LIMIT seconds (default 70: the 60 s silence
#      limit plus a pass) of the loop's start, and must have recorded final reports meanwhile.
#   2. Moved and deleted bundles: the daemon is restarted, which gives the agent (now stopped) the whole limit
#      again and keeps the browsers it reported. Meanwhile a program signed ad hoc under Safari's identifier (a
#      browser every Mac registers, so the agent reported it) runs from a bundle that is then deleted, a second
#      one from a bundle then moved out of its `.app`, and, when Google Chrome is installed, a copy of Chrome
#      from a bundle then moved out of its `.app`. Once the limit is over the daemon must close all of them.
# Like backstop-live.sh, the backstop closes every browser of this user while the agent is silent (a running
# Safari too). Only the daemon under test's log decides. Needs a GUI session. Takes about 3 minutes. KEEP=1 keeps the work
# folder.
#
#   [PRODUCTS=dir] Daemon/Tests/backstop-killloop-live.sh [CORN_CONTROLD] [CORNCTL]
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
products="${PRODUCTS:-$root/.build/xcode/Build/Products/Debug}"
app="$products/CornControl.app"
daemon="$products/corn-controld"
[[ -x "$daemon" ]] || daemon="$app/Contents/MacOS/corn-controld"
daemon="${1:-$daemon}"
cornctl="${2:-${CORNCTL:-$root/CornCore/.build/debug/cornctl}}"
agent="$app/Contents/Library/LoginItems/CornControlAgent.app/Contents/MacOS/CornControlAgent"
limit="${LIMIT:-70}"
chrome_app="/Applications/Google Chrome.app"
[[ -x "$daemon" && -x "$cornctl" && -x "$agent" ]] || { echo "FAIL: no daemon, cornctl or agent in $products" >&2; exit 1; }
work="$(cd "$(mktemp -d -t corn-control-killloop)" && pwd -P)"
tag="${work##*/}"
store="$work/store"
pid=""
pids=()
agent_label="corn-control-killloop.$tag"
stop_agent() { launchctl bootout "gui/$(id -u)/$agent_label" 2>/dev/null || true; }
stop() { if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi; }
cleanup() {
  stop_agent
  stop
  for p in "${pids[@]}"; do kill -KILL "$p" 2>/dev/null || true; done
  pkill -KILL -f "$tag/" 2>/dev/null || true
  if [[ -n "${KEEP:-}" ]]; then echo "work folder kept: $work"; else rm -rf "$work"; fi
}
trap cleanup EXIT
fail() {
  echo "FAIL: $*" >&2
  echo "--- daemon log" >&2; cat "$store/daemon.log" >&2 || true
  echo "--- agent log" >&2; tail -40 "$store/agent.log" >&2 || true
  exit 1
}
ctl() { "$cornctl" --dev "$store" "$@"; }
# The daemon's own log file (flushed per line; its stdout is buffered).
count() { grep -c -- "$1" "$store/daemon.log" 2>/dev/null || true; }
agent_pid() { launchctl print "gui/$(id -u)/$agent_label" 2>/dev/null | sed -n 's/^[[:space:]]*pid = //p'; }
alive() { kill -0 "$1" 2>/dev/null; }
start_daemon() {
  "$daemon" --dev "$store" >>"$work/daemon.out" 2>&1 &
  pid=$!
  for _ in $(seq 50); do ctl status >/dev/null 2>&1 && return 0; sleep 0.2; done
  fail "the dev daemon does not answer"
}
# A bundle around a small compiled program (a copy of /bin/sleep is killed at launch by recent macOS).
make_bundle() {  # dir id [signing identifier]
  mkdir -p "$1/Contents/MacOS"
  printf '#include <unistd.h>\nint main(void) { for (;;) pause(); }\n' | cc -x c - -o "$1/Contents/MacOS/fake-browser"
  : >"$1/Contents/MacOS/XUL"
  /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $2" "$1/Contents/Info.plist" >/dev/null
  if [[ -n "${3:-}" ]]; then codesign -f -s - -i "$3" "$1/Contents/MacOS/fake-browser" 2>/dev/null; fi
}

mkdir -p "$store"
start_daemon
ctl import --from "$root/Daemon/Tests/backstop-browsers.json" >/dev/null || fail "import refused"
ctl enable "Video paths" >/dev/null

make_bundle "$work/gecko/Fake Browser.app" org.example.fake-browser
"$work/gecko/Fake Browser.app/Contents/MacOS/fake-browser" &
fake=$!
pids+=("$fake")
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

echo "1. kill loop: every new agent gets SIGTERM before it reports; the backstop closes the browser within $limit s"
for _ in $(seq 100); do [[ "$(count "the agent runs")" -ge 1 ]] && break; sleep 0.2; done
[[ "$(count "the agent runs")" -ge 1 ]] || fail "the agent never reported"
# Two regular reports of an agent that enforces, then the loop.
sleep 11
alive "$fake" || fail "the fake browser closed while the agent ran"
loop_start=$(date +%s)
killed=""
kills=0
seen_pid=""
seen_at=0
closed_after=""
while (( $(date +%s) - loop_start <= limit )); do
  if ! alive "$fake"; then closed_after=$(( $(date +%s) - loop_start )); break; fi
  p="$(agent_pid)"
  if [[ -n "$p" && "$p" != "$killed" ]]; then
    now=$(perl -MTime::HiRes=time -e 'printf "%.1f\n", time')
    if [[ "$p" != "$seen_pid" ]]; then seen_pid="$p"; seen_at="$now"; fi
    # The first agent is killed at once (it has enforced), later ones alternately at ~0.8 s and ~3 s of age.
    if (( kills == 0 )); then wait_for=0; elif (( kills % 2 )); then wait_for=0.8; else wait_for=3; fi
    if perl -e "exit !($now - $seen_at >= $wait_for)"; then
      kill -TERM "$p" 2>/dev/null || true
      killed="$p"
      kills=$(( kills + 1 ))
    fi
  fi
  sleep 0.1
done
[[ -n "$closed_after" ]] || fail "the fake browser was still open $limit s into the kill loop ($kills agents killed)"
finals="$(count "the agent's last report before it exits was recorded")"
echo "   closed $closed_after s into the loop; $kills agents killed, $finals final reports recorded"
(( kills >= 3 )) || fail "only $kills agents were killed: the loop did not run"
(( finals >= 2 )) || fail "only $finals final reports reached the daemon: the check needs the dying agents to report"
(( closed_after >= 45 )) || fail "closed after only $closed_after s: too early to be the silence limit"
grep -q "closing fake-browser" "$store/daemon.log" || fail "the daemon's log does not show the backstop closing the browser"
stop_agent

echo "2. moved and deleted bundles: the daemon restarts and closes them once the limit is over"
stop
start_daemon
restarted=$(date +%s)
make_bundle "$work/deleted/Fake Safari.app" org.example.deleted com.apple.Safari
make_bundle "$work/moved/Fake Safari.app" org.example.moved com.apple.Safari
"$work/deleted/Fake Safari.app/Contents/MacOS/fake-browser" &
deleted=$!
"$work/moved/Fake Safari.app/Contents/MacOS/fake-browser" &
moved=$!
pids+=("$deleted" "$moved")
chrome=""
if [[ -d "$chrome_app" ]]; then
  mkdir -p "$work/chrome"
  cp -cR "$chrome_app" "$work/chrome/Chrome.app"
  open -n -g "$work/chrome/Chrome.app" --args --user-data-dir="$work/chrome-profile" --no-first-run --no-default-browser-check
  for _ in $(seq 50); do chrome="$(pgrep -f "^$work/chrome/Chrome.app/Contents/MacOS/Google Chrome " | head -1 || true)"; [[ -n "$chrome" ]] && break; sleep 0.2; done
  [[ -n "$chrome" ]] || fail "the Chrome copy did not start"
  pids+=("$chrome")
fi
sleep 2
rm -rf "$work/deleted/Fake Safari.app"
mkdir -p "$work/away"
mv "$work/moved/Fake Safari.app" "$work/away/Fake Safari"
if [[ -n "$chrome" ]]; then mv "$work/chrome/Chrome.app" "$work/away/Chrome"; fi
for p in "$deleted" "$moved" $chrome; do alive "$p" || fail "pid $p ended before the limit was over"; done
expected=$(( ${chrome:+1}0 / 10 + 2 ))
echo "   bundles gone; waiting for the limit (Chrome: ${chrome:-not installed})"
while (( $(date +%s) - restarted <= limit + 5 )); do
  left=0
  for p in "$deleted" "$moved" $chrome; do alive "$p" && left=$(( left + 1 )); done
  (( left == 0 )) && break
  (( $(date +%s) - restarted < 50 && left < expected )) && fail "a process closed before the limit was over"
  sleep 0.5
done
for p in "$deleted" "$moved" $chrome; do alive "$p" && fail "pid $p still runs $(( $(date +%s) - restarted )) s after the restart"; done
grep -q "(deleted)/fake-browser" "$store/daemon.log" || fail "the deleted bundle's process was not closed by the backstop"
grep -q "$work/away/Fake Safari/Contents/MacOS/fake-browser" "$store/daemon.log" || fail "the moved bundle's process was not closed by the backstop"
grep -E "closing|force-killing|silent" "$store/daemon.log" | sed 's/^/   /'
echo "backstop-killloop-live: ok (kill loop closed after $closed_after s; deleted and moved bundles closed after the restart's limit)"
