#!/usr/bin/env bash
# Checks Linux/corn-controld.service and Linux/corn-control-dns.service with `systemd-analyze verify` without
# installing anything: each unit is verified inside a throwaway root holding a copy of the host's system units and
# placeholder executables at the units' ExecStart and ExecStartPre paths (verify insists they exist). Exit 0 = both
# accepted.
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
root=$(mktemp -d "${TMPDIR:-/tmp}/corn-control-unit.XXXXXX")
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/etc/systemd/system" "$root/usr/lib/systemd"
cp -r /usr/lib/systemd/system "$root/usr/lib/systemd/"
failed=0
for name in corn-controld.service corn-control-dns.service; do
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
exit $failed
