#!/usr/bin/env bash
# Checks a built package in the image it was packed in (Linux/build-package.sh runs it): every library resolves, the
# units and the desktop entry name files of the package, and namcap reports nothing that isn't explained here.
#   check-package.sh PACKAGE
set -euo pipefail
package=$(readlink -f "$1")
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
tar -xf "$package" -C "$root"
bad=0
fail() { echo "check-package: $*"; bad=1; }

for program in "$root"/usr/bin/{corn-controld,cornctl,corn-control-agent,corn-control}; do
  if ldd "$program" | grep 'not found'; then fail "$(basename "$program"): a library is missing"; fi
  # Nothing of the Swift toolchain may be needed on the computer it is installed on.
  if ldd "$program" | grep -i swift; then fail "$(basename "$program") needs the Swift runtime"; fi
done
if grep -rIl /usr/local "$root"/usr/lib/systemd/*/*.service | xargs -r grep -H '^[^#].*/usr/local'; then
  fail "a unit still names /usr/local"
fi
while IFS= read -r path; do
  [ -x "$root$path" ] || [ -x "$path" ] || fail "a unit starts $path, which isn't there"
done < <(grep -rhoP '^ExecStart=\K\S+' "$root/usr/lib/systemd")

# namcap warns without a fault here about the programs corn-control starts instead of linking to ("may not be needed":
# dnscrypt-proxy, nftables, iproute2, systemd, util-linux and the scripts' tools; at-spi2-core is asked over D-Bus) and
# about libraries GTK's pkg-config names for the window ("Unused shared library"). It has no error to explain.
# It looks for a script's interpreter in PATH and then for that path in the installed packages. In the image's own PATH
# bash comes first as /usr/sbin/bash, through the link /usr/sbin, which no package lists: "uninstalled dependency".
report=$(PATH=/usr/bin namcap "$package")
sed 's/^/namcap: /' <<<"$report"
if grep -q ' E: ' <<<"$report"; then fail "namcap found an error"; fi
exit $bad
