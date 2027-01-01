#!/usr/bin/env bash
# Checks the units in Linux/ with `systemd-analyze verify` without installing anything. The system units
# (corn-controld.service, corn-control-dns.service, corn-control-rescue.service) are verified inside a throwaway root
# holding a copy of the host's system units and placeholder executables at the units' ExecStart and ExecStartPre paths
# (verify insists they exist). The user unit (corn-control-agent.service) is verified with --user from a copy whose
# ExecStart points to a placeholder in that root (verify takes no root for user units). The environment.d file must
# hold only KEY=value lines. Exit 0 = all accepted.
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
root=$(mktemp -d "${TMPDIR:-/tmp}/corn-control-unit.XXXXXX")
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/etc/systemd/system" "$root/usr/lib/systemd"
cp -r /usr/lib/systemd/system "$root/usr/lib/systemd/"
failed=0
for name in corn-controld.service corn-control-dns.service corn-control-rescue.service; do
  unit=$here/$name
  for exec_path in $(sed -n 's/^ExecStart\(Pre\)\{0,1\}=[-+!@:]*\([^ ]*\).*/\2/p' "$unit"); do
    mkdir -p "$root$(dirname "$exec_path")"
    [ -e "$root$exec_path" ] || { printf '#!/bin/sh\n' >"$root$exec_path"; chmod 755 "$root$exec_path"; }
  done
  cp "$unit" "$root/etc/systemd/system/"
  # Other units in the copy may point outside the root; only what concerns this unit is shown.
  set +e
  out=$(systemd-analyze verify --root="$root" --man=no "$name" 2>&1)
  status=$?
  set -e
  # verify exits 0 on settings it ignores, so any line about this unit is a failure too.
  mine=$(echo "$out" | grep -F "${name%.service}" || true)
  [ -n "$mine" ] && echo "$mine" >&2
  if [ $status -eq 0 ] && [ -z "$mine" ]; then
    echo "verify: $name accepted"
  else
    echo "verify: $name not accepted" >&2
    failed=1
  fi
done
# Only what concerns the unit counts, as above.
judge() {
  local name=$1 status=$2 out=$3 mine
  mine=$(echo "$out" | grep -F "${name%.service}" || true)
  [ -n "$mine" ] && echo "$mine" >&2
  if [ "$status" -eq 0 ] && [ -z "$mine" ]; then echo "verify: $name accepted"; else echo "verify: $name not accepted" >&2; failed=1; fi
}

for name in corn-control-agent.service; do
  user=$root/user
  mkdir -p "$user"
  for exec_path in $(sed -n 's/^ExecStart\(Pre\)\{0,1\}=[-+!@:]*\([^ ]*\).*/\2/p' "$here/$name"); do
    mkdir -p "$root$(dirname "$exec_path")"
    [ -e "$root$exec_path" ] || { printf '#!/bin/sh\n' >"$root$exec_path"; chmod 755 "$root$exec_path"; }
  done
  sed "s|^\(ExecStart\(Pre\)\{0,1\}=[-+!@:]*\)/|\1$root/|" "$here/$name" >"$user/$name"
  set +e
  out=$(systemd-analyze verify --user --man=no "$user/$name" 2>&1)
  status=$?
  set -e
  judge "$name" "$status" "$out"
done

env_file=$here/60-corn-control.conf
if grep -vE '^(#.*|[A-Z_][A-Z0-9_]*=[^ ]*|)$' "$env_file" >&2; then
  echo "verify: ${env_file##*/} not accepted" >&2
  failed=1
else
  echo "verify: ${env_file##*/} accepted"
fi
exit $failed
