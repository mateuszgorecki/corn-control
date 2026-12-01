#!/usr/bin/env bash
# Live check of the daemon's process backstop with no agent running, in a GUI session:
#   1. Calculator under a blocking rule ("Calculator now") is closed by the daemon within 5 s of launch,
#      and launches normally once the block is disabled;
#   2. a fresh daemon with Calculator under an allowance with time left ("Calculator allowance"): it stays
#      open while the agent has been silent for less than 60 s, then the daemon counts the allowance as
#      used up and closes it;
#   3. our own install under a folder rule: a copy of the app with a foreign executable (a copy of
#      /bin/sleep) at its `Contents/Helpers/cornctl`, and the daemon run from that copy. The daemon's own
#      process and a second daemon from the copy (`--no-backstop`, launcher and served process) are never
#      closed. The foreign executable is closed in a team-signed build (only our signature spares a
#      process there) and spared in a dev build (ad-hoc signed: our paths are spared).
#   4. a fake browser (a bundle with a Gecko engine file, running a copy of /bin/sleep) under a path rule
#      ("Video paths"), with the agent running as a launchd job: it stays open while the agent reports, and
#      is closed within about 65 s after `launchctl bootout` of the agent; status then says since when the
#      agent is silent and that browsers are closed. Every other browser of this user that runs then is
#      closed too (that is the feature), so quit the ones you need first.
# The dev daemon runs unprivileged and may only close this user's processes; that is all this needs.
# The script prints which kind of build the daemon's backstop runs as. Takes about 4 minutes.
#
#   [PRODUCTS=dir] [CORNCTL=path] [REQUIRE_TEAM_SIGNED=1] Daemon/Tests/backstop-live.sh [CORN_CONTROLD] [CORNCTL]
#
# PRODUCTS is a folder holding the built CornControl.app (default: the xcodebuild Debug products in
# .build/xcode); the daemon is PRODUCTS/corn-controld when there is one, else the one inside the app. A
# team-signed build works too (e.g. scripts/release.sh's OUT folder). CORNCTL defaults to `swift build`'s
# cornctl in CornCore; the dev daemon accepts any local client, so it needs no signature.
# REQUIRE_TEAM_SIGNED=1 fails the check unless the daemon's backstop runs as a team-signed build.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
products="${PRODUCTS:-$root/.build/xcode/Build/Products/Debug}"
app="$products/CornControl.app"
daemon="$products/corn-controld"
[[ -x "$daemon" ]] || daemon="$app/Contents/MacOS/corn-controld"
daemon="${1:-$daemon}"
cornctl="${2:-${CORNCTL:-$root/CornCore/.build/debug/cornctl}}"
[[ -x "$daemon" ]] || { echo "FAIL: no daemon at $daemon" >&2; exit 1; }
[[ -x "$cornctl" ]] || { echo "FAIL: no cornctl at $cornctl" >&2; exit 1; }
[[ -d "$app" ]] || { echo "FAIL: no CornControl.app in $products" >&2; exit 1; }
work="$(cd "$(mktemp -d -t corn-control-backstop)" && pwd -P)"
# The temp folder's unique name: launchd's arguments carry the folder as /var/…, the script's as /private/var/….
tag="${work##*/}"
store=""
pid=""
second=""
stop() { if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi; }
stop_second() {
  if [[ -n "$second" ]]; then kill -TERM "$second" 2>/dev/null || true; wait "$second" 2>/dev/null || true; second=""; fi
  pkill -f -- "--dev-serve .*$tag/second" 2>/dev/null || true
}
agent_label="corn-control-backstop-agent.$tag"
stop_agent() { launchctl bootout "gui/$(id -u)/$agent_label" 2>/dev/null || true; }
cleanup() { stop_agent; stop_second; stop; pkill -x Calculator 2>/dev/null || true; pkill -f "$tag/install/" 2>/dev/null || true; rm -rf "$work"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- daemon log" >&2; cat "$work"/daemon-*.out >&2 || true; exit 1; }
ctl() { "$cornctl" --dev "$store" "$@"; }
alive() { pgrep -x "$1" >/dev/null; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
# Whether the daemon logs a line matching $1 in log $2 within 3 s (the dev launcher follows its log every 0.5 s).
logged() { for _ in $(seq 30); do grep -qE "$1" "$work/daemon-$2.out" && return 0; sleep 0.1; done; return 1; }

# Starts daemon $2 (default: the one under test) on a fresh store named $1 with fixture $3 (default
# backstop.json) imported, and prints which kind of build its backstop runs as.
start() {
  store="$work/$1"
  "${2:-$daemon}" --dev "$store" >"$work/daemon-$1.out" 2>&1 &
  pid=$!
  for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
  ctl import --from "${3:-$root/Daemon/Tests/backstop.json}"
  logged "backstop: (dev|team-signed) build" "$1" || fail "the daemon did not log its kind of build"
  kind="$(grep -oE "backstop: (dev|team-signed) build" "$work/daemon-$1.out" | head -1)"
  echo "daemon $1: $kind"
}

# Waits up to $1 s for Calculator to be closed; prints how long it ran in ms.
closed_within() {
  local start; start=$(now_ms)
  while (($(now_ms) - start < $1 * 1000)); do alive Calculator || break; sleep 0.1; done
  ! alive Calculator || return 1
  echo $(($(now_ms) - start))
}

launch_calculator() {
  open -a Calculator
  for _ in $(seq 50); do alive Calculator && return 0; sleep 0.1; done
  fail "Calculator did not start"
}

! pgrep -x CornControlAgent >/dev/null || fail "an agent is running; this check needs the daemon alone"
pkill -x Calculator 2>/dev/null || true
echo "daemon: $daemon"
codesign -dv "$daemon" 2>&1 | grep -E "^(Identifier|TeamIdentifier|Signature)=" || true

# 1. A blocking rule: closed within a few seconds.
start blocking
if [[ "${REQUIRE_TEAM_SIGNED:-}" == 1 && "$kind" != "backstop: team-signed build" ]]; then
  fail "REQUIRE_TEAM_SIGNED=1, but the daemon's $kind"
fi
ctl enable "Calculator now"
launch_calculator
took=$(closed_within 5) || fail "Calculator still runs 5 s after launch under a blocking rule"
echo "blocking rule: Calculator closed ${took} ms after launch"
logged "closing Calculator \(pid [0-9]+, .*\): blocked by Calculator now" blocking || fail "the daemon did not log closing Calculator"
ctl disable "Calculator now"
launch_calculator
sleep 5
alive Calculator || fail "Calculator was closed after its block was disabled"
pkill -x Calculator
stop

# 2. An allowance with time left: open until the daemon's 60 s of agent silence, then closed.
t0=$(now_ms)
start allowance
ctl enable "Calculator allowance"
ctl status | grep -q "Calculator allowance: allowance, 30 min left" || fail "status: $(ctl status)"
launch_calculator
while (($(now_ms) - t0 < 50000)); do
  alive Calculator || fail "Calculator was closed $((($(now_ms) - t0) / 1000)) s after the daemon started, with allowance left"
  sleep 0.5
done
took=$(closed_within 30) || fail "Calculator still runs $((($(now_ms) - t0) / 1000)) s after the daemon started"
after=$((($(now_ms) - t0) / 1000))
echo "allowance: Calculator closed ${after} s after the daemon started (silence limit 60 s)"
((after >= 59)) || fail "Calculator was closed after ${after} s, before the agent counted as silent"
logged "no usage reports from the agent for 60 s" allowance || fail "the daemon did not log the silence"
logged "closing Calculator \(pid [0-9]+, .*\): blocked by Calculator allowance" allowance || fail "the daemon did not log closing Calculator"
ctl status | grep -q "Calculator allowance: blocking, allowance used up" || fail "status: $(ctl status)"
pkill -x Calculator 2>/dev/null || true
stop

# 3. Our own install under a folder rule: only what really is ours is spared.
install="$work/install"
copy="$install/CornControl.app"
mkdir -p "$install"
ditto "$app" "$copy"
mkdir -p "$copy/Contents/Helpers"
cp /bin/sleep "$copy/Contents/Helpers/cornctl"
sed "s|@FOLDER@|$install|" "$root/Daemon/Tests/backstop-install.json" >"$work/install.json"
start install "$copy/Contents/MacOS/corn-controld" "$work/install.json"
ctl enable "Our install"
"$copy/Contents/MacOS/corn-controld" --dev "$work/second" --no-backstop >"$work/second.out" 2>&1 &
second=$!
"$copy/Contents/Helpers/cornctl" 600 &
foreign=$!
for _ in $(seq 50); do pgrep -f -- "--dev-serve .*$tag/second" >/dev/null && break; sleep 0.2; done
served="$(pgrep -f -- "--dev-serve .*$tag/second" | head -1)" || fail "the second daemon from the copy did not start"
sleep 6
kill -0 "$pid" 2>/dev/null && ctl status >/dev/null || fail "the daemon under the folder rule was closed"
kill -0 "$second" 2>/dev/null || fail "our second daemon's launcher was closed: $(cat "$work/second.out")"
kill -0 "$served" 2>/dev/null || fail "our second daemon (pid $served) was closed"
echo "install: the daemon, and our second daemon (launcher pid $second, daemon pid $served), are not closed"
if [[ "$kind" == "backstop: team-signed build" ]]; then
  ! kill -0 "$foreign" 2>/dev/null || fail "a foreign executable at the install's Contents/Helpers/cornctl still runs"
  logged "closing cornctl \(pid $foreign, .*\): blocked by Our install" install || fail "the daemon did not log closing the foreign cornctl"
  echo "install: the foreign executable at Contents/Helpers/cornctl was closed (team-signed: only our signature spares)"
else
  kill -0 "$foreign" 2>/dev/null || fail "the dev build closed the executable at its own Contents/Helpers/cornctl path"
  echo "install: the executable at Contents/Helpers/cornctl is spared (dev build: our paths are spared)"
fi
kill "$foreign" 2>/dev/null || true
wait "$foreign" 2>/dev/null || true
stop_second
# 4. A path rule and the agent stopped: browsers are closed once the agent has been silent for 60 s.
agent="$app/Contents/Library/LoginItems/CornControlAgent.app/Contents/MacOS/CornControlAgent"
[[ -x "$agent" ]] || fail "no agent at $agent"
browser="$work/browser/Fake Browser.app"
mkdir -p "$browser/Contents/MacOS"
cp /bin/sleep "$browser/Contents/MacOS/fake-browser"
: >"$browser/Contents/MacOS/XUL"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string org.example.fake-browser" "$browser/Contents/Info.plist" >/dev/null
start browsers "" "$root/Daemon/Tests/backstop-browsers.json"
ctl enable "Video paths"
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
for _ in $(seq 100); do grep -qs "connected to" "$store/agent.log" && break; sleep 0.2; done
grep -qs "connected to" "$store/agent.log" || fail "the agent did not connect: $(cat "$store/agent.log" 2>/dev/null)"
"$browser/Contents/MacOS/fake-browser" 600 &
fake=$!
fake_alive() { kill -0 "$fake" 2>/dev/null && [[ "$(ps -o comm= -p "$fake" 2>/dev/null)" == *fake-browser ]]; }
# Longer than the silence limit counted from the daemon's start: reports keep the browser open.
t0=$(now_ms)
while (($(now_ms) - t0 < 70000)); do
  fake_alive || fail "the fake browser was closed while the agent reported"
  sleep 0.5
done
! ctl status | grep -q "the agent has been silent" || fail "status says the agent is silent while it reports: $(ctl status)"
echo "browsers: the fake browser stays open for 70 s while the agent reports"
stop_agent
t0=$(now_ms)
while (($(now_ms) - t0 < 75000)); do fake_alive || break; sleep 0.2; done
! fake_alive || fail "the fake browser still runs 75 s after the agent was booted out"
after=$((($(now_ms) - t0) / 1000))
echo "browsers: the fake browser was closed ${after} s after the agent was booted out"
((after >= 54 && after <= 67)) || fail "closed after ${after} s; expected about 60 s (the silence limit)"
wait "$fake" 2>/dev/null || true
logged "closing fake-browser \(pid $fake, .*\): blocked by Video paths" browsers || fail "the daemon did not log closing the fake browser"
logged "the agent is silent and Video paths has paths or exceptions: closing browsers" browsers \
  || fail "the daemon did not log that it closes browsers"
out="$(ctl status)"
grep -q "the agent has been silent since .*: browsers are closed while a block with paths or exceptions is active" <<<"$out" \
  || fail "status: $out"
stop

grep -E "closing|force-killing|no usage reports|closing browsers" "$work"/daemon-*.out
echo "backstop-live: ok ($kind)"
