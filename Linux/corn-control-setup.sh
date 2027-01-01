#!/usr/bin/bash
# The one step after installing the package, which can't know whose computer it is: sets the owner (the one user besides
# root the daemon serves), then enables and starts the daemon and the owner's agent. It switches no filter on, so
# system DNS stays as it is. Safe to run again. The package installs it as /usr/bin/corn-control-setup.
#
#   sudo corn-control-setup [USER]    USER: the one who called sudo, unless given
#   corn-control-setup --check [ROOT] only says what would win over the package's programs: what an installation by hand
#                                     left behind, and systemd drop-ins that start something else (exit 1 when there is
#                                     any), also in the owner's ~/.config/systemd/user. ROOT: the system's folder, /
#                                     unless given
set -uo pipefail
export PATH=/usr/bin:/usr/sbin

# The home folder of user $1 (a uid).
home_of() {
  if [ -n "$root" ]; then grep -m1 "^[^:]*:[^:]*:$1:" "$root/etc/passwd" 2>/dev/null; else getent passwd "$1"; fi | cut -d: -f6
}

# The user whose ~/.config/systemd/user `--check` looks at: the owner set before, else who called it.
checked_user() {
  local uid=''
  if [ -r "$root/var/lib/corn-control/owner" ]; then read -r uid <"$root/var/lib/corn-control/owner"; fi
  if ! [[ $uid =~ ^[1-9][0-9]*$ ]]; then uid=${SUDO_UID:-$(id -u)}; fi
  if [[ $uid =~ ^[1-9][0-9]*$ ]]; then echo "$uid"; fi
}

# An installation by hand (Linux/README.md, "Building by hand") wins over the package's files: /usr/local/bin comes
# first in PATH, and units in /etc over those in /usr/lib.
leftovers() {
  local f
  for f in /usr/local/bin/{corn-controld,cornctl,corn-control-agent,corn-control} /usr/local/lib/corn-control/release \
    /etc/systemd/system/{corn-controld,corn-control-dns,corn-control-rescue}.service /etc/systemd/user/corn-control-agent.service \
    /etc/environment.d/60-corn-control.conf /usr/local/share/applications/pl.mateusz.corncontrol.desktop \
    /usr/local/share/icons/hicolor/scalable/apps/pl.mateusz.corncontrol{,-offline}.svg \
    ${user_units:+"$user_units/corn-control-agent.service"}; do
    # A masked unit is a link to /dev/null, not a file of an installation.
    if [ -f "$root$f" ]; then printf '%q\n' "$root$f"; fi
  done
}

# Drop-ins that change what a unit of the package starts (`systemctl edit` writes them). Others, such as one that sets
# an environment variable, are the administrator's business. systemd also reads the folders of a name's beginnings
# (corn-.service.d) and of every service (service.d).
drop_ins() {
  local folder f
  for folder in "$root"/{etc,run}/systemd/{system,user} ${user_units:+"$root$user_units"}; do
    for f in "$folder"/{,corn-.,corn-control-.,corn-controld.,corn-control-dns.,corn-control-rescue.,corn-control-agent.}service.d/*.conf; do
      if [ -f "$f" ] && grep -qE '^[[:space:]]*ExecStart[[:space:]]*=' "$f"; then echo "$f"; fi
    done
  done
}

# Looks for both, also in the home folder of user $1 (a uid), if given.
user_units=''
check() {
  local status=0 home=''
  if [ -n "${1:-}" ]; then home=$(home_of "$1"); fi
  user_units=${home:+$home/.config/systemd/user}
  check_drop_ins || status=1
  check_leftovers || status=1
  return $status
}

check_drop_ins() {
  local files
  files=$(drop_ins)
  if [ -z "$files" ]; then return 0; fi
  echo "These systemd drop-ins change the program a unit of corn-control starts (ExecStart), so the package's may not run:"
  echo
  # shellcheck disable=SC2001
  sed 's/^/  /' <<<"$files"
  echo
  echo "Delete them, or the ExecStart lines in them, then:"
  echo
  echo "  sudo systemctl daemon-reload && systemctl --user daemon-reload"
  echo "  sudo corn-control-setup"
  echo
  return 1
}

check_leftovers() {
  local files
  files=$(leftovers)
  if [ -z "$files" ]; then return 0; fi
  echo "corn-control was installed by hand before, and those files win over the package's. Remove them first:"
  echo
  if grep -q '/systemd/user/corn-control-agent' <<<"$files"; then echo "  systemctl --user disable --now corn-control-agent"; fi
  if grep -q '/etc/systemd/system/corn-controld' <<<"$files"; then echo "  sudo systemctl disable --now corn-controld"; fi
  # shellcheck disable=SC2001
  echo "  sudo rm $(sed 's/$/ \\/' <<<"$files" | sed '2,$s/^/    /; $s/ \\$//')"
  echo "  sudo systemctl daemon-reload && systemctl --user daemon-reload"
  echo "  sudo corn-control-setup"
  echo
  echo "The configuration and the locks in /var/lib/corn-control stay, and DNS stays filtered meanwhile."
  return 1
}

fail() { echo "corn-control-setup: $*" >&2; exit 1; }

root=''
if [ "${1:-}" = --check ]; then root=${2:-}; root=${root%/}; check "$(checked_user)"; exit; fi
[ "$(id -u)" = 0 ] || fail "run it as root: sudo corn-control-setup"
[ $# -le 1 ] || fail "usage: sudo corn-control-setup [USER]"
user=${1:-${SUDO_USER:-}}
[ -n "$user" ] || fail "whose computer is it? sudo corn-control-setup USER"
uid=$(id -u "$user" 2>/dev/null) || fail "there is no user $user"
[ "$uid" != 0 ] || fail "the owner is an ordinary user, not root: sudo corn-control-setup USER"
user=$(id -nu "$uid")
check "$uid" || exit 1

corn-controld --set-owner "$user" >/dev/null || fail "can't set the owner"
systemctl daemon-reload
systemctl enable -q --now corn-controld.service || fail "can't start corn-controld (journalctl -u corn-controld)"

# The agent is the owner's own unit.
home=$(getent passwd "$uid" | cut -d: -f6)
as_owner() { runuser -u "$user" -- env HOME="$home" XDG_RUNTIME_DIR="/run/user/$uid" "$@"; }
agent="runs"
if [ -S "/run/user/$uid/systemd/private" ]; then
  as_owner systemctl --user daemon-reload
  as_owner systemctl --user enable -q --now corn-control-agent.service || fail "can't start $user's corn-control-agent"
else
  as_owner env SYSTEMD_OFFLINE=1 systemctl --user enable -q corn-control-agent.service || fail "can't enable $user's corn-control-agent"
  agent="starts when $user logs in"
fi

for _ in $(seq 50); do
  if as_owner cornctl status >/dev/null 2>&1; then
    echo "corn-control is ready for $user: the daemon runs, the agent $agent."
    echo "Log out and in once, so browsers start with the settings the agent needs to read their tabs."
    echo "Open corn-control from the launcher, or see: cornctl status"
    exit 0
  fi
  sleep 0.2
done
fail "corn-controld doesn't answer $user (systemctl status corn-controld)"
