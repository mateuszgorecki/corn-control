#!/usr/bin/env bash
# Live check of how fast the dev daemon switches to a replaced executable (an update). The daemon runs from a
# copy with `--watch-binary` under the dev launcher's KeepAlive job; another build is moved over the copy, as a
# bundle replacement does, and the new daemon has to answer within a few seconds (a file event starts the check;
# the 15 s poll is only the fallback). It checks that:
#   1. the running daemon reports its version in `cornctl status`;
#   2. after the swap the old daemon logs how long the switch took and exits once, and the new one answers
#      within SWITCH_LIMIT seconds (default 8) with the new build's version;
#   3. started again from the same file, it stays;
#   4. with an OLD build older than NEW and the Xcode-built cornctl (which knows its version, as the app does),
#      `cornctl status` shows the app's line `Finishing the update… (daemon … → …)` before the swap and not after.
# Needs a GUI or user launchd session (as dev-smoke.sh). Takes about 40 s.
#
#   Daemon/Tests/update-switch-live.sh [OLD_CORN_CONTROLD [NEW_CORN_CONTROLD [CORNCTL]]]
#
# Defaults: the xcodebuild Debug products in .build/xcode (cornctl: `swift build`'s when there is none). With an
# older OLD build (e.g. one built with a lower CURRENT_PROJECT_VERSION) the versions in step 1 and 2 differ.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
new_daemon="${2:-$root/.build/xcode/Build/Products/Debug/corn-controld}"
old_daemon="${1:-$new_daemon}"
cornctl="${3:-$root/.build/xcode/Build/Products/Debug/cornctl}"
[[ -x "$cornctl" ]] || cornctl="$root/CornCore/.build/debug/cornctl"
limit="${SWITCH_LIMIT:-8}"
work="$(mktemp -d -t corn-control-switch)"
store="$work/store"
pid=""

stop() { if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi; }
cleanup() { stop; rm -rf "$work"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- daemon log" >&2; cat "$work/daemon.out" >&2 || true; exit 1; }
ctl() { "$cornctl" --dev "$store" "$@"; }
served() { grep -c "corn-controld serving" "$work/daemon.out" || true; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
version_of() { ctl status | sed -n 's/^version: corn-controld \([^·]*[^ ·]\).*/\1/p'; }

[[ -x "$old_daemon" && -x "$new_daemon" ]] || { echo "FAIL: no daemon at $old_daemon or $new_daemon" >&2; exit 1; }
mkdir -p "$store" "$work/bin"
cp "$old_daemon" "$work/bin/corn-controld"
"$work/bin/corn-controld" --dev "$store" --watch-binary >>"$work/daemon.out" 2>&1 &
pid=$!
for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
ctl status >/dev/null || fail "daemon did not answer"

echo "1. the running daemon reports its version"
before="$(version_of)"
[[ -n "$before" ]] || fail "cornctl status shows no version: $(ctl status)"
echo "   corn-controld $before"
finishing_before="$(ctl status | grep "^Finishing the update" || true)"
[[ -n "$finishing_before" ]] && echo "   cornctl status: $finishing_before"
grep -q "no file-system events" "$work/daemon.out" && fail "the daemon gets no file-system events for its executable"

echo "2. the executable is replaced; the new daemon answers within $limit s"
# launchd starts a job again no sooner than 10 s after its last start (ThrottleInterval); a daemon updated in
# real life has been running far longer.
sleep 11
count="$(served)"
cp "$new_daemon" "$work/bin/corn-controld.new"
swapped="$(now_ms)"
mv -f "$work/bin/corn-controld.new" "$work/bin/corn-controld"
answered=""
for _ in $(seq $(( limit * 20 + 100 ))); do
  if [[ "$(served)" -gt "$count" ]] && ctl status >/dev/null 2>&1; then answered="$(now_ms)"; break; fi
  sleep 0.05
done
[[ -n "$answered" ]] || fail "no new daemon answered $(( ( $(now_ms) - swapped ) / 1000 )) s after the swap"
took=$(( answered - swapped ))
exit_line="$(grep "a new corn-controld is on disk: exiting" "$work/daemon.out" || true)"
[[ "$(grep -c . <<<"$exit_line")" == 1 ]] || fail "the old daemon should say once that it exits: $exit_line"
[[ "$exit_line" == *" s after it was noticed)"* ]] || fail "the exit line doesn't say how long the switch took: $exit_line"
(( took <= limit * 1000 )) || fail "the new daemon answered $took ms after the swap, more than $limit s"
after="$(version_of)"
echo "   $exit_line"
echo "   the new daemon answered $took ms after the swap: corn-controld $before -> $after"

finishing_after="$(ctl status | grep "^Finishing the update" || true)"
[[ -z "$finishing_after" ]] || fail "still finishing the update after the switch: $finishing_after"
if [[ "$before" != "$after" ]]; then
  [[ "$finishing_before" == "Finishing the update… (daemon "*" → "*")" ]] \
    || fail "an older daemon ($before, cornctl $after) showed no 'Finishing the update…' line: $(ctl status)"
  echo "   the line is gone after the switch"
fi

echo "3. started from the same file, it stays"
sleep 5
[[ "$(grep -c "a new corn-controld is on disk: exiting" "$work/daemon.out")" == 1 ]] || fail "the new daemon exited again for an unchanged binary"
echo "update-switch-live: ok ($took ms from the swap to the new daemon's answer)"
