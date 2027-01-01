#!/usr/bin/env bash
# Live test of the Linux daemon in a throwaway container: builds corn-controld and cornctl in the Swift image,
# then runs them in a fresh container of that image as root (production mode, no systemd) with an ordinary owner
# and a third user, and checks what the daemon promises:
#
#   - it starts and serves its socket; `cornctl import`, `list` and `status` work as the owner
#   - a third user is refused
#   - a copied binary under an active blocking block is closed within 5 s, an unblocked copy is left alone
#   - also when it leads its own session: started with `setsid`, or through `exec` from a session-leading shell
#   - a blocked binary in an app's own folder under /usr/lib is closed; a rule on /usr/bin (or /bin, a symlink to
#     it) closes nothing, and `cornctl list` says so
#   - a locked block refuses loosening
#   - state (configuration and a pending unlock) survives a restart, also after `kill -9`
#
#   Linux/live-test.sh [--no-build]
#
# Needs Docker. The container is not privileged: it gets CAP_SYS_PTRACE on top of Docker's defaults, as the
# systemd unit keeps it (root reads other users' /proc/PID/exe with it). It is removed afterwards. Synthetic data only.
set -euo pipefail

if [ "${1:-}" != "--inside" ]; then
  image=${CORN_SWIFT_IMAGE:-swift:6.4}
  top=$(git -C "$(dirname "$(readlink -f "$0")")" rev-parse --show-toplevel)
  name=corn-control-live-$$
  swift() {
    docker run --rm --name "$name-build" --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$top:$top" \
      -w "$top/CornCore" "$image" swift "$@"
  }
  if [ "${1:-}" != "--no-build" ]; then
    swift build --product corn-controld
    swift build --product cornctl
  fi
  bin=$(swift build --show-bin-path)
  case "$bin" in "$top"/*) ;; *) echo "live-test: unexpected build folder $bin" >&2; exit 1 ;; esac
  trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
  docker run --rm --init --name "$name" --cap-add SYS_PTRACE -v "$top:/src:ro" -e "BIN=/src${bin#"$top"}" \
    "$image" bash /src/Linux/live-test.sh --inside
  exit
fi

# Inside the container, as root.
owner=1500
stranger=1501
log=/tmp/corn-controld.log
daemon=
passed=0

fail() {
  echo "FAIL: $*" >&2
  echo "--- daemon log ---" >&2
  cat "$log" >&2 || true
  exit 1
}
ok() {
  passed=$((passed + 1))
  echo "ok: $*"
}
# Runs a command as a user ID, exec'ing it in place (so `$!` is the command itself).
as() {
  local uid=$1
  shift
  setpriv --reuid="$uid" --regid="$uid" --clear-groups -- "$@"
}
# Whether a process is alive (not gone, not a zombie).
alive() {
  [ -r "/proc/$1/stat" ] || return 1
  local state
  state=$(sed 's/.*) \(.\).*/\1/' "/proc/$1/stat" 2>/dev/null) || return 1
  [ "$state" != Z ]
}
start_daemon() {
  /usr/local/bin/corn-controld >>"$log" 2>&1 &
  daemon=$!
  for _ in $(seq 100); do
    if as $owner cornctl status >/dev/null 2>&1; then return; fi
    alive "$daemon" || fail "the daemon exited at start"
    sleep 0.1
  done
  fail "the daemon did not answer within 10 s"
}
# Waits up to $2 seconds for process $1 to end; true when it did.
ends_within() {
  local end=$((SECONDS + $2))
  while [ $SECONDS -le "$end" ]; do
    alive "$1" || return 0
    sleep 0.2
  done
  ! alive "$1"
}

install -m 755 "$BIN/corn-controld" "$BIN/cornctl" /usr/local/bin/
useradd -m -u $owner owner
useradd -m -u $stranger stranger
corn-controld --set-owner owner >/dev/null
[ "$(cat /var/lib/corn-control/owner)" = $owner ] || fail "the owner file doesn't hold the owner"
[ "$(stat -c %a /var/lib/corn-control)" = 700 ] || fail "the store is not root only"

start_daemon
ok "the daemon starts and answers the owner"

out=$(as $stranger cornctl status 2>&1) && fail "a third user was served: $out"
grep -q "answers only root and its owner" <<<"$out" || fail "the third user was not told why: $out"
ok "a third user is refused"

# A block that blocks all the time, under a delay lock, closing everything in one folder of the home folder and
# in an app's own folder under /usr/lib; a rule imported from macOS that can't match here; and rules on folders the
# whole system shares, which close nothing.
mkdir -p /home/owner/blocked /home/owner/free /usr/lib/examplegame
cat >/home/owner/config.json <<'EOF'
{"version": 1, "filters": [], "blocks": [
  {"id": "00000000-0000-4000-8000-000000000001", "name": "Games", "enabled": true, "mode": "continuous",
   "web": [], "exceptions": [], "segments": [], "continuousBreak": {"none": {}}, "lock": {"delay": {"minutes": 60}},
   "apps": [{"folder": {"path": "/home/owner/blocked"}}, {"folder": {"path": "/usr/lib/examplegame"}}]},
  {"id": "00000000-0000-4000-8000-000000000002", "name": "Mac only", "enabled": true, "mode": "continuous",
   "web": [], "exceptions": [], "segments": [], "continuousBreak": {"none": {}}, "lock": {"none": {}},
   "apps": [{"bundle": {"id": "com.example.game", "path": "/Applications/Example Game.app"}}]},
  {"id": "00000000-0000-4000-8000-000000000003", "name": "Everything", "enabled": true, "mode": "continuous",
   "web": [], "exceptions": [], "segments": [], "continuousBreak": {"none": {}}, "lock": {"none": {}},
   "apps": [{"folder": {"path": "/usr/bin"}}, {"folder": {"path": "/bin"}}]}
]}
EOF
cp /usr/bin/sleep /home/owner/blocked/sleep
cp /usr/bin/sleep /home/owner/free/sleep
# Named `sleep`: the system's coreutils may be one program that picks its tool by its own name.
cp /usr/bin/sleep /usr/lib/examplegame/sleep
chown -R owner:owner /home/owner

out=$(as $owner cornctl import --from /home/owner/config.json 2>&1) || fail "import refused: $out"
ok "cornctl import works as the owner"
out=$(as $owner cornctl list 2>&1) || fail "list failed: $out"
grep -q "Games" <<<"$out" || fail "list doesn't show the block: $out"
grep -q "not enforced on Linux: Example Game.app" <<<"$out" || fail "list presents a macOS app rule as enforced: $out"
grep -q "not enforced on Linux: folder /usr/bin (a folder the whole system shares)" <<<"$out" \
  || fail "list presents a rule on /usr/bin as enforced: $out"
grep -q "not enforced on Linux: folder /bin (a folder the whole system shares)" <<<"$out" \
  || fail "list presents a rule on /bin as enforced: $out"
grep -q "not enforced on Linux: folder /usr/lib/examplegame" <<<"$out" && fail "list marks an app's own folder: $out"
ok "cornctl list works as the owner and marks the rules that close nothing"

# The configuration as a file: what it exports it takes back unchanged, and a check changes nothing.
as $owner cornctl export --to /home/owner/export.json >/dev/null || fail "export failed"
[ "$(stat -c %a /home/owner/export.json)" = 600 ] || fail "others may read the exported file"
out=$(as $owner cornctl import --from /home/owner/export.json 2>&1) || fail "the own export is refused: $out"
grep -q "blocks: 3 (unchanged: 3)" <<<"$out" || fail "the own export changes something: $out"
grep -q "Mac only: Example Game.app (com.example.game): a macOS app rule" <<<"$out" || fail "import doesn't name the macOS rule: $out"
[ "$(as $owner cornctl export)" = "$(cat /home/owner/export.json)" ] || fail "an export, import and export differ"
echo '{"version": 1, "blocks": []}' >/home/owner/empty.json
out=$(as $owner cornctl import --check --from /home/owner/empty.json 2>&1) && fail "a check of a loosening import passed: $out"
grep -q "would be refused: .*Games" <<<"$out" || fail "the check doesn't name the locked block: $out"
[ "$(as $owner cornctl export)" = "$(cat /home/owner/export.json)" ] || fail "a check changed the configuration"
ok "an export imports unchanged, rules for macOS apps are named, and a check changes nothing"

# A list address with a sign-in leaves only when asked for, and never through a file that was there.
sed 's#"filters" : \[#&{"id": "0B7F9A52-0000-4000-8000-00000000F001", "name": "Signed", "enabled": false, "sources": [{"url": "https://lists.example/b.txt?token=hush", "format": "domains"}]},#' \
  /home/owner/export.json >/home/owner/signed.json
out=$(as $owner cornctl import --from /home/owner/signed.json 2>&1) || fail "the filter with a sign-in is refused: $out"
echo before >/home/owner/kept.json; chown owner:owner /home/owner/kept.json
for to in "" "--to /home/owner/kept.json"; do
  # shellcheck disable=SC2086
  out=$(as $owner cornctl export $to 2>&1) && fail "an export with a sign-in passed: $out"
  grep -q "nothing was exported: a list address of Signed holds a sign-in" <<<"$out" || fail "the refusal doesn't name the filter: $out"
  if grep -q "hush\|blocks" <<<"$out"; then fail "the refusal shows the sign-in or the configuration: $out"; fi
done
[ "$(cat /home/owner/kept.json)" = before ] || fail "a refused export changed the file"
out=$(as $owner cornctl export --with-sign-ins --to /home/owner/kept.json 2>&1) || fail "--with-sign-ins is refused: $out"
grep -q "a list address of Signed holds a sign-in, which is exported too" <<<"$out" || fail "--with-sign-ins doesn't say so: $out"
grep -q "token=hush" /home/owner/kept.json && [ "$(stat -c '%a %U' /home/owner/kept.json)" = "600 owner" ] || fail "the exported file: $(ls -l /home/owner/kept.json)"
null=$(stat -Lc %a /dev/null)
cornctl export --with-sign-ins --to /dev/null >/dev/null 2>&1 && [ "$(stat -Lc %a /dev/null)" = "$null" ] || fail "an export to /dev/null changed its mode"
out=$(as $owner cornctl import --from /home/owner/export.json 2>&1) || fail "the import without the filter is refused: $out"
ok "an export with a sign-in stops and names the filter, and goes on with --with-sign-ins"
out=$(as $owner cornctl status 2>&1) || fail "status failed: $out"
grep -q "Games: blocking · locked" <<<"$out" || fail "status doesn't show the block blocking and locked: $out"
ok "cornctl status works as the owner"

# Started by the owner: the blocked copy is closed within 5 s, the free one stays.
as $owner /home/owner/blocked/sleep 600 &
blocked=$!
as $owner /home/owner/free/sleep 600 &
free=$!
ends_within $blocked 5 || fail "the blocked copy (pid $blocked) still runs after 5 s"
ok "a copied binary under an active block is closed within 5 s"

# Waits until process $1 leads its own session (field 6 of its stat line is its pid). A process that is already
# gone counts: `setsid` comes before the blocked binary is exec'd, so it led its session when it was closed.
leads_session() {
  local end=$((SECONDS + 2)) sid
  while [ $SECONDS -le "$end" ]; do
    sid=$(sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f4) || true
    [ -z "$sid" ] && ! alive "$1" && return 0
    [ "$sid" = "$1" ] && return 0
    sleep 0.05
  done
  return 1
}
# Started as the leader of its own session: `setsid` execs in place here (the background job doesn't lead a
# process group), and a session-leading shell that execs the binary hands it its session.
as $owner setsid /home/owner/blocked/sleep 600 &
leader=$!
as $owner setsid bash -c 'exec /home/owner/blocked/sleep 601' &
execd=$!
leads_session $leader || fail "the setsid copy (pid $leader) doesn't lead its session"
leads_session $execd || fail "the exec'd copy (pid $execd) doesn't lead its session"
ends_within $leader 5 || fail "the blocked copy started with setsid (pid $leader) still runs after 5 s"
ok "a blocked copy started with setsid is closed within 5 s"
ends_within $execd 5 || fail "the blocked copy exec'd from a session-leading shell (pid $execd) still runs after 5 s"
ok "a blocked copy exec'd from a session-leading shell is closed within 5 s"

as $owner /usr/lib/examplegame/sleep 600 &
packaged=$!
as $owner /usr/bin/sleep 600 &
system=$!
ends_within $packaged 5 || fail "the blocked binary in /usr/lib/examplegame (pid $packaged) still runs after 5 s"
ok "a blocked binary in an app's folder under /usr/lib is closed within 5 s"

sleep 3
alive $free || fail "the unblocked copy was closed"
ok "an unblocked copy is left alone"
alive $system || fail "a rule on /usr/bin closed /usr/bin/sleep"
ok "a rule on /usr/bin and /bin closes nothing"

out=$(as $owner cornctl disable Games 2>&1) && fail "a locked block was disabled: $out"
grep -q "refused" <<<"$out" || fail "the refusal doesn't say so: $out"
out=$(as $owner cornctl remove-site Games example.com 2>&1) && fail "a locked block was loosened: $out"
echo '{"version": 1, "blocks": [], "filters": []}' >/home/owner/empty.json
out=$(as $owner cornctl import --from /home/owner/empty.json 2>&1) && fail "an import removed a locked block: $out"
ok "a locked block refuses loosening"

out=$(as $owner cornctl unlock Games 2>&1) || fail "unlock request failed: $out"
pending=$(as $owner cornctl status | grep "Games:") || fail "no Games line in status"
grep -q "unlock pending" <<<"$pending" || fail "the unlock request is not pending: $pending"

check_state() {
  local now
  now=$(as $owner cornctl status | grep "Games:") || fail "no Games line in status after $1"
  [ "$now" = "$pending" ] || fail "status after $1 is '$now', was '$pending'"
  out=$(as $owner cornctl disable Games 2>&1) && fail "a locked block was disabled after $1: $out"
  as $owner /home/owner/blocked/sleep 600 &
  local again=$!
  ends_within $again 5 || fail "the blocked copy still runs 5 s after $1"
  ok "state and blocking survive $1"
}

kill -TERM "$daemon"
wait "$daemon" || true
start_daemon
check_state "a restart"

kill -KILL "$daemon"
wait "$daemon" || true
start_daemon
check_state "kill -9"

kill "$free" "$system" 2>/dev/null || true
kill -TERM "$daemon"
wait "$daemon" || true
echo "--- daemon log ---"
cat "$log"
echo "live test: all $passed checks passed"
