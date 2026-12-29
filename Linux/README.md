# corn-control on Linux

The Linux daemon `corn-controld` runs as root under systemd. It holds the configuration, the locks, the schedule
and trusted time, answers `cornctl` over a Unix socket and closes the applications an active block catches. The
rules are the macOS daemon's (`CornCore`); the Linux parts live in `CornCore/Sources/corn-controld` and
`CornCore/Sources/CornSocket`, which the package declares on Linux only.

It also runs the DNS filters with the macOS presets, through the distribution's `dnscrypt-proxy` (see DNS filters
below). Browser policies, the agent (browsers, allowances, notifications) and a package come later. Until then:

- migration from the macOS script answers that it is not available on Linux;
- there is no agent, so the daemon always sees it as silent: a block with an allowance blocks as if the allowance
  were used up, and the browser part of the backstop is off (`LinuxBrowserBackstop`).

## Build and install

```sh
cd CornCore && swift build -c release --product corn-controld && swift build -c release --product cornctl
sudo install -m 755 .build/release/corn-controld .build/release/cornctl /usr/local/bin/
sudo pacman -S --needed dnscrypt-proxy nftables     # or the distribution's packages of the same name
sudo install -m 644 ../Linux/corn-controld.service ../Linux/corn-control-dns.service /etc/systemd/system/
sudo corn-controld --set-owner "$USER"
sudo systemctl daemon-reload && sudo systemctl enable --now corn-controld
cornctl status
```

`--set-owner` writes the one user besides root the daemon serves to `/var/lib/corn-control/owner` (root only).
Configurations exported on macOS import here (`cornctl import --from FILE`).

## Files

| Path | What |
|---|---|
| `/var/lib/corn-control` | the store (root only), in the macOS format: `state.json`, `clock.json`, `heartbeat.json`, `stats.json`, plus `owner` |
| `/run/corn-control/daemon.sock` | the socket; who may talk is decided per connection |
| `/var/lib/corn-control/resolver` | the resolver's configuration, block lists and `corn_control.nft`, written by the daemon |
| `/var/cache/corn-control-dns` | the resolver unit's cache (the public resolver list) |
| `/etc/systemd/resolved.conf.d/zz-corn-control.conf`, `/etc/NetworkManager/conf.d/zz-corn-control.conf` | the DNS drop-ins while DNS protection is on |
| `corn-controld --dev DIR` | a dev daemon in the foreground as the current user, store and socket (`DIR/daemon.sock`) in `DIR`; `cornctl --dev DIR` reaches it |

## Who may connect

The kernel's credentials of each client (`SO_PEERCRED`): root and the owner are served, anyone else is refused.
Requests only the agent sends (usage reports) are refused until there is a Linux agent; then they are taken only
from its root-owned installed executable. Unlike the macOS code-signature check, any program the owner runs can
send what `cornctl` sends; the lock rules apply to all of it. One user's clients hold at most 16 connections at
once, and the last 8 of the 64 are kept for root, so idle clients never lock root out.

## DNS filters and the firewall

While a filter is on, the daemon keeps four things in place, in this order, and takes them down in reverse:

1. the resolver: `corn-control-dns.service` (shipped, not enabled; the daemon starts it) runs `/usr/bin/dnscrypt-proxy`
   on 127.0.0.1:53 with the configuration and block lists the daemon writes, as a user of its own with only
   `CAP_NET_BIND_SERVICE`. The distribution's `dnscrypt-proxy.service` is left alone. If something else listens on
   127.0.0.1:53, `cornctl status` names it and nothing is changed;
2. once the resolver answers, system DNS: a systemd-resolved drop-in that asks only 127.0.0.1 for every domain
   (`Domains=~.`), with no fallback, and a NetworkManager drop-in that keeps connections and VPNs from handing their
   DNS servers to systemd-resolved (`dns=none`). systemd-resolved stays on, so `/etc/resolv.conf` keeps pointing at
   its stub; it must come back up with the drop-in, or it is started once more, and if it still won't run they are
   taken back and it is started without them. Status says `running` only once a query to the server
   `/etc/resolv.conf` names gets a reply. A drop-in of the same name the daemon didn't write is never overwritten: DNS
   protection stays off and status says why;
3. the firewall: the nftables table `inet corn_control` refuses DNS (53) and DoT (853) that bypasses the resolver,
   and the well-known DoH servers, the rules of the macOS pf anchor. Other tables (ufw's, NetworkManager's) are not
   touched;
4. the guard, every 30 s: a flushed table, a deleted drop-in, a stopped resolver or a stopped systemd-resolved are
   put back. A resolver whose unit runs but that answers nothing, not even a name it answers itself (in `.test`),
   is restarted after three passes in a row, and status says `failed` until it answers again. Being offline (no
   upstream) causes no restart. Meanwhile system DNS stays pinned: once protection runs, it fails closed, as on
   macOS.

`cornctl uninstall` (after the cooldown) takes all of it down, removes the daemon's resolver files, the lists, the
resolver's cache and the drop-ins, and puts system DNS back as it was; anything it can't remove (a table nft can't
list, a cache `systemctl clean` leaves) keeps the uninstall pending and is tried again. The lock rules of filters
apply as on macOS. Afterwards no table, drop-in, store file or cache of the daemon's is left, and
`corn-control-dns.service` neither runs nor is enabled. The unit files stay installed, and `corn-controld` keeps
running on its uninstalled state (it sets nothing up) until the package is removed, which disables and removes both.

Limitations:

- System DNS is pinned only where systemd-resolved runs and `/etc/resolv.conf` names only loopback servers (its
  stub). Without systemd-resolved, or with a plain `/etc/resolv.conf` that names other servers, the daemon changes
  nothing about system DNS (it never writes `/etc/resolv.conf`; its sandbox doesn't let it). The resolver still
  runs. The firewall is loaded only if it can't cut off the DNS servers in use, which means `/etc/resolv.conf` names
  only 127.0.0.1, the resolver itself. Status then says `failed: only the firewall is on`. Otherwise status says
  `failed: DNS protection is off` with the reason, and the firewall stays off.
- If `dnscrypt-proxy` is removed, or the daemon is disabled and the machine reboots, while DNS is pinned, the
  drop-ins keep system DNS on 127.0.0.1 where nothing answers, so names don't resolve until the daemon runs with
  the resolver again or the drop-ins are removed. The package will handle that when it is removed; for now, run
  `cornctl uninstall` first.
- After a reboot, the table and the resolver come back when the daemon starts (`multi-user.target`), not earlier.
- A DNS server that a program asks directly on a port other than 53/853, or DoH to a server not on the list, is not
  refused (as on macOS).
- `corn-control-arch.sh`, if installed, keeps its own resolver and table; the daemon leaves DNS to it (status says so).

## App rules

- `.binary` and `.folder` rules match the executable's path (`/proc/PID/exe`). A binary deleted after it started is
  still matched by the path it had.
- A `.binary` rule for an exact path works anywhere, `/usr/bin` included. A `.folder` rule works for an app's own
  folder (`/usr/lib/<app>`, `/opt/<app>`, a game library). A `.folder` rule on a folder the whole system shares
  (`/`, `/usr`, `/usr/bin`, `/usr/lib`, `/usr/share`, `/bin`, `/opt`, `/etc` and the like, also when the rule's
  folder is a symlink to one) closes nothing: `cornctl list` marks it as not enforced on Linux.
- `.bundle` rules match their path only. A rule imported from macOS names an `.app`, which never runs here:
  `cornctl list` marks it as not enforced on Linux.
- Paths are compared without regard to case, as on macOS, so a rule can catch more on Linux's case-sensitive file
  systems than its exact spelling, never less.

Limitations:

- Scripts run by an interpreter (`/usr/bin/python3 game.py`) are the interpreter's process: a rule for the script
  doesn't match, and a rule for the interpreter closes every script it runs.
- Flatpak and other sandboxed apps run through their runtime's executables and are not matched.

## Never closed

Whatever a rule says, the Linux daemon spares the daemon itself and `cornctl` next to it, root and accounts below
1000 and `nobody` (login managers and their greeters), PID 1 and every process running PID 1's executable
(`systemd --user`), the processes listening on the session's Wayland, X11 or bus socket and every process above them
(the shell or wrapper that runs the compositor), and the package manager while it runs (`SessionGuard`). A compositor
whose Wayland socket has another name than `wayland-N` counts when it also drives the display (holds
`/dev/dri/cardN` open); a nested compositor in a window under such a name does not, so a rule can close it.

Leading a session spares nothing: anyone can start a program with `setsid`. A rule that names a shell therefore
closes a terminal's shell (or a login shell on a text console), which ends that terminal, never the graphical
session.

## Tests

- `swift test` in `CornCore` runs the unit tests (`CornLinuxTests` on Linux).
- `Linux/live-test.sh` builds both executables and runs the daemon as root in a throwaway, unprivileged Docker
  container with an owner and a third user.
- `Linux/verify-unit.sh` checks both units with `systemd-analyze verify` without installing them.
- `Linux/vm-test.sh ISO [OUT]` is the live test of DNS filters and the firewall on a real systemd system: it boots
  an Arch-based live ISO (CachyOS) in QEMU/KVM inside a Docker container, installs the daemon and both units in the
  guest and checks blocking, refusals, repairs, ufw, NetworkManager, a WireGuard VPN with its own DNS server,
  uninstalling, a forced reboot and a `kill -9` in the middle of a setup (`Linux/vm-guest.sh` lists every check).
  Nothing changes on the machine that runs it. `CORN_QEMU_IMAGE` names the container image with QEMU and OVMF.
  Checks marked "internet" need the guest's network (packages, the encrypted upstream).
