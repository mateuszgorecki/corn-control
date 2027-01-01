#!/usr/bin/bash
# Takes down what corn-controld set up in the system, without corn-controld: it works the same while the daemon runs,
# is broken or is missing. The package installs it as /usr/lib/corn-control/release.
#
#   release all          everything, before the package's files go (pacman -R): the daemon and the agents, the firewall
#                        table, the DNS drop-ins, the VPN links' DNS, the resolver and its cache, the browser policies.
#                        /var/lib/corn-control stays (the configuration, the locks, the statistics).
#   release boot         corn-control-rescue.service, once per boot and only while system DNS is pinned: gives DNS back
#                        when nothing answers on 127.0.0.1 and the daemon doesn't run (disabled, masked, can't start)
#                        or dnscrypt-proxy is gone. A daemon that ran in this boot ends it: from then on stopping or
#                        killing the daemon never drops the pin, only a reboot without it does.
#   release no-resolver  pacman's hook after dnscrypt-proxy was removed: gives DNS back at once.
#   release dns          gives DNS back now.
#
# What the daemon writes, and how it takes it down itself: LinuxResolverSystem.swift, PolicyFiles.swift. The steps here
# are the same; CornLinuxTests/ReleaseScriptTests.swift runs this script on files those write.
set -uo pipefail

# Tests only: a folder that stands for /, with the system's programs replaced through PATH.
root=${CORN_RELEASE_ROOT:-}
[ -n "$root" ] || export PATH=/usr/bin:/usr/sbin
export LC_ALL=C.UTF-8

store=$root/var/lib/corn-control
resolved_dropin=$root/etc/systemd/resolved.conf.d/zz-corn-control.conf
nm_dropin=$root/etc/NetworkManager/conf.d/zz-corn-control.conf
cleared_links=$store/resolver/cleared-links.json
header='# Managed by corn-controld; removed when DNS protection is off.'
proxy=$root/usr/bin/dnscrypt-proxy
problems=0

say() { echo "corn-control: $*"; }
problem() { problems=$((problems + 1)); say "$*" >&2; }
# Whether systemd runs this system (not in a chroot, where only files are put right).
live() { [ -n "$root" ] || [ -d /run/systemd/system ]; }
active() { live && systemctl is-active -q "$1"; }

# --- DNS ---

ours() { local first; [ -f "$1" ] && IFS= read -r first <"$1" && [ "$first" = "$header" ]; }
pinned() { ours "$resolved_dropin" || ours "$nm_dropin"; }
table_there() { nft list table inet corn_control >/dev/null 2>&1; }
only_local() { resolvectl dns 2>/dev/null | grep -qE '^ *Global: 127\.0\.0\.1 *$'; }
restart_resolved() {
  systemctl restart systemd-resolved.service && active systemd-resolved.service && return
  systemctl reset-failed systemd-resolved.service 2>/dev/null
  systemctl start systemd-resolved.service && active systemd-resolved.service
}

# The strings inside a JSON array ($1), into the array `strings`. The JSON here is JSONEncoder's: links' names,
# addresses and domains, and folders.
json_string='"(([^"\\]|\\.)*)"'
strings=()
read_strings() {
  local rest=$1 s
  strings=()
  while [[ $rest =~ $json_string ]]; do
    s=${BASH_REMATCH[1]}
    rest=${rest#*"${BASH_REMATCH[0]}"}
    s=${s//\\\//\/}; s=${s//\\\"/\"}; s=${s//\\\\/\\}
    strings+=("$s")
  done
}

# The values of link $2 named $3 in the `resolvectl dns|domain|default-route` output $1; fails without that link.
link_values() {
  local line
  line=$(grep -E "^ *Link $2 \(" <<<"$1" | head -1)
  line=${line#"${line%%[! ]*}"}
  [[ $line == "Link $2 ($3):"* ]] || return 1
  line=${line#"Link $2 ($3):"}
  read -r line <<<"$line"
  echo "$line"
}
same_words() { [ "$(tr ' ' '\n' <<<"$1" | sort -u)" = "$(tr ' ' '\n' <<<"$2" | sort -u)" ]; }

# Gives link $1 named $2 its servers ($3), domains ($4) and default route ($5: true, false or nothing) back, unless
# someone else set it since (`LinuxResolverSystem.stepsBack`).
give_back_link() {
  local index=$1 name=$2 servers=$3 domains=$4 route=$5 dns domain routes servers_now domains_now changed='' want
  local -a words
  dns=$(resolvectl dns) && domain=$(resolvectl domain) && routes=$(resolvectl default-route) || return 1
  # Gone, or another link: a VPN that reconnected gets its DNS from whoever brings it up.
  servers_now=$(link_values "$dns" "$index" "$name") || return 0
  domains_now=$(link_values "$domain" "$index" "$name")
  [ -z "$servers_now" ] || same_words "$servers_now" "$servers" || return 0
  [ -z "$domains_now" ] || same_words "$domains_now" "$domains" || return 0
  if ! same_words "$servers_now" "$servers"; then
    read -ra words <<<"$servers"; changed=1
    resolvectl dns "$index" "${words[@]}" || return 1
  fi
  if ! same_words "$domains_now" "$domains"; then
    read -ra words <<<"$domains"; changed=1
    resolvectl domain "$index" "${words[@]}" || return 1
  fi
  case "$route" in true) want=yes ;; false) want=no ;; *) return 0 ;; esac
  if [ -n "$changed" ] || [ "$(link_values "$routes" "$index" "$name")" != "$want" ]; then
    resolvectl default-route "$index" "$want" || return 1
  fi
}

give_back_links() {
  [ -f "$cleared_links" ] || return 0
  local json object index name servers domains route try
  local name_field='"name":("([^"\\]|\\.)*")'
  local servers_field='"servers":\[(("([^"\\]|\\.)*",?)*)\]' domains_field='"domains":\[(("([^"\\]|\\.)*",?)*)\]'
  json=$(<"$cleared_links")
  while [[ $json =~ \{([^{}]*)\} ]]; do
    object=${BASH_REMATCH[1]}
    json=${json#*"${BASH_REMATCH[0]}"}
    [[ $object =~ \"index\":([0-9]+) ]] || continue
    index=${BASH_REMATCH[1]}
    [[ $object =~ $name_field ]] || continue
    read_strings "${BASH_REMATCH[1]}"; name=${strings[0]}
    servers=''; domains=''; route=''
    if [[ $object =~ $servers_field ]]; then read_strings "${BASH_REMATCH[1]}"; servers=${strings[*]}; fi
    if [[ $object =~ $domains_field ]]; then read_strings "${BASH_REMATCH[1]}"; domains=${strings[*]}; fi
    if [[ $object =~ \"defaultRoute\":(true|false) ]]; then route=${BASH_REMATCH[1]}; fi
    for try in 1 2 3; do
      if give_back_link "$index" "$name" "$servers" "$domains" "$route"; then break; fi
      if [ "$try" = 3 ]; then problem "can't give $name its DNS back: reconnect it"; else sleep 1; fi
    done
  done
  rm -f "$cleared_links"
}

# The daemon's order: the firewall, NetworkManager, systemd-resolved, the links, and the resolver last, when nothing
# asks it any more.
release_dns() {
  local nm='' resolved=''
  if live && table_there; then
    nft delete table inet corn_control || problem "can't delete the firewall table inet corn_control"
  fi
  if ours "$nm_dropin"; then rm -f "$nm_dropin" && nm=1; fi
  if ours "$resolved_dropin"; then rm -f "$resolved_dropin" && resolved=1; fi
  if pinned; then problem "can't remove $resolved_dropin or $nm_dropin"; fi
  if live; then
    if [ -n "$nm" ] && active NetworkManager.service; then
      systemctl reload NetworkManager.service || problem "NetworkManager didn't reload"
    fi
    # Also when the drop-in went earlier but systemd-resolved wasn't restarted since.
    if [ -n "$resolved" ] || { active systemd-resolved.service && only_local; }; then
      restart_resolved || problem "systemd-resolved doesn't start: see journalctl -u systemd-resolved"
    fi
    if active systemd-resolved.service; then give_back_links; resolvectl flush-caches; fi
    systemctl stop corn-control-dns.service 2>/dev/null
    systemctl reset-failed corn-control-dns.service 2>/dev/null
  fi
  if [ -n "$nm$resolved" ]; then say "system DNS is the system's own again"; fi
}

# --- at boot, and after dnscrypt-proxy went ---

# The daemon's own test (`binaryVersion`): with a dnscrypt-proxy that doesn't run it never pins DNS.
resolver_usable() { "$proxy" -version >/dev/null 2>&1; }

# Whether anything answers a query on 127.0.0.1:53: the A record of corn-control-probe.test, a name dnscrypt-proxy
# answers itself, so it also works offline.
answers() {
  local reply
  # shellcheck disable=SC2016
  reply=$(timeout 2 bash -c 'exec 3<>/dev/udp/127.0.0.1/53 &&
    printf "\x43\x43\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x12corn-control-probe\x04test\x00\x00\x01\x00\x01" >&3 &&
    head -c 2 <&3' 2>/dev/null)
  [ "$reply" = CC ]
}

# The daemon has run for 20 s in one go: it starts, so the pin is its business again and it fails closed.
settle=20
daemon_settled() {
  local state='' started=0 up line
  while IFS= read -r line; do
    case "$line" in
      ActiveState=*) state=${line#*=} ;;
      ExecMainStartTimestampMonotonic=*) started=${line#*=} ;;
    esac
  done < <(systemctl show -p ActiveState -p ExecMainStartTimestampMonotonic corn-controld.service)
  read -r up _ </proc/uptime
  [ "$state" = active ] && [ $((${up%.*} - started / 1000000)) -ge $settle ]
}

# Longer than one restart of the daemon plus `settle`, so a daemon killed once while the system boots keeps the pin.
patience=45
boot() {
  local since=$SECONDS
  while pinned; do
    if answers; then
      # Names work. A daemon that doesn't last may still leave them dead, so look on for a while.
      since=$SECONDS
      if daemon_settled || [ $SECONDS -ge 300 ]; then return; fi
    elif resolver_usable && daemon_settled; then
      return
    elif [ $((SECONDS - since)) -ge $patience ]; then
      if resolver_usable; then
        say "corn-controld doesn't run and nothing answers DNS on 127.0.0.1: giving system DNS back"
      else
        say "$proxy is missing or doesn't run, and nothing answers DNS on 127.0.0.1: giving system DNS back"
      fi
      release_dns
      return
    fi
    sleep 5
  done
}

no_resolver() {
  # A guard pass of the daemon that began before the removal may still pin DNS: look again.
  local try
  for try in 1 2 3; do
    if [ -e "$proxy" ] || ! { pinned || { live && table_there; }; }; then return; fi
    if [ "$try" = 1 ]; then say "dnscrypt-proxy is gone: the DNS filters are off until it is installed again"; fi
    release_dns
    sleep 3
  done
}

# --- the rest, for the package's removal ---

# Stops a unit, by force after 10 s.
stop_unit() {
  live || return 0
  systemctl stop --no-block "$1" 2>/dev/null
  local i
  for ((i = 0; i < 50; i++)); do
    case "$(systemctl is-active "$1" 2>/dev/null)" in active | activating | deactivating | reloading) sleep 0.2 ;; *) break ;; esac
  done
  if [ "$i" = 50 ]; then systemctl kill --signal=SIGKILL "$1"; systemctl stop "$1"; fi
  systemctl reset-failed "$1" 2>/dev/null
  return 0
}

# Runs a command as user $1 (a uid). `systemctl --user` reaches the user's manager; without one it only changes files.
as_user() {
  local uid=$1 home; shift
  home=$(getent passwd "$uid" | cut -d: -f6)
  if [ -S "$root/run/user/$uid/systemd/private" ]; then
    timeout 20 runuser -u "$(id -nu "$uid")" -- env HOME="$home" XDG_RUNTIME_DIR="/run/user/$uid" "$@"
  else
    timeout 20 runuser -u "$(id -nu "$uid")" -- env HOME="$home" SYSTEMD_OFFLINE=1 "$@"
  fi
}

release_agents() {
  local uid owner='' d exe
  if [ -f "$store/owner" ]; then read -r owner <"$store/owner"; fi
  for uid in $({ for d in "$root"/run/user/*/; do basename "$d"; done; echo "$owner"; } | grep -xE '[1-9][0-9]*' | sort -u); do
    id -nu "$uid" >/dev/null 2>&1 || continue
    as_user "$uid" systemctl --user --now disable corn-control-agent.service >/dev/null 2>&1 \
      || as_user "$uid" systemctl --user disable corn-control-agent.service >/dev/null 2>&1
    as_user "$uid" systemctl --user reset-failed corn-control-agent.service >/dev/null 2>&1
    # The agent's record of the notices it posted.
    # shellcheck disable=SC2016
    as_user "$uid" sh -c 'rm -rf "$HOME/.local/state/corn-control"' 2>/dev/null
  done
  # An open window has no daemon to talk to any more.
  for d in "$root"/proc/[0-9]*; do
    exe=$(readlink "$d/exe" 2>/dev/null) || continue
    case "$exe" in /usr/bin/corn-control | "/usr/bin/corn-control (deleted)") kill "${d##*/}" 2>/dev/null ;; esac
  done
}

# Whether $1 is below /etc and nothing on the way to it is a link: nothing is written through a link.
plain_path() {
  local p=$1
  [[ $p == "$root"/etc/* && $p != *..* ]] || return 1
  p=$(dirname "$p")
  while [ "$p" != "$root/etc" ]; do
    if [ -L "$p" ]; then return 1; fi
    p=$(dirname "$p")
  done
}

# Puts back every browser policy file the daemon took over, byte for byte and with its mode, or removes it where there
# was none; then removes the folders the daemon made, where they are empty.
release_policies() {
  local policies=$store/policies originals=$store/policies/originals record name file original folder tmp failed='' i
  for record in "$originals"/*.file; do
    [ -f "$record" ] || continue
    name=$(basename "$record" .file)
    file=$(<"$record")
    original=$originals/$name.json.orig
    if ! plain_path "$file"; then problem "$file is behind a link: left as it is"; failed=1; continue; fi
    if [ -f "$original" ]; then
      folder=$(dirname "$file"); tmp=$folder/.corn-control.tmp
      [ -d "$folder" ] || install -d -m 0755 "$folder"
      if ! { cp --preserve=mode "$original" "$tmp" && mv -fT "$tmp" "$file"; }; then
        rm -f "$tmp"
        problem "can't put $file back (it is kept in $original)"; failed=1; continue
      fi
    elif [ -f "$originals/$name.none" ]; then
      if ! rm -f "$file"; then problem "can't remove $file"; failed=1; continue; fi
    fi
    rm -f "$original" "$originals/$name.none" "$policies/$name.json" "$policies/$name.user.json" "$record"
  done
  if [ -f "$policies/folders.json" ]; then
    # Written outermost first, so they go in reverse.
    read_strings "$(<"$policies/folders.json")"
    for ((i = ${#strings[@]} - 1; i >= 0; i--)); do
      folder=${strings[i]}
      if plain_path "$folder/x" && [ -d "$folder" ]; then rmdir --ignore-fail-on-non-empty "$folder"; fi
    done
  fi
  if [ -z "$failed" ]; then rm -rf "$policies"; fi
}

release_all() {
  local unit
  stop_unit corn-control-rescue.service
  stop_unit corn-controld.service
  for unit in corn-controld corn-control-dns corn-control-rescue; do
    if [ "$(systemctl is-enabled $unit.service 2>/dev/null)" = masked ]; then systemctl unmask $unit.service 2>/dev/null; fi
  done
  systemctl disable corn-controld.service 2>/dev/null
  release_agents
  release_dns
  release_policies
  if live; then systemctl clean --what=cache corn-control-dns.service 2>/dev/null; fi
  rm -rf "$root/var/cache/corn-control-dns" "$root/var/cache/private/corn-control-dns" "$root/run/corn-control"
  # The daemon's unit makes this folder where it is missing.
  if [ -d "$root/etc/systemd/resolved.conf.d" ]; then rmdir --ignore-fail-on-non-empty "$root/etc/systemd/resolved.conf.d"; fi
}

[ -n "$root" ] || [ "$(id -u)" = 0 ] || { say "run it as root" >&2; exit 2; }

# pacman may run its scriptlets and hooks in a network namespace of their own (CachyOS's does): no firewall table is
# seen there, and the real one would stay and refuse all DNS. So go on in the system's.
if [ -z "$root" ] && live; then
  system_net=$(readlink /proc/1/ns/net 2>/dev/null)
  if [ -n "$system_net" ] && [ "$system_net" != "$(readlink /proc/self/ns/net)" ]; then
    if nsenter --net=/proc/1/ns/net true; then exec nsenter --net=/proc/1/ns/net /usr/bin/bash "$0" "$@"; fi
    problem "can't enter the system's network namespace: the firewall table inet corn_control may stay until a reboot"
  fi
fi

case "${1:-}" in
  all) release_all ;;
  boot) boot ;;
  no-resolver) no_resolver ;;
  dns) release_dns ;;
  *) echo "usage: release all|boot|no-resolver|dns" >&2; exit 2 ;;
esac
[ $problems = 0 ]
