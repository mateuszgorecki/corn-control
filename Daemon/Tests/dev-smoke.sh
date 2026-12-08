#!/usr/bin/env bash
# End-to-end check of the dev daemon over XPC: import, status, lock refusal, not-a-browser list, unlock delay, restart,
# outage record, uninstall, clock tampering, restart for a replaced binary (an update).
# Takes up to 5 min (the fixture's delay lock is 1 minute, then the next minute tick). Needs a GUI or user launchd session.
#
#   Daemon/Tests/dev-smoke.sh [CORN_CONTROLD] [CORNCTL]
#
# Defaults: the xcodebuild Debug product in .build/xcode and `swift build` of cornctl.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
daemon="${1:-$root/.build/xcode/Build/Products/Debug/corn-controld}"
cornctl="${2:-$root/CornCore/.build/debug/cornctl}"
work="$(mktemp -d -t corn-control-smoke)"
store="$work/store"
pid=""

stop() { if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi; }
cleanup() { stop; chmod -R u+w "$work" 2>/dev/null || true; rm -rf "$work"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- daemon log" >&2; cat "$work/daemon.out" >&2 || true; exit 1; }
ctl() { "$cornctl" --dev "$store" "$@"; }

# start [EXECUTABLE [SWITCHES...]]: the daemon (default $daemon) with its store in $store.
start() {
  local exe="${1:-$daemon}"
  (( $# )) && shift
  "$exe" --dev "$store" "$@" >>"$work/daemon.out" 2>&1 &
  pid=$!
  for _ in $(seq 50); do ctl status >/dev/null 2>&1 && return 0; sleep 0.2; done
  fail "daemon did not answer"
}

# Seed the ledger: 3 minutes of the Video block's daily allowance already used today.
mkdir -p "$store"
midnight="$(date -j -f '%Y-%m-%d %H:%M:%S' "$(date +%Y-%m-%d) 00:00:00" +%s)"
cat >"$store/state.json" <<EOF
{"usage": [{"block": "0E6C1D8A-0000-4000-8000-000000000002", "reset": "day", "start": $midnight, "seconds": 180}]}
EOF

start
ctl import --from "$root/Daemon/Tests/blocks.json"
out="$(ctl status)"; echo "$out"
grep -q "Social: blocking · locked" <<<"$out" || fail "Social should be blocking and locked"
grep -q "Video: allowance, 7 min left" <<<"$out" || fail "Video should be metering with 7 min left"
grep -q "Never · no lock" <<<"$out" || fail "Never should be inactive"
# A dev daemon runs no resolver, so it refuses to take over from the script and says why.
if out="$(ctl migrate 2>&1)"; then fail "migrate on a dev daemon succeeded: $out"; fi
grep -q "refused.*dev mode" <<<"$out" || fail "migrate should be refused for dev mode: $out"
# Uninstalling is refused while Social is active under its closed lock, and the reason names it.
if out="$(ctl uninstall 2>&1)"; then fail "uninstall under a locked active block succeeded: $out"; fi
grep -q "refused: Social is active and locked" <<<"$out" || fail "uninstall should be refused naming Social: $out"
ctl status | grep -q "uninstalling is not possible now: Social is active and locked" || fail "status should say why"

# Marking an app as not a browser spares it from every block: refused under Social's lock. A blank entry in an
# imported file is refused too, and neither changes the list.
if ctl not-browsers add com.example.notes 2>"$work/err"; then fail "not-browsers add under a lock succeeded"; fi
grep -q "refused: marking an app as not a browser loosens locked blocks: Social" "$work/err" \
  || fail "not-browsers add should be refused naming Social: $(cat "$work/err")"
echo '{"version": 1, "blocks": [], "notBrowsers": [" "]}' >"$work/blank.json"
if ctl import --from "$work/blank.json" 2>"$work/err"; then fail "importing a blank not-a-browser entry succeeded"; fi
grep -q "the not-a-browser list has an empty bundle ID" "$work/err" || fail "blank entry: $(cat "$work/err")"
ctl not-browsers | grep -q "^no apps are marked as not a browser$" || fail "the not-a-browser list should be empty"

if ctl remove-site Social social.example 2>"$work/err"; then fail "remove-site on a locked block succeeded"; fi
grep -q "refused" "$work/err" || fail "remove-site should be refused: $(cat "$work/err")"
ctl add-site Social more.example
ctl unlock Social
if ctl remove-site Social social.example 2>/dev/null; then fail "remove-site succeeded before the delay"; fi

# Restart: config, the pending delay and the ledger survive. The heartbeat is set back 10 minutes, as if the
# daemon had not been running since then: status shows the outage.
stop
cat >"$store/heartbeat.json" <<EOF
{"at": $(($(date +%s) - 600))}
EOF
start
out="$(ctl status)"; echo "$out"
grep -q "the daemon was not running from " <<<"$out" || fail "status should show the outage"
grep -q "Social: blocking · unlock pending" <<<"$out" || fail "pending unlock lost on restart"
grep -q "Video: allowance, 7 min left" <<<"$out" || fail "ledger lost on restart"
ctl list | grep -q "more.example" || fail "added site lost on restart"

# The minute tick (not a request) ends the delay: wait for the daemon to log it.
echo "waiting for the 1-minute delay and the next minute tick…"
for _ in $(seq 130); do grep -q "lock state advanced (minute)" "$work/daemon.out" && break; sleep 1; done
grep -q "lock state advanced (minute)" "$work/daemon.out" || fail "the minute tick did not end the delay"
ctl remove-site Social social.example || fail "remove-site after the delay"
# Unlocked now: an app can be marked as not a browser, and taken off again.
ctl not-browsers add com.example.notes | grep -q "marked com.example.notes as not a browser" || fail "not-browsers add after the delay"
ctl not-browsers | grep -q "^com.example.notes$" || fail "the not-a-browser list should name com.example.notes"
ctl not-browsers remove com.example.notes | grep -q "counts as a browser again" || fail "not-browsers remove"
ctl status

# Uninstall: Social is unlocked now and no filter is on, so it goes at once and the state becomes a tombstone
# that survives a restart; `uninstall --cancel` sets the daemon up again.
ctl uninstall
for _ in $(seq 20); do ctl status | grep -q "^uninstalled at " && break; sleep 0.5; done
ctl status | grep -q "^uninstalled at " || fail "the uninstall did not finish at once"
[[ ! -e "$store/resolver" ]] || fail "the resolver's files should be gone after the uninstall"
if ctl add-site Video new.example 2>"$work/err"; then fail "a change after the uninstall succeeded"; fi
grep -q "refused: corn-control is uninstalled" "$work/err" || fail "changes should be refused: $(cat "$work/err")"
stop
start
ctl status | grep -q "^uninstalled at " || fail "the tombstone did not survive a restart"
ctl list | grep -q "^no blocks$" || fail "an uninstalled daemon should have no blocks"
ctl uninstall --cancel | grep -q "set up again" || fail "uninstall --cancel should set the daemon up again"
ctl import --from "$root/Daemon/Tests/blocks.json"

# Clock tampering without touching the system clock: a saved clock from another boot whose wall clock ran
# 2 h ahead of trusted time. The restarted daemon keeps that offset, so it ignores the system clock.
stop
now="$(date +%s)"
cat >"$store/clock.json" <<EOF
{"boot": "dev-smoke-previous-boot", "monotonic": 1000000000, "observed": 600, "trusted": $((now - 7200)), "wall": $now}
EOF
start
out="$(ctl status)"; echo "$out"
grep -q "clock tampering since .*: the system clock is 2 h 0 min ahead of the time the daemon trusts" <<<"$out" \
  || fail "status should show the clock tampering"
# The dev launcher copies the daemon's log every 500 ms.
for _ in $(seq 10); do grep -q "ignoring the system clock" "$work/daemon.out" && break; sleep 0.5; done
grep -q "ignoring the system clock" "$work/daemon.out" || fail "the daemon should log the clock tampering"

# An update replaces the executable: the daemon saves its state and exits, launchd's KeepAlive starts the new file,
# and the new daemon serves the same state with no outage recorded. The binary runs from a copy, which is replaced
# by moving another copy over it, as a bundle replacement does. A test switch holds every resolver guard pass 35 s,
# longer than the 30 s between passes, so one is always under way: the exit has to wait for it.
stop
mkdir -p "$work/bin"
cp "$daemon" "$work/bin/corn-controld"
served="$(grep -c "corn-controld serving" "$work/daemon.out")"
start "$work/bin/corn-controld" --watch-binary --guard-delay 35
before="$(ctl status)"
outages="$(grep -c "the daemon was not running from " <<<"$before" || true)"
listed="$(ctl list)"
# While its store can't be written, the daemon stays up and says why; it goes once the store is writable again.
chmod 500 "$store"
cp "$daemon" "$work/bin/corn-controld.new"
mv -f "$work/bin/corn-controld.new" "$work/bin/corn-controld"
echo "waiting for the daemon to notice its new binary…"
for _ in $(seq 120); do grep -q "a new corn-controld is on disk, staying for now: can't save" "$work/daemon.out" && break; sleep 1; done
grep -q "a new corn-controld is on disk, staying for now: can't save" "$work/daemon.out" \
  || { chmod 700 "$store"; fail "the daemon should stay up while it can't save"; }
ctl status >/dev/null || { chmod 700 "$store"; fail "the daemon should still answer while it can't save"; }
[[ "$(grep -c "corn-controld serving" "$work/daemon.out")" == $((served + 1)) ]] \
  || { chmod 700 "$store"; fail "the daemon exited although it couldn't save"; }
chmod 700 "$store"
for _ in $(seq 120); do grep -q "a new corn-controld is on disk: exiting" "$work/daemon.out" && break; sleep 1; done
grep -q "a new corn-controld is on disk: exiting" "$work/daemon.out" || fail "the daemon did not exit for its new binary"
# The guard pass under way when it decided to go finished first (the daemon's drain of the guard).
grep -q "test switch: guard pass started" "$work/daemon.out" || fail "no guard pass was held"
last="$(sed -n '/a new corn-controld is on disk: exiting/q;/test switch: guard pass /p' "$work/daemon.out" | tail -1)"
[[ "$last" == *"guard pass finished"* ]] || fail "the daemon exited for its new binary during a guard pass: $last"
# This start and the one launchd made for the new binary.
for _ in $(seq 40); do [[ "$(grep -c "corn-controld serving" "$work/daemon.out")" -ge $((served + 2)) ]] && break; sleep 0.5; done
[[ "$(grep -c "corn-controld serving" "$work/daemon.out")" -ge $((served + 2)) ]] || fail "launchd did not start the new binary"
out="$(ctl status)"; echo "$out"
[[ "$(grep -c "the daemon was not running from " <<<"$out" || true)" == "$outages" ]] || fail "the update restart was recorded as an outage"
[[ "$(ctl list)" == "$listed" ]] || fail "the configuration changed across the update restart"
grep -q '"updateExit"' "$store/heartbeat.json" && fail "the new daemon kept the update mark"
# Started again from the same file, it stays: the binary didn't change since.
sleep 35
[[ "$(grep -c "a new corn-controld is on disk: exiting" "$work/daemon.out")" == 1 ]] || fail "the new daemon exited again for an unchanged binary"
echo "dev-smoke: ok"
