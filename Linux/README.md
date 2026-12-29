# corn-control on Linux

The Linux daemon `corn-controld` runs as root under systemd. It holds the configuration, the locks, the schedule
and trusted time, answers `cornctl` over a Unix socket and closes the applications an active block catches. The
rules are the macOS daemon's (`CornCore`); the Linux parts live in `CornCore/Sources/corn-controld` and
`CornCore/Sources/CornSocket`, which the package declares on Linux only.

DNS filters, the firewall, browser policies, the agent (browsers, allowances, notifications) and a package come
later. Until then:

- filter, migration and uninstall requests answer that they are not available on Linux;
- there is no agent, so the daemon always sees it as silent: a block with an allowance blocks as if the allowance
  were used up, and the browser part of the backstop is off (`LinuxBrowserBackstop`).

## Build and install

```sh
cd CornCore && swift build -c release --product corn-controld && swift build -c release --product cornctl
sudo install -m 755 .build/release/corn-controld .build/release/cornctl /usr/local/bin/
sudo install -m 644 ../Linux/corn-controld.service /etc/systemd/system/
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
| `corn-controld --dev DIR` | a dev daemon in the foreground as the current user, store and socket (`DIR/daemon.sock`) in `DIR`; `cornctl --dev DIR` reaches it |

## Who may connect

The kernel's credentials of each client (`SO_PEERCRED`): root and the owner are served, anyone else is refused.
Requests only the agent sends (usage reports) are refused until there is a Linux agent; then they are taken only
from its root-owned installed executable. Unlike the macOS code-signature check, any program the owner runs can
send what `cornctl` sends; the lock rules apply to all of it. One user's clients hold at most 16 connections at
once, and the last 8 of the 64 are kept for root, so idle clients never lock root out.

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
- `Linux/verify-unit.sh` checks the unit with `systemd-analyze verify` without installing it.
