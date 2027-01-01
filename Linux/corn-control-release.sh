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

# Tests only: a folder that stands for /, also for /proc/timer_list, with the system's programs replaced through PATH.
# Never the real / and never for root, so nothing in the environment changes the programs or the waiting of a run on the
# system itself.
root=${CORN_RELEASE_ROOT:-}
if [ -n "$root" ] && { [ "$(/usr/bin/id -u)" = 0 ] || [ ! -d "$root" ] || [ "$root" -ef / ]; }; then
  echo "corn-control: CORN_RELEASE_ROOT is a test's folder, not $root, and never for root" >&2
  exit 2
fi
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

# The JSON here is what the daemon's JSONEncoder writes, without spaces: a list of strings, or of flat records.
json_string='"([^"\\]|\\.)*"'
json_strings="\\[($json_string(,$json_string)*)?\\]"
# Braces inside a string belong to the string: a link may be called `wg{vpn`.
json_record="\\{($json_string|[^\"{}])*\\}"

# What the JSON string $1 (with its quotes) says, into `text`; fails where it is no valid string.
text=''
unquote() {
  # A number or null is no name.
  [[ $1 == \"*\" && ${#1} -ge 2 ]] || return 1
  local in=${1#\"} c low
  in=${in%\"}
  text=''
  while [[ $in == *\\* ]]; do
    text+=${in%%\\*}; in=${in#*\\}
    c=${in:0:1}; in=${in:1}
    case "$c" in
      '"' | \\ | /) ;;
      b) c=$'\b' ;;
      f) c=$'\f' ;;
      n) c=$'\n' ;;
      r) c=$'\r' ;;
      t) c=$'\t' ;;
      u)
        c=${in:0:4}; in=${in:4}
        [[ $c =~ ^[0-9A-Fa-f]{4}$ && $c != 0000 ]] || return 1
        c=$((16#$c))
        if [ $((c >> 10)) = 54 ]; then
          # A character in two halves: D800 to DBFF, then DC00 to DFFF.
          [[ $in =~ ^\\u([dD][c-fC-F][0-9A-Fa-f]{2}) ]] || return 1
          low=$((16#${BASH_REMATCH[1]})); in=${in:6}
          c=$((0x10000 + ((c & 0x3FF) << 10) + (low & 0x3FF)))
        fi
        printf -v c '%08x' "$c"
        # shellcheck disable=SC2059
        printf -v c "\\U$c"
        ;;
      *) return 1 ;;
    esac
    text+=$c
  done
  text+=$in
}

# The strings of the JSON list $1, into `strings`; fails where it is anything else.
strings=()
read_strings() {
  local rest=$1 s
  strings=()
  [[ $rest =~ ^$json_strings$ ]] || return 1
  while [[ $rest =~ $json_string ]]; do
    s=${BASH_REMATCH[0]}
    rest=${rest#*"$s"}
    unquote "$s" || return 1
    strings+=("$text")
  done
}

# The record $1 of a cleared link (`LinkDNS`), into the caller's index, name, servers, domains and route. Fails where it
# can't be read, with what could be.
read_link() {
  local rest=${1#\{} key value have=''
  local field="^,?\"([A-Za-z]+)\":($json_string|$json_strings|[0-9]+|true|false|null)"
  index=''; name=''; servers=''; domains=''; route=''
  # The name and the index first: the keys come in any order, and a record that can't be read is still named.
  if [[ $rest =~ \"name\":($json_string) ]] && unquote "${BASH_REMATCH[1]}"; then name=$text; fi
  if [[ $rest =~ \"index\":([0-9]+) ]]; then index=${BASH_REMATCH[1]}; fi
  while [[ $rest =~ $field ]]; do
    key=${BASH_REMATCH[1]}; value=${BASH_REMATCH[2]}
    rest=${rest#"${BASH_REMATCH[0]}"}
    case "$key" in
      index) index=$value ;;
      name) unquote "$value" || return 1; name=$text ;;
      servers) read_strings "$value" || return 1; servers=${strings[*]}; have+=s ;;
      domains) read_strings "$value" || return 1; domains=${strings[*]}; have+=d ;;
      defaultRoute) route=$value ;;
    esac
  done
  [[ $rest == '}' && $index =~ ^[0-9]+$ && -n $name && ${#have} = 2 ]]
}

# Which VPNs to reconnect: those named in the JSON $1, whatever else of it can't be read.
links_named() {
  local rest=$1 value names='' field="\"name\":($json_string)"
  while [[ $rest =~ $field ]]; do
    value=${BASH_REMATCH[1]}
    rest=${rest#*"${BASH_REMATCH[0]}"}
    unquote "$value" || text=$value
    names+="$text, "
  done
  if [ -n "$names" ]; then echo "${names%, } and any other VPN that is up"; else echo "every VPN that is up"; fi
}

# The values of link $2 named $3 in the `resolvectl dns|domain|default-route` output $1; fails without that link.
link_values() {
  local line name unknown=$'\uFFFD'
  while IFS= read -r line; do
    line=${line#"${line%%[! ]*}"}
    [[ $line == "Link $2 ("*"):"* ]] || continue
    # The kernel allows no colon in a name, so the first "):" ends it.
    name=${line#"Link $2 ("}; name=${name%%"):"*}
    if [ "$name" != "$3" ]; then
      # The daemon saves a byte that isn't UTF-8 as U+FFFD; resolvectl prints the byte.
      [[ $3 == *"$unknown"* && $name == "${3%%"$unknown"*}"*"${3##*"$unknown"}" ]] || return 1
    fi
    read -r line <<<"${line#*"):"}"
    printf '%s\n' "$line"
    return 0
  done <<<"$1"
  return 1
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

# Gives every cleared link its DNS back and forgets it. A link that can't have it back, or whose record can't be read, is
# named and its record stays; a list that can't be read to its end stays as it is.
give_back_links() {
  [ -f "$cleared_links" ] || return 0
  local json rest record kept='' tmp='' try index name servers domains route
  json=$(<"$cleared_links")
  if ! active systemd-resolved.service; then
    problem "systemd-resolved isn't running, so no link has its DNS back: reconnect $(links_named "$json") ($cleared_links stays)"
    return
  fi
  rest=${json#\[}
  while [[ $rest =~ ^$json_record ]]; do
    record=${BASH_REMATCH[0]}
    rest=${rest#"$record"}
    if [[ $rest == ,\{* ]]; then rest=${rest#,}; fi
    if ! read_link "$record"; then
      problem "can't read what DNS ${name:-link ${index:-of an unknown number}} had: reconnect ${name:-every VPN that is up} (its record stays in $cleared_links)"
      kept+=,$record
      continue
    fi
    for try in 1 2 3; do
      if give_back_link "$index" "$name" "$servers" "$domains" "$route"; then break; fi
      if [ "$try" = 3 ]; then
        problem "can't give $name its DNS back: reconnect it (its record stays in $cleared_links)"
        kept+=,$record
      else
        sleep 1
      fi
    done
  done
  if [[ $json != '['* || $rest != ']' ]]; then
    problem "can't read all of $cleared_links, so it stays: reconnect $(links_named "$rest")"
  elif [ -z "$kept" ]; then
    rm -f "$cleared_links" || problem "can't remove $cleared_links"
  elif [ "[${kept#,}]" != "$json" ]; then
    if ! { tmp=$(mktemp "$cleared_links.XXXXXX") && printf '[%s]' "${kept#,}" >"$tmp" && mv -fT "$tmp" "$cleared_links"; }; then
      if [ -n "$tmp" ]; then rm -f "$tmp"; fi
      problem "can't write $cleared_links: it stays as it was"
    fi
  fi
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
    give_back_links
    if active systemd-resolved.service; then resolvectl flush-caches; fi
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

# Whole seconds the system has been awake since boot: the clock of systemd's ...TimestampMonotonic, which the daemon's
# start is compared with. /proc/uptime also counts the time asleep, so after a suspend a daemon that just started would
# look as if it had run for long, and the wait below would be over at once. Not bash's SECONDS either, which follow the
# clock: network time may set that by hours at boot.
uptime_now() {
  local now at ns rest
  while read -r now at ns rest; do
    if [ "$now $at $rest" = "now at nsecs" ]; then echo $((ns / 1000000000)); return; fi
  done <"$root/proc/timer_list"
  # Every kernel has the file above; without it a wait that may end early is better than one that never does.
  read -r ns _ <"$root/proc/uptime" && echo "${ns%.*}"
}

# The daemon has run for 20 s in one go: it starts, so the pin is its business again and it fails closed.
settle=20
daemon_settled() {
  local state='' started=0 line
  while IFS= read -r line; do
    case "$line" in
      ActiveState=*) state=${line#*=} ;;
      ExecMainStartTimestampMonotonic=*) started=${line#*=} ;;
    esac
  done < <(systemctl show -p ActiveState -p ExecMainStartTimestampMonotonic corn-controld.service)
  [ "$state" = active ] && [ $(($(uptime_now) - started / 1000000)) -ge $settle ]
}

# Longer than one restart of the daemon plus `settle`, so a daemon killed once while the system boots keeps the pin.
patience=45
boot() {
  local began since
  began=$(uptime_now); since=$began
  while pinned; do
    if answers; then
      # Names work. A daemon that doesn't last may still leave them dead, so look on for a while.
      since=$(uptime_now)
      if daemon_settled || [ $((since - began)) -ge 300 ]; then return; fi
    elif resolver_usable && daemon_settled; then
      return
    elif [ $(($(uptime_now) - since)) -ge $patience ]; then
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

# Removes the files a killed daemon had not renamed into place yet. It writes each under a random name that it records
# in the store before it makes the file (`UnfinishedFiles`), so what such a record names is the daemon's own, also cut
# off or empty. Anything else stays, and is named: a file without a record under a name like it isn't even looked at.
release_unfinished() {
  local record id file
  for record in "$store"/unfinished/*; do
    [ -f "$record" ] || continue
    id=$(basename "$record")
    file=$(<"$record")
    if ! [[ $id =~ ^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$ && ${file##*/} = ".corn-control-$id.tmp" ]] || ! plain_path "$file"; then
      problem "$record names no unfinished file of the daemon's (${file:-it is empty}): left as it is"; continue
    fi
    if [ -L "$file" ] || [ -e "$file" ]; then
      if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -O "$file" ]; then
        problem "$file isn't the file the daemon was writing: left as it is"; continue
      fi
      if ! rm -f "$file"; then problem "can't remove $file"; continue; fi
    fi
    rm -f "$record"
  done
  # A record that was itself being written: no file was made for it yet.
  rm -f "$store"/unfinished/.*.tmp
  if [ -d "$store/unfinished" ]; then rmdir --ignore-fail-on-non-empty "$store/unfinished"; fi
}

# Puts back every browser policy file the daemon took over, byte for byte and with its mode, or removes it where there
# was none; then removes the folders the daemon made, where they are empty. What can't be put back is named and stays in
# the store.
release_policies() {
  local policies=$store/policies originals=$store/policies/originals record name file original folder tmp failed='' i
  for record in "$originals"/*.file; do
    [ -f "$record" ] || continue
    name=$(basename "$record" .file)
    file=$(<"$record")
    original=$originals/$name.json.orig
    if ! plain_path "$file"; then
      problem "${file:-the file $record should name} is behind a link or not below /etc: left as it is"; failed=1; continue
    fi
    if [ -f "$original" ]; then
      folder=$(dirname "$file"); tmp=''
      [ -d "$folder" ] || install -d -m 0755 "$folder"
      # A new file under a name nothing else has, so nobody's file is overwritten or written through.
      if ! { tmp=$(mktemp "$folder/.corn-control.XXXXXX") && cp --preserve=mode "$original" "$tmp" && mv -fT "$tmp" "$file"; }; then
        if [ -n "$tmp" ]; then rm -f "$tmp"; fi
        problem "can't put $file back (it is kept in $original)"; failed=1; continue
      fi
    elif [ -f "$originals/$name.none" ]; then
      if ! rm -f "$file"; then problem "can't remove $file"; failed=1; continue; fi
    fi
    rm -f "$original" "$originals/$name.none" "$policies/$name.json" "$policies/$name.user.json" "$record"
  done
  # A damaged store: an original, or the note that there was none, without the record of its place.
  for record in "$originals"/*.orig "$originals"/*.none; do
    name=$(basename "${record%.*}" .json)
    if [ ! -f "$record" ] || [ -f "$originals/$name.file" ]; then continue; fi
    if [[ $record == *.orig ]]; then
      problem "can't tell where the browser policy kept in $record belongs: put it back by hand"
    else
      problem "can't tell where the daemon's browser policy for $name is ($originals/$name.file is missing): remove it by hand"
    fi
    failed=1
  done
  if [ -f "$policies/folders.json" ]; then
    # Written outermost first, so they go in reverse.
    if ! read_strings "$(<"$policies/folders.json")"; then
      problem "can't read which policy folders the daemon made ($policies/folders.json): they stay"; failed=1; strings=()
    fi
    for ((i = ${#strings[@]} - 1; i >= 0; i--)); do
      folder=${strings[i]}
      if plain_path "$folder/x" && [ -d "$folder" ]; then rmdir --ignore-fail-on-non-empty "$folder"; fi
    done
  fi
  if [ -z "$failed" ]; then rm -rf "$policies"; else say "$policies stays, with what couldn't be put back" >&2; fi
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
  # Only here, where the daemon is stopped: a running one may be about to rename them.
  release_unfinished
  release_policies
  if live; then systemctl clean --what=cache corn-control-dns.service 2>/dev/null; fi
  rm -rf "$root/var/cache/corn-control-dns" "$root/var/cache/private/corn-control-dns" "$root/run/corn-control"
  # /etc/systemd/resolved.conf.d stays, also empty: the daemon's unit makes it where it is missing, but nothing tells
  # afterwards who made it.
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
