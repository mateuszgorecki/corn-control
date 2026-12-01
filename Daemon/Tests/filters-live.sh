#!/usr/bin/env bash
# Live check of the resolver files a dev daemon writes into STORE/resolver, with no agent running:
#   1. a block with a pure domain is switched on: its domain appears in block-domains.txt within 5 s (its
#      path rule never does); switched off: it disappears;
#   2. a block scheduled for the next minute: its domain appears when the minute tick starts it and
#      disappears when the next one ends it;
#   3. a filter whose list comes from a local fixture server (127.0.0.1) is switched on: its domains appear
#      in blocked-names.txt (and in the merged file the resolver reads), its allowlisted one doesn't; a
#      refresh is answered "not modified"; with the server gone a refresh keeps the last good copy;
#      switched off: its domains stay for the cooldown (shortened to 4 s by the Debug switch --cooldown)
#      and then disappear;
#   4. dev mode generates the resolver's config, pf rules and launchd plist for a filter with resolver
#      settings and runs nothing (`cornctl status` says so).
# No system setting changes and no internet access. Takes up to 2.5 minutes. Needs a user launchd session
# and a Debug build of the daemon (for --cooldown).
#
#   [PRODUCTS=dir] Daemon/Tests/filters-live.sh [CORN_CONTROLD] [CORNCTL]
#
# Defaults: the xcodebuild Debug product in .build/xcode and `swift build` of cornctl.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
products="${PRODUCTS:-$root/.build/xcode/Build/Products/Debug}"
daemon="$products/corn-controld"
[[ -x "$daemon" ]] || daemon="$products/CornControl.app/Contents/MacOS/corn-controld"
daemon="${1:-$daemon}"
cornctl="${2:-${CORNCTL:-$root/CornCore/.build/debug/cornctl}}"
[[ -x "$daemon" ]] || { echo "FAIL: no daemon at $daemon" >&2; exit 1; }
[[ -x "$cornctl" ]] || { echo "FAIL: no cornctl at $cornctl" >&2; exit 1; }
command -v python3 >/dev/null || { echo "FAIL: python3 is needed for the fixture list server" >&2; exit 1; }
work="$(cd "$(mktemp -d -t corn-control-filters)" && pwd -P)"
store="$work/store"
resolver="$store/resolver"
pid=""
server=""

stop() { if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi; }
stop_server() { if [[ -n "$server" ]]; then kill -TERM "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; server=""; fi; }
cleanup() { stop_server; stop; rm -rf "$work"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; echo "--- daemon log" >&2; cat "$work/daemon.out" >&2 || true; exit 1; }
ctl() { "$cornctl" --dev "$store" "$@"; }
listed() { grep -qx "$1" "$resolver/$2" 2>/dev/null; }
# Waits up to $3 seconds (default 5) for name $1 to appear in resolver file $2.
appears() { for _ in $(seq $((${3:-5} * 10))); do listed "$1" "$2" && return 0; sleep 0.1; done; return 1; }
gone() { for _ in $(seq $((${3:-5} * 10))); do listed "$1" "$2" || return 0; sleep 0.1; done; return 1; }
logged() { for _ in $(seq 50); do grep -qE "$1" "$work/daemon.out" && return 0; sleep 0.1; done; return 1; }

# Fixture list server on a free port of 127.0.0.1.
mkdir -p "$work/lists"
cat >"$work/lists/hosts.txt" <<'EOF'
# synthetic hosts list
127.0.0.1 localhost
0.0.0.0 fixture-one.example
0.0.0.0 fixture-two.example # allowlisted by the filter
0.0.0.0 fixture-three.example
EOF
python3 -u -m http.server 0 --bind 127.0.0.1 --directory "$work/lists" >"$work/server.out" 2>&1 &
server=$!
port=""
for _ in $(seq 50); do
  port="$(sed -nE 's/.*port ([0-9]+).*/\1/p' "$work/server.out" | head -1)"
  [[ -n "$port" ]] && break
  sleep 0.1
done
[[ -n "$port" ]] || fail "the fixture list server did not start: $(cat "$work/server.out")"

# A scheduled block for the minute after the next boundary; skip the end of a minute so it can't start late.
(( 10#$(date +%S) > 50 )) && sleep 12
minute=$(( ($(date +%u) - 1) * 1440 + 10#$(date +%H) * 60 + 10#$(date +%M) ))
start=$(( (minute + 1) % 10080 ))
end=$(( (minute + 2) % 10080 ))

cat >"$work/config.json" <<EOF
{
  "version": 1,
  "blocks": [
    {
      "id": "5E5E0000-0000-4000-8000-0000000000B1", "name": "Live", "enabled": false, "mode": "continuous",
      "web": ["live-block.example", "live-path.example/watch"], "exceptions": [], "apps": [], "segments": [],
      "continuousBreak": { "none": {} }, "lock": { "none": {} }
    },
    {
      "id": "5E5E0000-0000-4000-8000-0000000000B2", "name": "Scheduled", "enabled": true, "mode": "scheduled",
      "web": ["scheduled-block.example"], "exceptions": [], "apps": [],
      "segments": [{ "start": $start, "end": $end, "breakRule": { "none": {} } }],
      "continuousBreak": { "none": {} }, "lock": { "none": {} }
    }
  ],
  "filters": [
    {
      "id": "5E5E0000-0000-4000-8000-0000000000F1", "name": "Fixture", "enabled": false,
      "sources": [{ "url": "http://127.0.0.1:$port/hosts.txt", "format": "hosts" }],
      "allowlist": ["fixture-two.example"]
    },
    {
      "id": "5E5E0000-0000-4000-8000-0000000000F2", "name": "Fixture resolver", "enabled": true,
      "extraDomains": ["canary.example"],
      "resolver": { "upstream": "fixture-upstream", "bootstrap": ["192.0.2.53"], "safeSearch": false }
    }
  ]
}
EOF

"$daemon" --dev "$store" --cooldown 4 >>"$work/daemon.out" 2>&1 &
pid=$!
for _ in $(seq 50); do ctl status >/dev/null 2>&1 && break; sleep 0.2; done
ctl status >/dev/null || fail "daemon did not answer"
ctl import --from "$work/config.json"
for f in blocked-names.txt allowed-names.txt block-domains.txt cloaking-rules.txt; do
  for _ in $(seq 50); do [[ -f "$resolver/$f" ]] && break; sleep 0.1; done
  [[ -f "$resolver/$f" ]] || fail "no $f in $resolver"
done
listed live-block.example block-domains.txt && fail "a disabled block's domain is in block-domains.txt"

echo "4. dev mode generates the resolver's setup and runs nothing"
for f in dnscrypt-proxy.toml corn_controld.pf pl.mateusz.corncontrol.dnscrypt-proxy.plist; do
  for _ in $(seq 50); do [[ -f "$resolver/$f" ]] && break; sleep 0.1; done
  [[ -f "$resolver/$f" ]] || fail "no $f in $resolver"
done
grep -qE 'blocked_names_file = ".*/resolver/resolver-blocked-names.txt"' "$resolver/dnscrypt-proxy.toml" \
  || fail "the config does not read the merged blocked-names file"
grep -q "table <dns_ok> const { 192.0.2.53 }" "$resolver/corn_controld.pf" || fail "the pf rules miss the bootstrap address"
plutil -lint -s "$resolver/pl.mateusz.corncontrol.dnscrypt-proxy.plist" || fail "the launchd plist is invalid"
for _ in $(seq 50); do ctl status | grep -q "resolver: files only" && break; sleep 0.1; done
ctl status | grep -q "resolver: files only" || fail "cornctl status does not report the dev resolver: $(ctl status)"
listed canary.example resolver-blocked-names.txt || fail "the resolver filter's domain is not in the merged file"

echo "1. block switched on and off"
ctl enable Live
appears live-block.example block-domains.txt || fail "live-block.example did not appear within 5 s"
listed live-block.example resolver-blocked-names.txt || fail "live-block.example is not in the merged file the resolver reads"
listed live-path.example block-domains.txt && fail "a path rule's domain went to DNS"
ctl disable Live
gone live-block.example block-domains.txt || fail "live-block.example did not disappear within 5 s"

echo "3. filter from the fixture server"
ctl filters enable Fixture
appears fixture-one.example blocked-names.txt || fail "fixture-one.example did not appear within 5 s"
listed fixture-three.example blocked-names.txt || fail "fixture-three.example is missing"
listed fixture-two.example blocked-names.txt && fail "the allowlisted fixture-two.example is blocked"
listed localhost blocked-names.txt && fail "localhost reached the blocklist"
ctl filters | grep -q "Fixture: on" || fail "cornctl filters does not show Fixture on"
ctl filters refresh
logged "hosts.txt: not modified" || fail "a refresh of an unchanged list was not answered 'not modified'"
stop_server
ctl filters refresh
logged "hosts.txt: .*keeping the last good copy" || fail "a failed refresh was not logged as keeping the last good copy"
listed fixture-one.example blocked-names.txt || fail "a failed refresh lost the last good copy"
ctl filters disable Fixture
listed fixture-one.example blocked-names.txt || fail "switching a filter off applied before its cooldown"
ctl status | grep -q "Fixture: loosening change applies at" || fail "cornctl status does not show the waiting change: $(ctl status)"
gone fixture-one.example blocked-names.txt 10 || fail "fixture-one.example did not disappear after the cooldown"
listed fixture-one.example resolver-blocked-names.txt && fail "fixture-one.example stayed in the merged file"

echo "2. scheduled block (waits for the next two minute ticks)"
appears scheduled-block.example block-domains.txt 75 || fail "scheduled-block.example did not appear when its segment started"
gone scheduled-block.example block-domains.txt 75 || fail "scheduled-block.example did not disappear when its segment ended"

echo "filters-live: ok"
