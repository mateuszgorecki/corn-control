#!/usr/bin/env bash
# Checks Linux/corn-controld.service with `systemd-analyze verify` without installing anything: the unit is
# verified inside a throwaway root holding a copy of the host's system units and a placeholder executable at the
# unit's ExecStart path (verify insists the executable exists). Exit 0 = accepted.
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
unit=$here/corn-controld.service
root=$(mktemp -d "${TMPDIR:-/tmp}/corn-control-unit.XXXXXX")
trap 'rm -rf "$root"' EXIT
exec_path=$(sed -n 's/^ExecStart=\([^ ]*\).*/\1/p' "$unit")
mkdir -p "$root$(dirname "$exec_path")" "$root/etc/systemd/system" "$root/usr/lib/systemd"
printf '#!/bin/sh\n' >"$root$exec_path"
chmod 755 "$root$exec_path"
cp -r /usr/lib/systemd/system "$root/usr/lib/systemd/"
cp "$unit" "$root/etc/systemd/system/"
# Other units in the copy may point outside the root; only what concerns this unit is shown.
set +e
out=$(systemd-analyze verify --root="$root" --man=no corn-controld.service 2>&1)
status=$?
set -e
# verify exits 0 on settings it ignores, so any line about this unit is a failure too.
mine=$(echo "$out" | grep -F "corn-controld" || true)
[ -n "$mine" ] && echo "$mine" >&2
if [ $status -eq 0 ] && [ -z "$mine" ]; then echo "verify: corn-controld.service accepted"; exit 0; fi
echo "verify: corn-controld.service not accepted" >&2
exit 1
