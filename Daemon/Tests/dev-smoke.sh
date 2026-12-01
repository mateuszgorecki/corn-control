#!/usr/bin/env bash
# End-to-end check of the dev daemon over XPC: import, status, lock refusal, unlock delay, restart, outage record,
# clock tampering.
# Takes up to 2 min (the fixture's delay lock is 1 minute, then the next minute tick). Needs a GUI or user launchd session.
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
cleanup() { stop; rm -rf "$work"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- daemon log" >&2; cat "$work/daemon.out" >&2 || true; exit 1; }
ctl() { "$cornctl" --dev "$store" "$@"; }

start() {
  "$daemon" --dev "$store" >>"$work/daemon.out" 2>&1 &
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
ctl status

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
echo "dev-smoke: ok"
