# corn-control on Linux

The Linux daemon `corn-controld` runs as root under systemd. It holds the configuration, the locks, the schedule
and trusted time, answers `cornctl` over a Unix socket and closes the applications an active block catches. The
rules are the macOS daemon's (`CornCore`); the Linux parts live in `CornCore/Sources/corn-controld` and
`CornCore/Sources/CornSocket`, which the package declares on Linux only.

It also runs the DNS filters with the macOS presets (on Linux they start off: see "First start"), through the
distribution's `dnscrypt-proxy`, and keeps the
browsers' policies while DNS protection is on (see below). The agent `corn-control-agent` reads the browsers' tabs in
a Hyprland session, makes blocked pages go away, counts allowances while the user is there and shows notifications
(see "The agent"). On Arch-based systems it installs as a pacman package.

- Migration from the macOS script answers that it is not available on Linux.
- While the agent doesn't report, every allowance counts as used up, as on macOS.

## The package

### Build and install

```sh
git clone https://github.com/mateuszgorecki/corn-control && cd corn-control
Linux/build-package.sh                              # prints the package's path; needs only Docker and the internet
sudo pacman -U corn-control-*.pkg.tar.zst
sudo corn-control-setup                             # you are the owner; starts the daemon and the agent
```

Installing starts nothing and changes nothing: no DNS, no filter, no unit. `corn-control-setup` is the one step after
it, since a package can't know whose computer it is: it sets the one user besides root the daemon serves (who called
`sudo`, or `sudo corn-control-setup USER`), enables and starts `corn-controld`, and enables that user's agent. DNS
still stays as it is until a filter is switched on (see "First start"). Log out and in once afterwards, so browsers
start with the settings the agent needs to read their tabs.

`Linux/build-package.sh [COMMIT] [OUT]` builds a commit (`HEAD` unless given; uncommitted changes are not in it) in
containers, without root on the computer that builds: Release programs with Swift's runtime inside, for any x86-64
processor, also one without AVX2. It checks the programs' instructions (`Linux/check-baseline.py`), their libraries,
the units' paths and the package with `namcap` (`Linux/check-package.sh`, which explains the warnings that stay).
What it needs from the distribution are the package's dependencies, `dnscrypt-proxy` and `nftables` among them.

Each of the four programs carries Swift's runtime (about 62 MB a program, most of it the same Unicode tables; no debug
data). The package is packed so that those repeats count once: about 30 MB to download, 250 MB installed. One shared copy
of the runtime would save the disk space too, but then a program could start between two versions of it during an update,
or not at all without it. A blocker must come up at boot, so each program stands on its own.

The version is the repository's (`MARKETING_VERSION` in `project.yml`): `0.2.6` for the commit tagged `v0.2.6`,
`0.2.6.r12.gabc1234` for one 12 commits later, `0.2.7pre.r345.gabc1234` once the version was raised but not tagged.
pacman orders them that way. `CORN_PKGREL=2` packs the same version again as a newer package.

**Installed by hand before?** Files in `/usr/local` and `/etc/systemd` win over the package's, so an old daemon would
keep running unnoticed. `pacman -U` names the ones it finds with the command that removes them, `corn-control-setup`
refuses to go on while they are there, and `corn-control-setup --check` looks again. The same goes for systemd
drop-ins that change which program a unit of corn-control starts (`ExecStart`), also those for every service
(`service.d`) or a name's beginning (`corn-.service.d`): in `/etc/systemd`, `/run/systemd` and your own
`~/.config/systemd/user`, where an agent's unit of your own counts too.
The configuration and the locks stay.

### Moving from a Mac

1. On the Mac: `cornctl export --to corn-control.json`. It is the whole configuration (blocks, locks, filters, "not
   browsers") without statistics or running unlocks. If a filter's list address holds a sign-in (a user name or
   password, or a parameter named like a token, key or password), it writes nothing and names the filter;
   `--with-sign-ins` exports the address with its sign-in, so keep that file to yourself. A secret in the address's path
   isn't recognized. Copy the file over.
2. Here, after `sudo corn-control-setup`: open `corn-control`, main menu → **Import Configuration…**, choose the file,
   read the summary and press **Import**. In a terminal: `cornctl import --check --from corn-control.json` says what
   would happen and changes nothing, without `--check` it imports.
3. If Protection is on in the file, **DNS is filtered here from then on** (the summary says so first), and only an
   uninstall takes that down.
4. Choose the Linux app for each app rule of the Mac: **Choose App…** in the import's result, or later in the block's
   editor and in "Not Browsers…". Until then such a rule closes nothing. The Mac's rule stays beside the new one, so
   the file can go back to the Mac.

An import replaces the configuration that is here. It is refused, with the reason, where that would loosen a locked
block or filter.

### Update

`sudo pacman -U` with the newer package is all. The daemon and the agent go over to their new programs by themselves,
within a minute. Blocks, locks and filters hold meanwhile, DNS stays pinned (the resolver isn't restarted), and
neither the session nor a browser is closed. An open window goes on with its old program until it is closed.

### Remove

The window's main menu → **Uninstall…** (or `cornctl uninstall`) takes the blocks, the filters and the configuration
down by the rules of the locks: refused while something is locked, Protection with its 30-minute cooldown, which can be
cancelled. Then `sudo pacman -R corn-control` removes the package.

`sudo pacman -R corn-control` alone takes everything down before its files go, whatever state it is in (blocks and filters
on, a VPN up, a daemon that hangs, is disabled or can't start): the daemon and the agent, the firewall table, the DNS
drop-ins, a VPN's cleared DNS, the resolver with its cache, and the browser policies. A lock doesn't refuse it: who
removes packages is root. `/usr/lib/corn-control/release`, a shell script, does it without the daemon.

What it can't give back it names, and the removal goes on: reconnect a VPN it names, and that VPN has its DNS again. An
original browser policy it can't put back stays in `/var/lib/corn-control/policies`. An empty
`/etc/systemd/resolved.conf.d` may stay too, since nothing tells who made it.

`/var/lib/corn-control` stays: the configuration, the locks and the statistics. A new installation goes on with them,
locks included, after `sudo corn-control-setup`. To delete them too: `sudo rm -r /var/lib/corn-control`.

### No dead DNS

While filters are on, system DNS asks only 127.0.0.1, and the pin outlives the daemon: stopping or killing it changes
nothing about DNS. So that names still resolve when the resolver can't come back:

- **The daemon doesn't start at boot** (disabled, masked, a broken program, a missing library), or `dnscrypt-proxy` is
  gone: `corn-control-rescue.service` gives system DNS back about 45 s after it started. It runs at every boot in which
  DNS is pinned, needs nothing of the daemon's, and ends once the daemon has run for 20 s; from then on nothing short
  of a reboot without the daemon drops the pin.
- **`dnscrypt-proxy` is forced out** (`pacman -Rdd dnscrypt-proxy`; without `-dd` pacman refuses): a pacman hook gives
  system DNS back at once. Installed again, the filters come back by themselves.
- **The daemon runs but hangs**, and nothing answers on 127.0.0.1: the pin stays, also after a boot, because a daemon
  that runs counts as working. `sudo systemctl restart corn-controld` brings the filters back. If it doesn't, stop the
  daemon and give DNS back:

  ```sh
  sudo systemctl disable --now corn-controld
  sudo /usr/lib/corn-control/release dns
  ```

- **By hand**: `sudo /usr/lib/corn-control/release dns`. A running daemon pins DNS again within 30 s.

Everything here needs root, and so does getting around it: root can remove the package anyway.

## Building by hand

For work on corn-control itself. The unit files name `/usr/local`, where these commands put the programs; the package
rewrites them to `/usr`. Remove the package first, or these files win over it.

```sh
cd CornCore && swift build -c release --product corn-controld && swift build -c release --product cornctl
sudo install -m 755 .build/release/corn-controld .build/release/cornctl /usr/local/bin/
sudo pacman -S --needed dnscrypt-proxy nftables     # or the distribution's packages of the same name
sudo install -m 644 ../Linux/corn-controld.service ../Linux/corn-control-dns.service /etc/systemd/system/
sudo corn-controld --set-owner "$USER"
sudo systemctl daemon-reload && sudo systemctl enable --now corn-controld
cornctl status
```

So that a boot without a working daemon doesn't leave DNS dead (see "No dead DNS"):

```sh
sudo install -Dm 755 ../Linux/corn-control-release.sh /usr/local/lib/corn-control/release
sudo install -m 644 ../Linux/corn-control-rescue.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable corn-control-rescue
```

`--set-owner` writes the one user besides root the daemon serves to `/var/lib/corn-control/owner` (root only).
To take such an installation down, run
`sudo /usr/local/lib/corn-control/release all` and delete the files.

## The window

`corn-control` is a GTK 4 and libadwaita window with three sections, switched in the header or with Ctrl+1, Ctrl+2
and Ctrl+3 (Ctrl+N makes a new block or filter in the one shown):

- **Blocks**: the list with each block's switch, summary, activity and lock, the editor (sites, exceptions, apps,
  schedule, breaks and allowances, the lock), and the unlock dialog.
- **Filters**: the DNS filters with their state, lists and lock, and an editor for a filter's categories, own domains
  and lock. A locked filter opens through the same unlock dialog; while it is locked the daemon takes only stricter
  changes, and a loosening change it takes applies after its wait (the editor says when).
- **Statistics**: stops per day or per hour (Today, 7 days, 30 days), drawn by the window itself, with a legend and
  a pattern per block so it reads without colour; every value is also text (the chart's description, a tooltip per
  bar and the "Values" list) for screen readers. Below are the blocks' totals, the sites and apps stopped most, and
  the last stops. The section asks the daemon for new numbers every 5 s only while it is shown.

The main menu (F10) has **Import Configuration…** (see "Moving from a Mac"), **Browsers…** (the browsers the agent can't
read for want of their switch, see "Chromium's switch") and **Uninstall…** (its state and cooldown, cancelling, setting
up again, and the command that removes the package).

"Not Browsers…" in the header lists the apps that are never treated as browsers, and adds one typed or chosen from
the installed apps; what is stored is the program's real path, which is what the agent and the daemon match. Every
editor keeps a draft until "Save"; closing an editor, or the window (Ctrl+W), with unsaved changes asks first. It is
one more client of the daemon, like `cornctl`: the daemon decides what is allowed, the window shows its answers.
While it is open it asks the daemon for the state every 2 s; closed, it doesn't run at all.

The package has it. Built by hand it needs GTK 4 and libadwaita with their headers: `sudo pacman -S --needed gtk4 libadwaita` on Arch-based
systems, `sudo apt install libgtk-4-dev libadwaita-1-dev` on Debian or Ubuntu. The package builds the window only
where `/usr/include/libadwaita-1/adwaita.h` exists; `CORN_GTK=1` asks for it anyway (a build then fails without the
headers) and `CORN_GTK=0` leaves it out.

```sh
cd CornCore && swift build -c release --product corn-control
sudo install -m 755 .build/release/corn-control /usr/local/bin/
sudo install -Dm 644 ../Linux/pl.mateusz.corncontrol.desktop /usr/local/share/applications/pl.mateusz.corncontrol.desktop
sudo install -Dm 644 ../Linux/pl.mateusz.corncontrol.svg /usr/local/share/icons/hicolor/scalable/apps/pl.mateusz.corncontrol.svg
sudo install -Dm 644 ../Linux/pl.mateusz.corncontrol-offline.svg /usr/local/share/icons/hicolor/scalable/apps/pl.mateusz.corncontrol-offline.svg
corn-control                    # or from the launcher; a second start raises the open window
corn-control --dev DIR          # talks to a dev daemon (`corn-controld --dev DIR`)
```

The window uses the system's light or dark style. Apps added from the launcher's list become rules for the
program the entry starts (`Exec`, followed through links, a few known apps' scripts and small launcher programs, see
"Apps started by a script"); entries started through a sandbox or a helper (Flatpak, Snap, `env`, a shell,
`gtk-launch`, `xdg-open`, …) aren't listed, since closing the helper closes nothing. An entry started by any other
script is listed with "a rule would close nothing" and adds no rule. "Add Running App…" lists the user's running
programs (by their real executable, without interpreters and browsers' helper programs), and "Add Executable…" treats
a chosen script the same way.
Rules that don't close anything on Linux (a folder the whole system shares, a macOS app, an interpreter, a script)
say so in the editor; a macOS app's has "Choose App…" beside it.

## Files

| Path | What |
|---|---|
| `/var/lib/corn-control` | the store (root only), in the macOS format: `state.json`, `clock.json`, `heartbeat.json`, `stats.json`, plus `owner` |
| `/run/corn-control/daemon.sock` | the socket; who may talk is decided per connection |
| `/var/lib/corn-control/resolver` | the resolver's configuration, block lists and `corn_control.nft`, written by the daemon |
| `/var/cache/corn-control-dns` | the resolver unit's cache (the public resolver list) |
| `/etc/systemd/resolved.conf.d/zz-corn-control.conf`, `/etc/NetworkManager/conf.d/zz-corn-control.conf` | the DNS drop-ins while DNS protection is on |
| `/etc/{firefox,zen}/policies/policies.json`, `/etc/{chromium,brave,opt/chrome,opt/edge}/policies/managed/corn-control.json` | the browser policies while DNS protection is on |
| `/var/lib/corn-control/unfinished` | while the daemon writes a file below `/etc`: the temporary file's path, so one that a killed daemon left can be told from yours and removed |
| `/var/lib/corn-control/policies` | what the daemon needs to put the policy files back: the originals, its last copy, the user's layer, the folders it made |
| `/usr/lib/corn-control/release`, `corn-control-rescue.service` | give system DNS back without the daemon (see "No dead DNS"), and take everything down for `pacman -R` |
| `corn-controld --dev DIR` | a dev daemon in the foreground as the current user, store and socket (`DIR/daemon.sock`) in `DIR`; `cornctl --dev DIR` reaches it |

## Who may connect

The kernel's credentials of each client (`SO_PEERCRED`): root and the owner are served, anyone else is refused.
Requests only the agent sends (usage reports) are taken only from the installed agent (see "The agent"). Unlike the macOS code-signature check, any program the owner runs can
send what `cornctl` sends; the lock rules apply to all of it. One user's clients hold at most 16 connections at
once, and the last 8 of the 64 are kept for root, so idle clients never lock root out.

## The agent

`corn-control-agent` runs as a systemd user unit in the owner's graphical session. It reads the address of the page
every browser window shows, from outside the browser, over the accessibility bus (AT-SPI), and makes a page an active
block catches go away, also one caught only by its path or by "everything except". It gets the configuration from the
daemon (`PolicyFeed`) and reports to it regularly; those reports are the agent's heartbeat and say which
browsers it sees.

### Installing it by hand

The package has it, and `corn-control-setup` enables it. The agent talks D-Bus through the system's `libdbus-1`, so a native build needs its development files (found with
`pkg-config dbus-1`): part of `dbus` on Arch, `libdbus-1-dev` on Debian and Ubuntu.

```sh
cd CornCore && swift build -c release --product corn-control-agent
sudo install -o root -g root -m 755 .build/release/corn-control-agent /usr/local/bin/   # next to corn-controld
sudo install -m 644 ../Linux/corn-control-agent.service /etc/systemd/user/
sudo install -m 644 ../Linux/60-corn-control.conf /etc/environment.d/
systemctl --user daemon-reload && systemctl --user enable --now corn-control-agent
cornctl status
```

`60-corn-control.conf` gives the session `GNOME_ACCESSIBILITY=1` (Gecko browsers show their pages over AT-SPI only
with it) and `ACCESSIBILITY_ENABLED=1` (Chromium comes onto the accessibility bus only with it) from the next login.
For the session already running, the agent sets both in Hyprland itself (`hl.env`, or the `env` keyword of a classic
configuration; it asks again every 5 s while Hyprland is too busy to answer), so a browser Hyprland starts from then on
has them; a browser started earlier is read only after a restart. Chromium shows its pages only with a switch on its
command line (next section).
The agent never changes a browser's files or a package's: a browser started without what it needs counts as unreadable
(below), and `cornctl status` and the log say what it lacks.

### Chromium's switch

Chromium browsers show their pages only when they are started with `--force-renderer-accessibility`. While one runs
without it, the window says so: **Fix…** opens "Browsers", where one click adds the switch as a line to your own file of
that browser. What is in the file stays, **Undo** takes the line out again (also one you wrote yourself; the file stays,
even empty), and nothing changes without a click. Restart the browser afterwards. What works depends on how the package starts its browser:

| Browser (package) | Your file in `~/.config` |
|---|---|
| Chromium (`chromium`) | `chromium-flags.conf` |
| Google Chrome (`google-chrome`) | `chrome-flags.conf` |
| Brave (`brave-bin`) | `brave-flags.conf` |
| Brave Origin (`brave-origin-bin`) | `brave-origin-flags.conf` |
| Microsoft Edge (`microsoft-edge-stable-bin`) | `microsoft-edge-stable-flags.conf` |
| Ardia (`ardia-bin`) | none: start it with the switch |

Ardia reads no such file, and its `ARDIA_SWITCHES` variable doesn't bring the switch to the pages. The window gives the
commands to copy, which make a desktop entry of your own that starts it with the switch:

```sh
mkdir -p ~/.local/share/applications
sed -E 's#^(Exec=(/usr/bin/)?ardia)( .*)?$#\1 --force-renderer-accessibility\3#' /usr/share/applications/ardia.desktop > ~/.local/share/applications/ardia.desktop
```

Key bindings and scripts that start it need the switch as well. Any other Chromium browser gets the same advice in words.

The unit restarts the agent a second after it ends (`Restart=always`). It runs with `CAP_WAKE_ALARM` as an ambient
capability: the processes of a systemd session carry it, and the kernel hides a process's executable and environment
from a process that lacks a capability it has.

### Reading

- **Browsers.** A process of the owner is a browser when its executable has a browser engine beside it (Gecko's
  `libxul.so`; Chromium's resource packs without Electron's or CEF's files) or a `.desktop` file registers it for both
  `http` and `https`; mail clients on Gecko, entries in the categories of terminals, editors, IDEs and mail clients,
  and the user's not-a-browser list (by path, file name or desktop ID) are left out. A browser's helper processes
  (content processes, renderers) are not browsers, nor are the programs it ships beside its engine: crash helpers and
  reporters, sandbox helpers, graphics tests and updaters, by the names the current Arch packages of Firefox, Chromium
  and Vivaldi and the archives of Zen and Ardia give them. They are told by the executable's real path, never by the
  command line: Chromium's crash handler by its name (`…crashpad_handler`), the others only while the file and its
  folder belong to root and nobody else may write them, so a copy of a browser renamed to such a name in the user's
  folders still counts as a browser. The daemon's backstop uses the same test and reads the `.desktop` files itself
  (below).
- **Windows.** Each browser gets its own connection to the accessibility bus and its own queue, so a hung browser holds
  up only its own reads. A read of a browser may take 2 s in all, connecting to the bus and finding the browser on it
  included, and 0.75 s per request; a browser that doesn't answer in time counts as timed out, and after the tier
  tracker's limit as unreadable. libdbus connects to a bus socket without a time limit (a bus whose listen queue is
  full holds it), so the agent connects on a thread of its own and gives up at the deadline; while any such connect
  still hangs, the next one to the same bus fails at once instead of starting another.
- **Pages.** For every window the agent asks for its showing web documents in one request (`Collection.GetMatches`)
  and keeps those with no web document between them and the window: the tabs' own documents. A document inside
  another one (an iframe) is never taken for the tab. The address is the attribute the engine sets from the loaded
  document, never from its content: Gecko's `DocURL`, Chromium's `URI`. A page's text, its fields and its links are
  never read, so a field holding a blocked address in an allowed page changes nothing. A browser without `Collection`
  is walked breadth first, stopping at each web document (1500 objects per window at most).
- **When it reads.** When something changed: a focus, title, window open or close event from Hyprland
  (`.socket2.sock`), a new configuration, or a block starting or ending (all within a second); otherwise every 5 s as
  a safety poll. In between, only a browser whose last read wasn't answered is read every second (so it is found
  unreadable as fast as before), and the focused browser every 2 s while a web allowance counts and the user is there
  (the meter takes a front tab read at most 3 s ago); a browser whose bus connection went is read again at the next
  second, and when it went again, at the next event or safety poll. The processes are looked at when a window opens or
  closes, with a new configuration, and every 5 s however many focus and title events come (they move the reads, not
  that), so the `.desktop` entries' own refresh is reached too. Hyprland is asked over its sockets (`$XDG_RUNTIME_DIR/hypr/<instance>/`), never through `hyprctl`;
  after a restart under a new instance it is found again. Every window of every browser is read, not only the focused
  one. AT-SPI's own events are not used: a page that changes its address without changing its title is seen at the
  next safety poll.
- **Unreadable.** A browser whose window shows a page without a readable address, a window too large to search to the
  end (a blocked page found in it is acted on all the same), or a browser not on the accessibility bus is unreadable. It is closed only while a block needs to see paths or
  exceptions; with no such block it stays open. `cornctl status` names each browser with why.

### Acting

In order, each step read back:

1. The block page in the tab: not offered. No browser lets the agent set the address bar and then confirm over AT-SPI
   that the tab loaded what it set without typing into the window, so this step is skipped.
2. `Ctrl+W` to exactly the window that shows the page (Hyprland's `send_shortcut` with the window's address, which
   doesn't move the focus), and only while that window still shows the blocked address when read again right before.
   The window is the browser's compositor window with the title of the AT-SPI window; until the compositor shows that
   title (the browser is still switching tabs), nothing is sent and the agent reads again 0.15 s later, closing the
   browser after three such reads. Afterwards the window is read until the page is gone, for at most 1.5 s.
3. Otherwise the browser is closed (`SIGTERM`, then `SIGKILL`).

Nothing is typed into whatever has focus, and no window of another program is touched. The log names a page by host
and path only, never its query string.

### When the agent is silent

Without a report from the agent for 60 s, while a block needs to see paths or exceptions, the daemon closes every
browser it finds (the browser part of the backstop, `LinuxBrowserBackstop`), as on macOS: by its engine, by a
`.desktop` file, or because the agent reported it, never one on the user's not-a-browser list, even if the agent
reported it before. A browser's process counts whether or not it serves a Wayland socket of its own (Gecko's
`wayland-proxy-PID`); only the compositor's `wayland-N` spares a process.

The daemon reads the `.desktop` files itself, so a browser only a `.desktop` file names is closed without a report:
`/usr/local/share/applications` and `/usr/share/applications`, and the owner's `~/.local/share/applications`, which
root reads only as far as is safe there: no link is followed on the way into the folder or to a file, only regular
files of at most 64 KiB and 4000 files are read, and a program without a slash is looked up in the system's folders
only. An entry of the owner can add a browser, never take one away: a program a system entry registers stays a browser
under that entry's ID whatever the owner's entries say; a program only the owner's entry registers has no ID the
not-a-browser list could match (only system entries give IDs for it); and a program a system entry calls a terminal,
editor, IDE or mail client stays no browser, whatever an entry of the owner says. The folders are read again when
one changes, and at least every 60 s, so an entry edited in place counts within a minute. The agent reads its
`.desktop` files (`XDG_DATA_HOME` and `XDG_DATA_DIRS`) by the same rules.

### Idle time

An allowance counts only while the user is there, as on macOS: 180 s without input means idle. The agent asks the
compositor with Wayland's `ext-idle-notify-v1` on one connection that stays open (the socket the Hyprland instance in use
names in its `hyprland.lock`, else `WAYLAND_DISPLAY`): one notification after 180 s without input, then it only
reads, no polling. Version 2 of the protocol has a notification that ignores idle inhibitors (a playing video, a
program that keeps the screen on), so only the last input decides, as on macOS; a compositor with version 1 only gives
the one that honours them, and then an inhibitor keeps the user active (counts more, never less). From logind on the
system bus the agent takes the user's graphical session's `LockedHint` and `Active` and the manager's
`PrepareForSleep`: a locked screen, another session in front and suspend count as idle too (the meter never counts
more than 2 s for one tick, so time asleep never counts). Anyone on the system bus may send a signal of that shape
straight to the agent, so it takes them only from the connection that owns `org.freedesktop.login1` now (the sender
the bus stamps on a signal is the one part a peer can't make up), and follows that name to a restarted logind
through the bus's `NameOwnerChanged`. Every 60 s it reads the session's state and `PreparingForSleep` again, so a
missed or wrong signal holds at most that long. A locker that doesn't set `LockedHint` is noticed only after the
180 s without input. When the compositor can't say (no such protocol, no Wayland
socket, a connection that ended), the user counts as active and `cornctl status` says why on its `user:` line; the
agent connects again after 1 s, waiting up to 30 s while it keeps failing.

What a program of the owner can do to look idle:

- Set its session's `LockedHint` (`busctl call org.freedesktop.login1 /org/freedesktop/login1/session/auto
  org.freedesktop.login1.Session SetLockedHint b true`, which logind allows the session's owner): the agent counts no
  allowance until it is cleared. A locker that doesn't set it gives no gain either: the 180 s apply then.
- Point the agent at another Wayland socket: a forged `hyprland.lock`, or `WAYLAND_DISPLAY` in the user manager's
  environment together with no Hyprland instance, leads it to a compositor (or a nested one) that never sees input.
- Stop the agent's connection to the compositor or logind from working: then the user counts as active, which gains
  nothing.

Another user's program can't: logind's signals count only from logind, and the compositor's socket is the owner's.

The agent trusts the session it runs in, as it does for windows and the accessibility bus.

### Notifications

The agent posts the macOS notices with their texts and timing (`NoticePlanner`: a block starts in a few minutes,
started, ended; an allowance has a few minutes left or is used up) through `org.freedesktop.Notifications` on the session
bus. Each one is posted once: its key counts once the notification server took it and is kept in
`$XDG_STATE_HOME/corn-control/notices.json` (`~/.local/state/…`; in `--dev DIR`, `DIR/notices.json`), so a restart repeats
none. Without a notification server, or with one that refuses, a notice is tried again after 60 s, the wait doubling up
to an hour, and at once when the server takes another notification. Every post runs on a queue of its own and waits at
most 2 s, so a missing or hung server never holds up enforcement. The lead time is 5 minutes, or what
`CORN_NOTICE_LEAD_MINUTES` (1 to 120) in the agent's environment says.

What the agent closes is told as well, since no browser lets it show the block page: a closed tab ("News closed a tab":
the domain is blocked by the block), a browser closed because its blocked page wouldn't go, and a browser closed
because it can't be read ("News closed chromium", naming the block that needs to see paths or exceptions), with what
to do when it was started without the accessibility settings. The same notice
comes at most once in 10 minutes (a page that opens itself again), and at most 5 of them in a minute. Notices name the
block and at most the page's domain. A block's name is the user's text: the body is escaped when the server reads
markup in it (`body-markup`), and in the title `<`, `>` and `&` become look-alikes, since some servers read markup there
too.

### Tray icon

The agent also puts an icon on the status bar, through the bar's system tray (`org.kde.StatusNotifierItem` with a
`com.canonical.dbusmenu` menu, spoken by the agent's own D-Bus code). Its tooltip says how many blocks are active and
the least allowance left; while corn-controld can't be reached the icon is grey and struck through
(`pl.mateusz.corncontrol-offline`). The menu lists the active blocks with their state ("blocking", "12 min of
allowance left") and the daemon's problems, then "Open corn-control", which starts the window or raises the open one;
a click on the icon does the same. There is no Quit: the agent enforces the blocks.

The icon needs both icons installed (see the window above) and a bar with a tray. In Waybar that is the `tray`
module in `~/.config/waybar/config.jsonc`, for example:

```json
{ "modules-right": ["tray", "clock"], "tray": { "icon-size": 21, "spacing": 8 } }
```

In Noctalia it is the `tray` widget in a bar section of `~/.config/noctalia/config.toml`:

```toml
[bar.default]
end = [ "tray", "clock" ]
```

Most other bars have one too. Tested in `Linux/vm-test.sh --window`: Waybar 0.16.0 (menu, clicks, restarts) and
Noctalia 5.8.0 (registration and menu), both from Arch's repositories. The icon also comes as pixmaps (rendered from
the SVGs by `Linux/tray-pixmaps.sh`), which a bar draws when its image loader can't load the named icon. The agent
registers the icon with whoever owns
`org.kde.StatusNotifierWatcher` on the session bus, again each time that owner changes, so the icon appears when the
bar starts after the agent and comes back after the bar restarts; without a bar the agent goes on as before. Only the
bar may call the icon (the owner of the watcher's name or of an `org.kde.StatusNotifierHost-…` name); any other
caller is refused, and no call can change a block: the most a call can do is open the window. The window starts in a
systemd scope of its own (`systemd-run --user --scope`), so restarting the agent leaves it open, with the
compositor's Wayland socket when the agent's unit has none. The icon runs on its own thread, which sleeps until the
bus or a change wakes it; what it shows comes from what the agent has anyway, rounded to whole minutes, so the bar
hears of a change at most once a minute while nothing else happens.

### Who counts as the agent

The daemon takes usage reports only from a process running the installed agent: the executable `corn-control-agent`
next to `corn-controld`, a regular file owned by root that no one else may write. It reads the peer by pid from the
kernel when it accepts the connection and again at the request, and both reads must show the same process running the
agent: started before the connection was accepted (so a process that took over the pid later isn't taken for it), not
traced, and every file it maps executable root's, which shuts out `LD_PRELOAD`, `LD_AUDIT`, a library path into the
home folder and a `memfd`. The agent makes itself undumpable, so the owner can't attach to it or write its memory. A
dev daemon (`--dev`) takes reports from any client it serves.

What this leaves open:

- A program that connects, forks, and `exec`s the real agent in the parent before the daemon accepts the connection,
  while the forked child keeps the socket and writes the report. The kernel names the pid that connected, and from the
  accept on that pid runs the agent. The read at accept shrinks this to the moment between `connect` and `accept`,
  which a program can win only by racing the daemon, but can try again and again.
- A pid that comes round to the agent between a client's `connect` and the daemon's `accept`.
- The session the agent is started in, which it trusts: an accessibility bus or a Hyprland socket faked by the owner
  could show it other windows than the real ones.

### Findings

- AT-SPI needs the settings at the browser's start; neither Zen nor Chromium picks them up later.
- Walking Zen's tree object by object took about 1.2 s per read and kept the idle agent at about 7% of a CPU;
  `Collection.GetMatches` reads the same in 10–200 ms. Its match rule needs the attribute and interface match types
  set to "all" with empty sets: "invalid" matches nothing.
- Zen opens a link from another program in a window of its own, and a page's `window.open` in a background tab of the
  same window.
- Chromium ignores keys sent to a very small window (a tile of about 140×70 pixels): `Ctrl+W` then doesn't take and
  the agent closes the browser.
- Chromium rewrites its command line and environment (process titles), so only its accessibility switch is checked,
  in any word of its command line.
- Measured in the VM test (software rendering): from a blocked page showing to its tab gone, Zen 0.2–0.5 s and
  Chromium under 0.1 s. The idle agent used 1.5–3% of a CPU with both browsers open while it read them every second;
  reading on events with a 5 s safety poll (Release builds, the unit's cgroup, 60 s, Zen and Chromium open, two
  blocks active): 0.83% and 13 wake-ups per second, against 1.54% and 53 for the agent that read every second. A read
  of both browsers costs about 9 ms there; the rest, about 0.65%, is the 1 s tick and the 2 s exchange with the daemon
  (about 5 wake-ups per second), the same in both agents. The VM runs nested, where each wake-up is dear: on the host
  that part is about 0.15% (80–110 ms a minute, measured in a container against a dev daemon).

Limitations:

- Hyprland is the only compositor the agent knows; in another session it reads tabs but closes the browser instead
  of a tab.
- A browser engine other than Gecko or Chromium is read only if a `.desktop` file names it as a browser and its
  documents carry `DocURL` or `URI`.
- A browser gets no extra time after its start, as on macOS: after two reads in a row without an answer in time, or ten
  that show no page, it counts as unreadable.

## DNS filters and the firewall

### First start

The daemon's first start with an empty store adds the built-in filters (Adult, Ads & trackers, Malware, Protection),
each of them off, and says so in its log. macOS switches Adult and Protection on at once; on Linux nothing changes
until the user does: no resolver runs, systemd-resolved, NetworkManager, nftables and `/etc/resolv.conf` stay as they
were, and `cornctl status` says `resolver: off`. Switch a filter on in the window's Filters or with
`cornctl filters enable Adult`. Importing a file in which filters are on switches them on too, and says so.
A store that already holds filters gets only the Protection filter if it has none (it can't be deleted), switched off
too; a filter the user removed doesn't come back. After `cornctl uninstall --cancel` the built-in filters come back the same way, off.

### While a filter is on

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
   upstream) causes no restart; after two passes status says `failed: the resolver gets no answer from its upstream:
   no way out …`. Meanwhile system DNS stays pinned, and the pin and the firewall are still checked and put back at
   every pass: once protection runs, it fails closed, as on macOS. Protection that was never in place yet waits until
   the upstream answers.

To see whether the resolver reaches its upstream, the daemon asks it for a name no cache can hold
(`probe-NUMBER.example.com`, an A record, through the encrypted upstream like any other name). While all is well that
is at most one name every 5 minutes. One is asked at once on the first pass, when the resolver was started or
restarted, when the network links changed (a VPN, a kill switch, another network), and at every pass (30 s) after one
without an answer. The other passes ask only `corn-control-probe.test`, which the resolver answers itself. An upstream
that stops answering while no link changes is therefore noticed within about 5 minutes.

### With a VPN

The filters hold whether a VPN is off, comes up, reconnects, goes down or was up before a filter was switched on:

- a VPN that gives its link DNS servers for every domain (`~.` in `resolvectl domain`), through NetworkManager or
  by itself, would be asked besides 127.0.0.1. While DNS is pinned the daemon clears such a link's DNS
  (`resolvectl revert`) at every guard pass and keeps what it had in `/var/lib/corn-control/resolver`. The
  NetworkManager drop-in already keeps the VPN's connection from handing its servers over again. Until the link is
  cleared the firewall refuses the VPN's DNS servers on ports 53 and 853 of every interface but loopback, so a
  blocked name doesn't resolve through them. It doesn't refuse a VPN client's own forwarder on a loopback address or
  a server on another port: through those a blocked name can resolve for up to 30 s after each reconnect, until the
  next guard pass. A link that can't be cleared is named in the status and tried again at every pass;
- a kill switch (a link with a default route that leads nowhere, often with DNS `::1`) leaves the resolver without
  a way out: names don't resolve, blocked ones stay blocked, status says so, and everything resolves again by
  itself once it is gone;
- `/etc/resolv.conf` may be a plain file naming 127.0.0.53 and may be rewritten while the daemon runs. A moment in
  which it names no server counts as 127.0.0.1, as glibc reads it, so the pin stays;
- uninstalling with the VPN up gives its link its DNS servers, domains and default route back without a reconnect:
  NetworkManager hands them over again for its own connections once its drop-in is gone, and the daemon puts back
  what it cleared where the same link is still there and nothing set it since. A step that fails is tried again by
  the next pass or the next start of the daemon; after three tries in a row the daemon gives up, so the uninstall
  ends, and says so in its log. **Then reconnect that VPN**: until you do, its link has no DNS servers, and names only
  it knows don't resolve. A VPN that reconnected while DNS was pinned gets its DNS from whoever brings it up;
  if a VPN client of your own doesn't, reconnect it. After an uninstall, also reconnect a VPN whose client keeps its
  link when it disconnects or sets more than servers, domains and the default route on it (DNS over TLS, for
  example): the daemon puts back only those three. The filter with resolver settings (Protection) is always locked,
  so switching filters off never takes DNS down; only the uninstall does.

Don't set a VPN app's custom DNS to 127.0.0.1 on Linux. It isn't needed: the daemon pins system DNS itself. Some
apps add an IPv6 server with `~.` anyway, switch their own filtering off with it, and leave names unresolved once
the resolver is gone.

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
  drop-ins keep system DNS on 127.0.0.1 where nothing answers. The package handles both (see "No dead DNS"); an
  installation by hand needs `corn-control-rescue.service` for the reboot.
- After a reboot, the table and the resolver come back when the daemon starts (`multi-user.target`), not earlier.
- A DNS server that a program asks directly on a port other than 53/853, or DoH to a server not on the list, is not
  refused (as on macOS).
- `corn-control-arch.sh`, if installed, keeps its own resolver and table; the daemon leaves DNS to it (status says so).

## Browser policies

While DNS protection is on (a filter with resolver settings, cooldown included), the daemon keeps the browsers from
going around it, with the policies of the macOS daemon: encrypted DNS in the browser off, the `proxy` permission
blocked for extensions (Chromium: `vpnProvider` too), proxy settings locked to none (Chromium: direct), Firefox's
built-in VPN off, and Brave's VPN and Tor windows off. The files are written whether or not the browser is
installed, and taken back with protection, also by `cornctl uninstall`, which stays pending until they are.

- **Firefox and Zen** read one system file, `/etc/<app>/policies/policies.json` (`/etc/firefox`, `/etc/zen`: the
  folder is the browser's lowercased app name), and while it exists they ignore the `distribution/policies.json` in
  their install folder (`/usr/lib/firefox`; Zen: `/opt/zen-browser-bin` or `/usr/lib/zen-browser`). So the daemon
  writes the system file as three layers: the shipped file, then the user's own system file (what was there before,
  or what someone wrote over the daemon's file since), then its own keys on top. The shipped file is read again on
  every pass, so a package hook that rewrites it after an update (forced extensions, for example) is picked up within
  the guard interval. Keys are merged at every depth; a key the daemon sets (`DNSOverHTTPS`, `Proxy`,
  `ExtensionSettings."*".blocked_permissions`) wins whole.
- **Chrome, Chromium, Brave and Edge** read every file in their `policies/managed` folder. The daemon writes a file of
  its own there, `corn-control.json`, and never reads or changes the others. Ardia, a Chromium browser, reads
  Chromium's folder (`/etc/chromium/policies`, the only policy path in its binary), so the same file covers it.
- The guard puts back a file that was deleted or changed (keeping keys it didn't write), and a folder that was
  deleted, every 30 s. When protection goes, each file is restored byte for byte with its mode, or removed if there
  was none, and the folders the daemon made are removed once empty (a folder that holds something else by then
  stays); folders that were there keep their mode.
- A user's file that can't be read or isn't a JSON object is never overwritten: that browser keeps it, and
  `cornctl status` says `browser policies: failed: …` with the path. The same for a link: the daemon writes nothing
  through a symlink, neither the file nor a folder on the way below `/etc`.
- `cornctl status` shows `browser policies: written`, `off`, `failed: …`, or that `corn-control-arch.sh` keeps them
  (then the daemon touches nothing).
- The sandbox: `/etc` stays read-only to the daemon. The policy folders that exist when it starts are writable
  (`ReadWritePaths`); a missing one is made by a one-command transient unit (`systemd-run install -d -m 0755`, and
  `rmdir` when it goes) and opened in the daemon's sandbox with `systemctl bind`. Only these folders are ever made.

Limitations:

- An extension with its own entry in `ExtensionSettings` (a forced extension, for example) does not inherit
  `"*"."blocked_permissions"`, in Firefox and Chromium alike (per-extension settings replace the defaults; Chromium
  inherits only `installation_mode` and `update_url`). Forced extensions therefore keep working, and such an extension
  is not blocked from the `proxy` permission: only extensions without an entry of their own are.
- In a Chromium managed folder, when two files set the same policy the file whose name sorts last wins, and a
  dictionary policy such as `ExtensionSettings` is taken whole from it. A file that sorts after `corn-control.json`
  (`policy.json`, for example) can therefore override the daemon's keys; `chrome://policy` shows the conflict.
- A key the shipped file sets stays in the user's layer for good once someone writes over the daemon's file, since
  that whole file becomes the user's layer; a later change of the shipped file then can't remove it.
- Browsers read their policies when they start: a browser already running picks up a change at its next start.

## App rules

- `.binary` and `.folder` rules match the executable's path (`/proc/PID/exe`). A binary deleted after it started is
  still matched by the path it had.
- A `.binary` rule for an exact path works anywhere, `/usr/bin` included. A `.folder` rule works for an app's own
  folder (`/usr/lib/<app>`, `/opt/<app>`, a game library). A `.folder` rule on a folder the whole system shares
  (`/`, `/usr`, `/usr/bin`, `/usr/lib`, `/usr/share`, `/bin`, `/opt`, `/etc` and the like, also when the rule's
  folder is a symlink to one) closes nothing: `cornctl list` marks it as not enforced on Linux.
- `.bundle` rules match their path only. A rule imported from macOS names an `.app`, which never runs here: it is
  kept, `cornctl list` and the import say that it closes nothing, and "Choose App…" in the window adds the Linux app
  beside it.
- Paths are compared without regard to case, as on macOS, so a rule can catch more on Linux's case-sensitive file
  systems than its exact spelling, never less.

### Apps started by a script

Many apps start through a script (`/usr/bin/<app>` that ends in `exec /usr/lib/<app>/<app> "$@"`) or a small
launcher program. The process that runs is the program the launcher ends in, so that is what a rule must name. The
window's chooser (the launcher's list and "Add Executable…") never runs a launcher and never reads a script past its
`#!` line. It:

- knows the program behind the scripts of a few apps, by the script's real path (a symlink to one counts too):

  | Script | Program |
  |---|---|
  | `/usr/bin/ardia`, `/usr/lib/ardia/ardia-launch`, `/usr/lib/ardia/chrome` | `/usr/lib/ardia/ardia` |
  | `/usr/bin/firefox` (and `/usr/lib/firefox/firefox-bin`, a symlink to it) | `/usr/lib/firefox/firefox` |
  | `/usr/bin/zen-browser` | `/opt/zen-browser-bin/zen-bin` |

  It stores that program only while it is an executable regular file, no script and no interpreter, outside the
  folders the whole system shares; otherwise (the app moved in an update, say) it asks, as for any other script. A
  copy of one of these scripts elsewhere, or a script of the same name in another folder, is any other script;
- stores both rules for a small program (up to 64 KiB) that names one executable of its own name elsewhere (Arch's
  `/usr/bin/chromium` and `/usr/lib/chromium/chromium`): the launcher might be the app itself;
- for every other script, whatever it holds and wherever it lies, adds no rule and says that a rule would close
  nothing, offering "Add Running App…" (start the app, then choose it while it runs) or choosing its executable.

An interpreter (`sh`, `bash`, `python3`, `perl`, `node`, …) is never stored, nor offered among the running apps: a
rule for it would close every program that runs on it. A rule for a script or an interpreter that is already in a
block (imported, or added before) closes nothing: `cornctl list` and the editor mark a script as closing nothing and
an interpreter as one that would close every program on it, and the daemon skips both.

Limitations:

- Scripts run by an interpreter (`/usr/bin/python3 game.py`) are the interpreter's process: a rule for the script
  doesn't match, and a rule for the interpreter is not enforced. Add such an app's own executable, if it has one.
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
- `Linux/window-test.sh [--shots DIR]` is the window's live test, headless in a throwaway container of the GTK image
  (`Linux/gtk.Dockerfile`, tag `corn-control-swift:6.4-gtk`): Xvfb at 1366×768, the accessibility bus and a dev
  daemon. `Linux/window-test.py` drives the real window over AT-SPI with real key presses and clicks: it creates,
  edits, locks with random text, is refused, unlocks by typing, locks again and deletes a block, each step checked
  with `cornctl`; every paste route into the unlock field (Ctrl+V, Shift+Insert, middle click, the context menu, drag
  and drop) is refused while Polish letters are typed; the daemon going away and coming back, the agent line, a
  second start, the keyboard and closing are checked too. It creates, edits, locks, is refused, unlocks and deletes
  a filter, checked with `cornctl`; reads statistics drawn from synthetic data back from the chart's description and
  the values list; adds and removes a "not browser"; checks that an app started by a script it doesn't know adds no rule and says
  so in the chooser and the editor; imports a file from a Mac (synthetic), refused over a locked block and then taken,
  and chooses the app its rule stands for; adds and takes out an unreadable browser's switch; uninstalls, cancels and
  sets up again; and closes the window with an unsaved editor (asked first). With
  `--shots` it leaves screenshots of the list, the editor, the unlock dialog, the filters, the filter editor and the
  statistics, light and dark.
- `Linux/build-package.sh` checks each package it builds (see "Build and install").
- `Linux/verify-unit.sh` checks the units (the agent's as a user unit) with `systemd-analyze verify` without
  installing them, and the environment file's lines.
- `Linux/vm-test.sh ISO [OUT]` is the live test of DNS filters and the firewall on a real systemd system: it boots
  an Arch-based live ISO (CachyOS) in QEMU/KVM inside a Docker container, installs the daemon and both units in the
  guest and checks that the first start changes nothing (with `dnscrypt-proxy` installed: systemd-resolved,
  NetworkManager, nftables and `/etc/resolv.conf` stay as they were until a filter is switched on), that importing
  a file from a Mac (synthetic) switches its filters on and says so, then blocking,
  refusals, repairs, ufw, NetworkManager, a WireGuard VPN with its own DNS server, a NetworkManager WireGuard VPN
  with an IPv4 and an IPv6 server for every domain (up before the filters, down, up and reconnected while DNS is
  pinned, a kill switch, `/etc/resolv.conf` as a plain file rewritten, uninstalling with it up), repairs while there
  is no way out, uninstalling, a forced reboot and a `kill -9` in the middle of a setup, and the browser policies,
  read back from a real Firefox and Zen started headless (`Linux/vm-policies.py`, through Marionette)
  (`Linux/vm-guest.sh` lists every check).
  Nothing changes on the machine that runs it. `CORN_QEMU_IMAGE` names the container image with QEMU and OVMF.
- `Linux/vm-test.sh --agent ISO [OUT]` is the agent's live test in the same ISO (`Linux/vm-agent.sh`): Hyprland with
  software rendering, real Zen and Chromium, a local web server and a terminal window of another program. It checks
  that a blocked path goes while an allowed one stays, an exception, a background tab switched to, a field and an
  iframe holding a blocked address, two windows, a Chromium without its accessibility switch (closed only while a block
  needs it, and status says why), the agent coming back after `kill -9`, the daemon closing both browsers while the
  agent is held stopped, a copy of the agent refused, and the other program's window untouched. With a video player
  counting an allowance it checks that the allowance stops 180 s after the last input and counts again with input
  (QEMU's mouse and keyboard, asked for by the guest with a line `input: mouse`), also while the video inhibits idle;
  and that a real notification server (mako, or the live session's own when it holds the name) took the planned
  notice and each "closed" notice once: `dbus-monitor` records each `Notify` call and the server's reply, and only a
  call answered with a notification ID counts. Firefox from Arch's `extra` counts as one browser, its helper programs
  (`crashhelper`, …) as none, for the agent's status and for the daemon closing browsers while the agent is held. A
  synthetic app started by a script in `/usr/bin`, added by its program (as "Add Running App…" or "Add Executable…"
  store it), is closed by that rule, while a rule for the script and for the shell closes nothing: another script on
  the same shell keeps running, and `cornctl list` says why. It
  prints the time from a page showing to
  its tab gone (each must stay within 1.4 s) and the idle agent's CPU (its unit's cgroup) and wake-ups over 60 s; with
  `CORN_VM_BEFORE=REV` also those of the agent built from `REV`, and checks that the agent uses less of both
  (`CORN_VM_NO_BUILD=1`, which reuses the last build, is refused together with it: that agent is built each time).
  Checks marked "internet" need the guest's network (packages, Zen, the encrypted upstream).
- `Linux/vm-test.sh --package ISO [OUT]` is the package's live test (`Linux/vm-package.sh`), on a processor without
  AVX2 (QEMU's `SandyBridge`) and over seven reboots. It builds the package from `HEAD` twice, as release 1 and 2, and
  checks: files of an installation by hand are named; installing changes nothing; the owner step; each program runs; an
  update keeps the pin (looked at without a pause), the locked block, the session and an open Firefox; `kill -9` keeps
  the pin; removal with a block, the filters, a VPN, a browser and the window on, with the daemon frozen, masked or
  broken, and in the middle of a setup; boots with the daemon killed, disabled, masked, its program garbage, a library
  missing or `dnscrypt-proxy` gone; `pacman -Rdd dnscrypt-proxy`. After each removal a free name resolves, the links'
  DNS, nftables, NetworkManager and the browser policies are as before, and nothing is left but
  `/var/lib/corn-control`, which the next installation goes on with, lock included.
- `Linux/vm-test.sh --window ISO [OUT]` opens the window once in the same ISO (`Linux/vm-window.sh`, a 1366×768
  screen): its start time and memory, a second start raising it, Ctrl+W ending it. Then the agent's tray icon on
  Waybar (from the repositories, a synthetic configuration with its `tray` module; a stand-in watcher from
  `Linux/vm-tray.py` if it can't run): registered with the watcher, its menu listing the active blocks, another
  connection refused, Waybar asking for the menu on a right click, "Open corn-control" chosen in that menu opening one
  window, a click on the icon opening it too, the window in a scope of its own, the icon coming back after the agent
  and Waybar restart, going grey while the daemon is stopped, and the agent's CPU and wake-ups with the bar (a run
  that had to use the stand-in watcher fails: Waybar's checks were skipped);
  screenshots of Waybar's menu, dark and light, go to `OUT`. Then a real Chromium started as its package does, which the
  agent can't read: a click in the window adds the switch, Chromium started again is read, and another click takes it
  out (`Linux/vm-press.py`). Last a shorter run under Noctalia when it can be installed: the icon
  registered with it and Noctalia reading the menu.
