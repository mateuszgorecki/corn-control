# corn-control for macOS: architecture

As of 2026-11-30. Feature spec: [features.md](features.md).

## Goal

A native Swift macOS app for blocking distractions:
- custom blocks (sites, URL paths, exceptions, apps);
- weekly schedules, breaks and allowances;
- locks (random text, delay, time window);
- works in **any browser** without installing extensions, including Firefox, Zen and browsers nobody has heard of yet;
- DNS filters (adult content, ads, malware…) as a separate, always-on layer.

The principle of the original script stays: a block should stop an impulse, not an administrator. Root can do anything, but turning things off must be slow and deliberate.

---

## Two concepts: Blocks and Filters

| | **Blocks** | **Filters** |
|---|---|---|
| What | Your own rules: sites, paths, apps | Subscribed DNS blocklists: adult, ads, malware, trackers… |
| When | Continuous, scheduled, with breaks and allowances | Always on |
| Granularity | Full URLs, paths, wildcards, exceptions, apps | Domains only |
| Enforced by | Agent (browser adapters, app blocking) + daemon (DNS for whole domains, process kill) | Daemon only: dnscrypt-proxy + pf |
| Lock | Per block (random text, delay, window) | Per filter, same lock types |

Why separate: a blocklist with 300k domains has nothing to schedule, no paths and no allowance, and it must work in every app, not only browsers. It belongs to the resolver, next to the upstream choice (CleanBrowsing, SafeSearch, DoH bypass blocking). Putting it in the block list would make the block editor slow and make "turn off the ad filter" look like "turn off porn blocking".

A **Filter** is:
- one or more list sources (URL + format: hosts, domains, AdGuard), refreshed by the daemon;
- your own allowlist and extra domains;
- a lock;
- an on/off switch, gated by the lock.

Built-in presets: Adult (HaGeZi NSFW + StevenBlack porn, the current lists), Ads & trackers (HaGeZi Pro), Malware (HaGeZi TIF), plus the resolver settings (CleanBrowsing family upstream, SafeSearch, DoH/DoT bypass blocking) as a "Protection" filter that stays locked. Blocks can still push whole domains to DNS while active (stage 5); that is a separate dynamic list in the same resolver.

---

## Any-browser support

### Finding browsers

There is no hard-coded list. A **browser** is an app that:
1. is registered in LaunchServices to open `https`, `http` **and** `public.html` (`NSWorkspace.urlsForApplications(toOpen:)` for each). This drops apps that only grab links (ChatGPT, Downie, cmux);
2. is not on a small built-in list of known non-browsers (terminals such as iTerm, which also claim HTML), and not marked "not a browser" by the user (`notBrowsers` in the configuration).

The agent caches each bundle's verdict (`BrowserCatalog` in CornCore) and drops the cache when the handlers or the user's list change, so an app the user lists stops being read, metered and reported as a browser within a second. The user edits the list in the app (**Not Browsers…** in the toolbar) or with `cornctl not-browsers add|remove BUNDLE_ID`; an entry spares the app from every block, so the daemon refuses an addition while any block is locked, and allows a removal always.

A running process is also treated as a browser if its bundle embeds a browser engine, even when it is not registered as a handler (portable or test builds): Gecko is `Contents/MacOS/XUL`; Chromium is a framework in `Contents/Frameworks` that carries its own `… Helper (Renderer).app` in `Helpers`. Electron and embedded-Chromium apps keep their helpers next to the framework, so they don't count.

Checked on the dev Mac:

| App | Engine | Tab URL via AppleScript |
|---|---|---|
| Safari | WebKit | `URL of current tab` |
| Chrome, Brave, Helium, yab, Chrome for Testing | Chromium | `URL of active tab` |
| Arc, Dia | Chromium | `URL of active tab` |
| Firefox, Zen | Gecko | none |
| Ladybird | LibWeb | none (no scripting dictionary) |

### Enforcement tiers

For each running browser the agent picks the best tier available:

1. **Apple Events.** Capability is detected at runtime from the app's scripting dictionary (the `.sdef` named by `OSAScriptingDefinition` in its `Info.plist`): a `tab` class with a writable `URL` property, reached through the window's `active tab` or `current tab`; the agent takes the four-character codes of these from the dictionary. Read the URL about once a second; on a match, set it to the block page with a return address. Works for every Chromium and WebKit browser that keeps the standard dictionary, including new ones.
2. **Accessibility.** For Firefox, Zen, Ladybird and any browser without AppleScript (or whose tier 1 failed): read the URL from the focused window's `AXWebArea` (`AXURL`) or, when that is missing, the address bar text field (a scheme the bar hides is taken as `https://`; search text and a bar the user is typing in are ignored). On a match, put the block page URL in the address bar (focus it, set `AXValue`, confirm with `AXConfirm`, then Return) and read the URL back; if it didn't take, close the tab with `⌘W` posted to that process only. Firefox and Zen get `AXEnhancedUserInterface` and `AXManualAccessibility` once per process so their web content shows up in the tree. Polls the focused window of each tier 2 browser twice a second (a blocked page reaches the block page within 2 s); other windows are read when they get focus, and background tabs are not read in this tier. Needs the Accessibility permission once for the agent.
3. **DNS.** Pure-domain rules of active blocks also go to the resolver, so a browser the agent can't read still can't reach `reddit.com`. Paths and exceptions can't be expressed in DNS.
4. **Close.** A browser with no working tier 1 or 2 (permission denied, unknown UI) is closed while any block with path rules or exceptions is active.

A tier that fails in any way hands the browser to the next one: tier 1 when Automation is denied, the dictionary has no writable tab URL, the browser refuses or rejects every block page, or two events in a row get no answer; tier 2 when the tab keeps the blocked URL after the block page and `⌘W`, two requests in a row get no answer, or ten focused windows in a row show neither a web area URL nor an address bar (unknown UI). Without Accessibility, tier 2 is skipped and the browser goes to tier 4; the agent asks for the permission once when a browser first needs it, and uses tier 2 as soon as it is granted. The choice (`BrowserTiers` in `CornCore`) is per process and final for a failed tier.

---

## Components

```mermaid
flowchart LR
  subgraph user["User session"]
    APP["CornControl.app<br/>SwiftUI: window + menu bar"]
    AGENT["corn-control-agent<br/>LaunchAgent, KeepAlive"]
    CLI["cornctl<br/>CLI"]
  end
  subgraph root["root"]
    D["corn-controld<br/>LaunchDaemon"]
    DB[("/Library/Application Support/corn-control<br/>config + state + stats")]
    DNS["dnscrypt-proxy + pf<br/>(Filters)"]
  end
  B["Browsers<br/>any"]
  APPS["Other apps"]

  APP -- XPC --> D
  CLI -- XPC --> D
  AGENT -- XPC: policy, usage reports --> D
  D --> DB
  D -- blocklists + block domains --> DNS
  AGENT -- Apple Events / Accessibility --> B
  AGENT -- NSWorkspace: terminate --> APPS
  D -- libproc + SIGTERM/SIGKILL, backstop --> APPS
```

### 1. `corn-controld`: root daemon, the single source of truth
- LaunchDaemon registered with `SMAppService.daemon`. Binary and plist live inside the app bundle; approved once in System Settings → Login Items.
- Keeps config and state in `/Library/Application Support/corn-control/` (root-owned).
- **Schedule engine**: every minute, on wake and on clock changes, works out which blocks are active and builds the **effective policy**: active web rules with exceptions, apps, allowance state.
- **Trusted time**: every decision uses the daemon's trusted time, never the wall clock directly (see "Trusted time" below).
- **Lock logic**: every config change goes through the daemon. Tightening changes (adding a site, extending a schedule) are always allowed. Loosening changes (turning off, removing an entry, shortening) need an unlock. The UI can't bypass this because it can't write the files.
- **Allowance ledger**: takes usage reports from the agent and handles resets (segment, day, week). A report adds no more than the (trusted) time since the previous one; negative entries and reports from the future are ignored. If the agent sends no report for 60 s, every allowance counts as used up until reports resume (fail closed: killing the agent never buys time). An edit that changes the period in progress (a split segment, another reset kind) carries the used time over to the new period.
- **Backstop app blocking**: every 2 s, while a blocking block has app rules, lists processes (`proc_listallpids` + `proc_pidpath`) and closes those its own policy blocks, even if the agent is dead: allowances count as used up once the agent has been silent for 60 s. A process matches through its executable and every `.app` bundle around it, so a rule for an app also catches its helpers. Bundle IDs come from `Contents/Info.plist`, read as a regular file of at most 1 MiB (no symlinks) and read again when the file changes. SIGTERM first, SIGKILL after 3 s if the same process (pid, start time and executable) is still there; right before each signal the pid is read again and the signal goes out only if it is still that process, still blocked and not protected. Each close is logged. Never closed: the kernel and launchd, processes whose real or effective user is below 500 (root, `_` service accounts) or `nobody`, executables under the system's own folders (`/System/Library`, `/System/iOSSupport`, the OS cryptex, `/usr` except `/usr/local`, `/bin`, `/sbin`, `/Library/Apple`, all matched from the start of the path), the daemon itself, and its own executables: in a team-signed build only a running process whose signature satisfies the daemon's team requirement (a path inside the installed app proves nothing, since whoever can write to the install could put anything there); in a dev build, which is ad-hoc signed, the exact executable paths of the build (the daemon, the app and the agent next to it, `cornctl` inside the app and, for a daemon built in the checkout's `.build/xcode`, `cornctl` from `swift build` in `CornCore/.build`). A bundle ID alone never protects a process. Apps the system ships in `/System/Applications` can be blocked. The dev daemon runs unprivileged and closes only its user's processes.
- **Filters**: stored next to the blocks in `state.json` and changed through the same lock rules and XPC requests (switching on, adding sources or extra domains and a stronger lock tighten; switching off, allowlisting, removing anything and a weaker lock loosen). The Protection filter holds the resolver settings and can never be unlocked. A production store without filters gets the built-in ones; a dev store starts empty, so tests fetch nothing from the internet. Lists are fetched when they have no good copy, once a day after that (with `If-None-Match` / `If-Modified-Since`), right after a filter is switched on and on `cornctl filters refresh`; a failed attempt is retried after 15 minutes. A download that fails, passes 64 MiB (the download stops there), holds no entries or has under half the entries of the last good copy is refused, and the last good copy stays; a shrunk download that is still byte-for-byte the same an hour later is taken as a real shrink. A preset missing from the store is added in one saved change at start, so an interrupted start leaves all or none of them. Raw copies and their validators live in `<store>/lists/`.
- **Resolver files**: the daemon writes them into `<store>/resolver/` (`/Library/Application Support/corn-control/resolver/`; `DIR/resolver/` in dev mode), each atomically (temporary file, flush, rename) and only when its contents change, in dnscrypt-proxy's list format (one name per line, covering its subdomains):
  - `blocked-names.txt`: the entries of the filters that are on (their lists' last good copies and extra domains, minus each filter's own allowlist);
  - `allowed-names.txt`: allowlisted names the same filter's lists still block (through a parent domain or a wildcard entry), only where no other filter, extra domain or block domain could block any name they cover (the resolver's allowlist is global, so it must never let through what something else blocks; wildcards on either side count as overlapping when in doubt);
  - `block-domains.txt`: the pure domains of the blocks blocking now (without any domain an exception of the same block could reach: on it, a subdomain, a parent, or through a wildcard) (allowances count as used up while the agent is silent), checked every 2 s and after every change, so a block starting or ending reaches it within seconds and killing the agent changes nothing;
  - `cloaking-rules.txt`: the SafeSearch rewrites while the Protection filter is on.
  - `resolver-blocked-names.txt`: `blocked-names.txt` and `block-domains.txt` together, the one `blocked_names_file` dnscrypt-proxy reads.
  International names are punycode (block rules and exceptions are compared in punycode too); names without a dot are never written.
- **Resolver** (`ResolverGuard` in CornCore behind the `ResolverSystem` protocol; `SystemResolver` makes the system calls): while an enforced filter carries resolver settings (the Protection filter), the daemon writes `<store>/resolver/dnscrypt-proxy.toml` (listens on `127.0.0.1:53`, the filtering upstream only, bootstrap and connectivity probe through the bootstrap addresses, the three files above), the pf rules `corn_controld.pf` and the launchd plist `pl.mateusz.corncontrol.dnscrypt-proxy.plist`, all `chflags uchg` (lifted only for the daemon's own writes), together with the binary and the three files dnscrypt-proxy reads. It installs `<store>/bin/dnscrypt-proxy` from the latest official GitHub release when it's missing (the zip's minisign signature checked against the release key and the signed file name, then the binary's `-version` against the tag; root-owned), lets it `-check` a new config, bootstraps the job into the system domain (enabling it first only if launchd has it disabled, so no override is left behind) and sends it SIGHUP whenever a list file it reads changes, so it rereads them in the same process without dropping DNS (`resolver-live.sh` checks the PID stays the same) and a block starting or ending reaches DNS within seconds; a changed config, or a SIGHUP that fails, restarts it (`kickstart -k`). A restart is due as soon as a new config is on disk, so a later step of the same write that fails can't lose it. A reload or restart that fails stays due and is tried again on the next pass. Once it answers on 127.0.0.1 (a blocked answer counts, a SERVFAIL doesn't), every network service's DNS is pointed at 127.0.0.1 and the rules are loaded into the anchor `corn_controld` (when the active main ruleset doesn't reference the anchor, only its filter rules are reloaded, from the active ones plus the reference (`pfctl -m -R`), so anchors others added at run time stay referenced and NAT, dummynet, tables, options and the `com.apple` anchors stay as they are; `/etc/pf.conf` is never loaded. A pf that is off is enabled with an enable reference (`pfctl -E`) kept in `pf-enable-tokens.txt` as its token, the pid and process name `pfctl -s References` lists for it and the boot time; a save that fails keeps it in memory and is tried again at the start of every pass, whether or not the resolver answers; a pf someone else turned on gets none): plain DNS and DoT reach only the bootstrap addresses, well-known DoH/DoT servers are refused. These checks repeat every 30 s. pf, the DNS settings and the job are removed only when no enforced filter has resolver settings any more (the anchor's rules and tables flushed, its reference dropped from the filter rules (macOS keeps listing the emptied, unreferenced anchor in `pfctl -s Anchors` until reboot and pfctl has no command to delete one, so that is as far as the removal can go), the kept enable references released with `pfctl -X` first, so a pf that was off goes off again even when an earlier daemon took them or the anchor can't be removed; only a reference `pfctl -s References` still lists with the same token, pid and process name is released, one from an earlier boot or no longer listed is dropped untouched, and one whose release fails, or whose listing can't be read, is kept and tried again on the next pass and by the next daemon), which only the lock rules and the cooldown can bring about; a daemon that stops leaves them running. While `corn-control-macos.sh` is installed (any of its launchd jobs `local.corn-control.{dnscrypt-proxy,guard,update}`, its plists, binaries, config, lock marker or `locked-files`, or its pf anchor `corn_control`), the daemon starts no resolver and leaves pf alone; `cornctl status` says so. Dev mode only writes the files and runs nothing.
- **Migration from the script** (`ScriptMigration` in CornCore, `cornctl migrate`): the daemon takes over without a DNS gap beyond one short handover, in this order. (1) It refuses, with the reason, while the script is locked (`etc/locked` exists, or `locked-files` or a file it lists is `uchg`: `sudo corn-control-unlock` first, 30 minutes), when it doesn't run as root, when Protection isn't on in both the configured and the enforced filters or has a change waiting out its cooldown, when the Adult filter (which holds the script's adult lists) isn't on, or when a list of a filter that is on has no good copy, so the result never filters less than the script. (2) While the script's resolver still serves DNS it imports the script's names through the lock rules: the domains the user added to `extra-blocked.txt` (the canary domains are Protection's already) go into the Adult filter's extra domains, `allowed-names.txt` into its allowlist (never Protection; left out when the Adult filter is locked, so it blocks more, not less), and the page the script blocked by policy (`URLBlocklist`, `youtube.com/shorts`) becomes a continuous block "From the script" with a 30-minute delay lock unless an enabled block already blocks that page all week without a break or exception. Then it writes the resolver files, installs and verifies the binary, lets it `-check` the config, copies the script's cached public resolver list, and runs a warm-up: the new binary with the same config on `127.0.0.1:10053`, asked with `dig` until it answers (90 s at most), which proves the upstream is reachable before anything changes. (3) It boots out the script's guard (which would start the old resolver again) and its list update. (4) It boots out the script's resolver, bootstraps its own and waits up to 60 s of observed time for it to answer on port 53; if it doesn't, it boots its own out and bootstraps the script's resolver, guard and update again from their plists, still on disk (rollback). (5) It loads `corn_controld`, then unloads `corn_control`; DNS stays on 127.0.0.1. (6) For every domain the script wrote a policy file for (its copies in `etc/managed`), it puts back the script's `.orig` copy of the file that was there before, or removes the script's file, so the daemon's first write keeps that file (not the script's) as its original and the script's page blocklists go; then it removes the script's plists, `/usr/local/corn-control` and the links in `/usr/local/bin`, writes its own policies and brings its resolver to `running`. A failure after the handover leaves the daemon's resolver serving: while the script's files are still there `cornctl migrate` finishes from there, and once they are gone the daemon's 30-second pass retries the pf anchor, the DNS settings, the policies and the resolver. A script locked during the preparation stops the migration before step 3, with nothing changed. pf stays on (the script's enable reference was never saved); launchd's enable overrides for the script's jobs stay (launchd can't delete one). `status` shows the step (`migrating`) or the last failure (`migrationFailed`) while the script is still there; the daemon logs the warm-up time and how long names didn't resolve. `Daemon/Tests/migration-live.sh` (root, VM) installs the real script, checks the refusal while locked, probes `apple.com` every 0.5 s through the handover and checks that nothing of the script is left.
- **Browser policies** (`BrowserPolicies` and `PolicyGuard` in CornCore; `SystemResolver` reloads the preferences cache): while Protection is on (an enforced filter with resolver settings, so switching it off waits out the cooldown too), the daemon keeps anti-bypass policies in `/Library/Managed Preferences/<domain>.plist`, which win over the user's own preferences: encrypted DNS off, proxy and VPN extensions blocked (the `proxy` permission, plus `vpnProvider` in Chromium), proxy settings locked, Google SafeSearch forced in Chromium, and the browsers' own VPN (and Brave's Tor windows) off. The keys are merged into the file, so keys it didn't write stay, at any depth. Each file is written atomically and kept `chflags uchg`; `killall cfprefsd` follows a change so browsers read the new file on their next start. Before it first writes a domain, the daemon keeps the file that was there as `<store>/policies/originals/<domain>.plist.orig` (or `<domain>.none` when there was none) and its own last file as `<store>/policies/<domain>.plist`. Without MDM macOS may clear the folder at boot, so the 30-second pass writes every missing or changed file again from the current file or, when it is gone, from the daemon's last one. When Protection goes away, each file is restored from its `.orig` or removed. While `corn-control-macos.sh` is installed the daemon touches no policy file. The preference domains (`org.mozilla.firefox`, `app.zen-browser.zen`, `com.google.Chrome`, `org.chromium.Chromium`, `com.brave.Browser`, `com.microsoft.Edge`) are **policy targets**: where those browsers read managed policies from, written whether or not the browser is installed, so one installed later is covered from its first start. They are not used to detect browsers, which stays list-free (above). The page blocklists the script also put there (`URLBlocklist`, `WebsiteFilter`) are not written: pages are blocks. The root test mode writes the test domains `pl.mateusz.corncontrol.test.gecko` and `pl.mateusz.corncontrol.test.chromium` instead, which no browser reads; dev mode writes none.
- **Cooldown** (`ResolverCooldown`): the resolver enforces the configured filters except that a change that blocks less (switching a filter off, deleting it, allowlisting, dropping a list or an extra domain, other resolver settings) waits 30 minutes; its tightening parts, and any change that blocks more, apply at once. Loosening the waiting change further starts the wait again; switching back cancels it. The enforced filters and the waits live in `<store>/resolver-cooldown.json`, so a restart keeps them. `cornctl status` lists the waiting changes. Debug builds take `--cooldown SECONDS` for tests.
- **XPC** (Mach service): only accepts clients signed with our Team ID (`NSXPCConnection.setCodeSigningRequirement`).

### 2. `corn-control-agent`: user-session agent
- A helper `.app` inside the bundle, registered with `SMAppService.agent`, `KeepAlive`. It needs its own bundle because macOS ties the Automation and Accessibility permissions to a bundle ID.
- **Browser adapters**: the tiers above. Only talks to browsers that are already running, because an Apple Event would otherwise launch the app. Sends raw `NSAppleEventDescriptor` events (`get`/`set` on object specifiers built from the dictionary's codes) to the browser's PID, so every instance is a separate target and nothing is ever launched; no `NSAppleScript`, no `osascript`. Each browser process has its own queue and every event waits at most 2 s (60 s for the first one, which may sit on the Automation prompt); two timeouts in a row count as no tier 1. Every ~10 s it also reads all tabs to catch background video. Tier 2 does the same with Accessibility requests on a queue per process, each with a 1 s timeout. The dev agent takes `--tier2 <bundle IDs>` to ignore tier 1 for those browsers, so tier 2 can be tested in Safari.
- **Policy**: asks the daemon for a snapshot every 2 s and computes the effective policy from it every second, so schedule changes apply even between answers; the last snapshot is kept while the daemon is unreachable.
- **Apps**: listens to `NSWorkspace.didLaunchApplicationNotification` and `didActivateApplicationNotification`, and checks running apps every second, so an app also closes when its block starts; `terminate`, then `forceTerminate` after 2 s; shows a notification.
- **Settings pane guard**: while a block is blocking (no allowance left) and locked (`LockEngine.isLocked`: a lock not unlocked right now, or a lock window that forbids unlocking), System Settings showing the Date & Time or Login Items & Extensions pane is closed. Each pane runs as its own `.appex`, so the agent spots it by the executable path of a process in its own session (`proc_listpids` for its user + `proc_pidpath`) under `/System/Library/ExtensionKit/Extensions/` (`DateAndTime Extension.appex`, `LoginItems.appex`; the panes' intents extensions don't count), whatever the system language. Checked twice a second, only while System Settings runs: `terminate` on System Settings and SIGTERM on the pane's extension, forced after 0.5 s, so it closes within 2 s of opening; shows a notification. Other panes, Network among them, are never touched, and filters (Protection included) never turn the guard on, because the user still needs Login Items to approve other apps. The rule is `SettingsGuard` in CornCore. It is a speed bump: `sudo date` and `systemsetup` bypass the pane.
- **Allowance metering**: counts the frontmost app and the active tab of the frontmost browser, only while the user is active (`CGEventSource.secondsSinceLastEventType` < 180 s); one second counts for every block that catches it. A frontmost browser whose active tab can't be read (no tier reads it, or reads fail) counts against every allowance with web rules, so denying the agent access never stops an allowance from running out. Reports to the daemon every 5 s (an empty report is the heartbeat) and counts unreported use in its own policy meanwhile. Debug builds take `--assume-active` in dev mode, so headless tests need no input events.
- **Notifications**: a warning N minutes before a block starts, its start and end, a warning when N minutes of allowance are left, and allowance used up; N is the agent's user default `NoticeLeadMinutes` (default 5). Worked out every second from the daemon's snapshot plus unreported use (`NoticePlanner` in CornCore), so they don't need the app. Every notice has a key (kind, block, moment or period) posted once: a key counts as posted only when the notification centre takes it, and a refused notice (e.g. notifications not allowed yet) is tried again while it still applies: after 1 minute, then after a wait that doubles with every refusal up to an hour, and at once when the agent sees the notification permission change (it reads it every 5 s). A notice whose result never comes back counts as refused after 30 s, and a refused notice that no longer applies is forgotten. A refusal answers one hand-out: one that comes back late (after the timeout counted it, or after the retry went out) is ignored. Starts and ends are the moments the schedule really changes, minute by minute in absolute time, so a skipped or repeated DST hour is announced as enforced. The posted keys live in `notices.json` (the agent's Application Support folder, or the dev directory), so a restart repeats none. A start or end more than 2 minutes old isn't announced. Reports to the daemon key each second by the allowance period it was used in, so use reported just after a boundary is charged to the period before it.
- **Block page**: a local HTML file in the bundle (`blocked.html?url=…&block=…`). If a browser refuses a `file://` URL set from a script (the tab still shows the blocked URL after the set), the agent uses the copy it serves over HTTP on `127.0.0.1` for that browser from then on; if that is refused too (or the browser rejects the assignment with an error), the browser has no working tier 1 and moves to tier 2.

### 3. `CornControl.app`: UI (SwiftUI, default controls for now)
- **Menu bar**: the least allowance left of active counting blocks next to the icon; active blocks, open window.
- **Window**: Blocks and Filters lists with switches. Block details: Sites (with exceptions, multi-line paste), Apps (`NSOpenPanel`, stores bundle ID and path), Schedule (list of segments; a visual week grid later), Lock.
- **Unlock**: a sheet with random text (paste disabled, optionally hidden, cleared on error) or a delay countdown.
- Every change is a request to the daemon (`saveBlock`, `deleteBlock`, `setEnabled`, `unlock`); the app never decides whether it is allowed and shows refusals as the daemon words them. `--dev DIR` as a launch argument reaches a dev daemon.

### 4. `cornctl`: CLI
`status`, `list`, `policy`, `add-site`, `remove-site`, `enable`, `disable`, `unlock`, `import --from FILE` (a file without filters keeps the current ones), `filters` (list, `enable`, `disable`, `unlock`, `refresh`), `migrate` (takes over from `corn-control-macos.sh` and follows it until it ends), all over XPC to the daemon; `policy --config FILE` also works offline. For scripts and for testing without the UI.

It ships inside the app as `Contents/Helpers/cornctl`: an Xcode tool target built from the same sources as `swift build --product cornctl`, signed by the team like the daemon (hardened runtime, secure timestamp), so the production daemon accepts it. The production daemon keeps it on PATH (`CommandLink` in CornCore, `CommandLinkKeeper` in the daemon): at start, on every heartbeat and on set-up-again it makes `/usr/local/bin/cornctl` a symlink to the `cornctl` in its own app bundle, creating `/usr/local/bin` when missing. The link points at the bundle path, so an update that replaces the app keeps it valid. Before it makes a link it writes the destination to `cornctl-link.txt` in its store. A link is its own only when it points at its own bundle's `cornctl` or at the destination that record names (the app was moved since); such a link is repaired. A file, a folder or any other link at that path, another app's `cornctl` included, is left alone and logged once. Once the uninstall is done it removes its own link and the record. A removal checks the path again right before it (`lstat`, a symlink to the expected destination) and then `unlink`s it, so it never recurses into a folder and leaves whatever was swapped in meanwhile; a new link is made with `symlink`, which never replaces anything. The dev daemon changes nothing system-wide. The app's window shows one line under the services: `cornctl` is available in Terminal, or why not. The daemon reports what is at the path in its status (`commandLink`, read with the record, which only root can read), so the line follows the status the app polls every 2 s and changes within seconds of the daemon making or repairing the link; before the daemon answers, and with a daemon that keeps no link, it says the state is unknown.

**Dev mode.** `corn-controld --dev DIR` runs the daemon as the current user with its store in `DIR`: it writes a LaunchAgent plist into `DIR`, bootstraps it into the user's launchd session (a Mach service needs launchd), follows the log and removes the job on Ctrl-C. Any local client may connect; no root or signing is needed. `cornctl --dev DIR …` reaches it. `Daemon/Tests/dev-smoke.sh` runs the whole flow end to end. The agent joins with `open -n CornControlAgent.app --args --dev DIR` (through `open`, so macOS asks for Automation on behalf of the agent's bundle) and logs to `DIR/agent.log`; `Agent/Tests/dev-live.sh` checks it with Calculator and every installed browser on the tier it picks (Safari and Chrome on tier 1, Firefox and Zen on tier 2, then Safari on forced tier 2) in a GUI session, `Agent/Tests/tier4-live.sh` checks tier 4 with Firefox while the agent has no Accessibility permission, `Agent/Tests/settings-guard-live.sh` checks that the Date & Time pane stays open with no locked block, is closed in under 2 s once one is on, and that the Network pane stays open, and `Agent/Tests/allowance-live.sh` checks 1-minute allowances on a site and on Calculator (`BACKSTOP=off` starts the daemon with its dev test switch `--no-backstop`, so the agent's own close is required). `Daemon/Tests/backstop-live.sh` checks the daemon's backstop alone, including a copy of our install under a folder rule, and a fake browser bundle closed about 60 s after the agent (run as a launchd job) is booted out while a path rule is active. `Daemon/Tests/filters-live.sh` checks the resolver files: a block's domain appears and disappears as it starts and ends, a filter's list from a fixture server on `127.0.0.1` appears, is kept when the server is gone and disappears once the filter has been switched off for the cooldown (`--cooldown 4`, so it needs a Debug build), and dev mode generates the resolver's config, pf rules and plist. `Daemon/Tests/resolver-live.sh` (`sudo`, a test VM only) runs a Debug daemon in its root test mode `--system` (the real resolver, pf and DNS settings under test names, store in a temporary directory) and checks DNS answers, pf, the uchg files, the cooldown and that a list change is reread by SIGHUP in the same process. pf's refusal of plain DNS and DoT is proven by the anchor's own rule counters (`pfctl -vsr`), so it holds on a network that already blocks plain DNS; where plain DNS works before the test, the probe must also stop working. It refuses to start unless it could save pf's filter, NAT and dummynet rules, every anchor (with its own rules, NAT, dummynet and tables), the tables with their addresses, the options (including the log interface, without its counters) and the on/off state, and the test job's launchd override; afterwards it empties the test anchor, loads the filter rules back (`-R`), releases the daemon's enable reference, disables the job again if it was disabled, restores the DNS settings and compares pf with what it saved, failing and keeping the saved state when they differ. The one difference it accepts, with a note, is the test anchor still listed after the test while it holds no rules, NAT, dummynet or tables and nothing in the main ruleset references it, which is how macOS leaves an anchor it can't delete; a second run in the same boot saves it as already listed. `Daemon/Tests/system-state-test.sh` checks that save and restore, and the reading of those counters, against fake `pfctl` and `launchctl` without root. The allowance, backstop and filters checks take `PRODUCTS=dir` to run against an already built `CornControl.app`, e.g. a team-signed one. `UITests/ui-test.sh` drives the app against a dev daemon with an XCUITest (GUI session, Xcode automation mode) and leaves screenshots.

### 5. `CornCore`: shared library (Swift package)
Pure logic, no system access, fully covered by `swift test`:
- `Model`: blocks, segments, breaks, locks, filters.
- `Matching`: URL and app matching.
- `Scheduling`: which blocks are active, allowance period boundaries.
- `Locks`: lock state machine with an injected clock.
- `Policy`: building the effective policy.

---

## Data model

```swift
struct Block: Codable, Identifiable {
    var id: UUID
    var name: String
    var enabled: Bool
    var mode: Mode                 // .continuous | .scheduled
    var web: [WebRule]
    var exceptions: [WebRule]
    var apps: [AppRule]
    var segments: [Segment]        // for .scheduled
    var continuousBreak: Break     // for .continuous
    var lock: Lock
    var lockWindow: LockWindow?    // e.g. Mon–Sun 9:00–17:00: no unlocking inside
}

struct Segment: Codable {          // minutes of the week, 0 = Mon 00:00, [0, 10080)
    var start: Int, end: Int
    var breakRule: Break
}

enum Break: Codable {
    case none
    case allowance(minutes: Int, reset: AllowanceReset)   // .segment | .day | .week
    // later: .pomodoro, .reward, .sessions, .delay, .randomText
}

enum Lock: Codable {
    case none
    case randomText(length: Int, kind: TextKind, hidden: Bool, clearOnError: Bool)
    case delay(minutes: Int)
    // later: .timer(until:), .restart, .password, .schedule
}

enum AppRule: Codable {
    case bundle(id: String, path: String)
    case folder(path: String)
    case binary(path: String)
}
```

Runtime state is kept apart from config: `activeSince`, `unlockRequestedAt`, `pendingChallenge` (hash of the text), `allowanceUsed[periodKey]`.

## Web rule semantics

- `reddit.com`: the domain and all subdomains, any path.
- `music.youtube.com`: only that subdomain and its subdomains.
- `youtube.com/shorts`: domain + path prefix on a segment boundary (`/shorts`, `/shorts/abc`, not `/shortsy`).
- `*`: any string anywhere (`*.xxx`, `google.com/*q=*unicorn*`); `*.*` matches everything.
- Case-insensitive, scheme ignored, `www.` ignored, percent-decoded.
- Non-`http(s)` URLs are ignored: browser internal pages, our block page, `file://`.
- **Blocks are independent**: a URL is blocked if **any** active block matches it and **that block's own** exceptions don't let it through.
- **Allowance**: while a block has allowance left, its rules count time instead of blocking. Once it is used up, they block until the reset. For the lock rules, an allowance edit is tightening only if, at every minute, it gives no more minutes and its period starts no later (splitting a segment, or a per-day reset for a segment across midnight, is loosening).
- Only pure domains (no path, no exception inside that domain) go to DNS.

## Security and circumvention

| Circumvention | Response |
|---|---|
| Killing the agent | `KeepAlive` restarts it. The daemon kills apps on its own and DNS blocks whole domains. |
| Stopping the agent for good (`launchctl bootout` or `disable` of `gui/$UID/pl.mateusz.corncontrol.agent`, no admin password needed) | Once the agent has been silent for 60 s and a blocking block has a path rule or an exception, the daemon closes browsers as blocked apps (see "Silent agent"). As a user, `launchctl kickstart` can't bring a booted-out job back (launchd no longer knows the service); whether root can was not tested, so the daemon doesn't try. Status shows since when the agent is silent. |
| Killing or disabling the daemon | Needs sudo. Files with `chflags uchg` + the 30-min unlock cooldown, as today. |
| Revoking Automation | The browser falls back to Accessibility, then to being closed. |
| Another browser | Detected by LaunchServices and engine fingerprint, not by name. |
| Browser DoH, proxy or VPN extension, a browser's own VPN | Browser policies in Managed Preferences while Protection is on, `uchg`, put back every 30 s. |
| Private window | Chromium's AppleScript sees incognito windows; Accessibility sees all windows. |
| Changing the system clock | The agent closes System Settings on the Date & Time pane while a locked block is blocking. The daemon decides with trusted time: wall clock checked against monotonic time, jumps treated as tampering, and a change made while the machine was off held against until network time checks it (see "Trusted time"). |
| Switching our services off in Login Items | The agent closes System Settings on the Login Items & Extensions pane while a locked block is blocking. With the agent off, the daemon closes browsers as above; with the daemon off, the next start records the gap and status shows it. |
| Editing config | Only root can write, and every change goes through the lock logic. |

### Silent agent

Only the agent reads browser tabs, so without it a block with a path rule or an exception (which DNS can't enforce) would be lifted. The daemon counts the agent as silent once it has sent no usage report for 60 s (`Metering.silenceLimit`, the same limit that suspends allowances). While it is silent and a blocking block has a path rule or an exception, the process backstop (`BrowserBackstop` in CornCore) treats every browser as an app blocked by that block. A browser is a process inside a bundle that embeds a browser engine (the Gecko or Chromium fingerprint of `BrowserClassifier.engine`, read from the bundle on disk and read again when its `Contents/MacOS` or `Contents/Frameworks` folder changes) or whose bundle ID the agent last reported as a browser (the agent sends every app LaunchServices registers for `https`, `http` and `public.html`, and every running app it classified as a browser, with each usage report). The agent reports more than browsers this way, so neither the built-in non-browser list nor the user's own (`Configuration.notBrowsers`, bundle IDs, case-insensitive) is ever closed; adding an entry to the user's list loosens every block, so an import that adds one is refused while any block is locked. A bare executable is never a browser, and everything the backstop never closes stays protected. Reports resuming stop it at once.

The daemon writes `heartbeat.json` in its store every 10 s: its trusted time, when the agent last reported and the browsers it reported. At start it reads it: a gap of more than 30 s is recorded as an outage ("the daemon was not running from … to …", the latest ten kept), and the agent's last report and browsers carry over. `cornctl status` and the app's menu show since when the agent is silent, whether browsers are being closed, and the outages.

### Trusted time

The rule: a clock change may only ever make things stricter, never looser. The daemon has one time source (`TrustedClock` in `CornCore`, fed by `TrustedTime` in the daemon) with two readings:

- **Trusted time** (a date) decides schedules, periods and deadlines.
  - Within a boot it advances with `CLOCK_MONOTONIC_RAW`, which keeps running through sleep and isn't moved by setting the date.
  - It follows the wall clock only while the two agree within 60 s, by a slew of at most 200 ppm of the elapsed time (about 17 s a day, above a crystal's drift against NTP). While they disagree by more, it doesn't slew either way, so a clock set ahead never speeds it up and a clock set back never slows it down.
- **Observed time** (seconds) is the monotonic time the daemon has seen pass, summed over boots and saved with the clock. Time the machine was off never counts.
- **Tampering** is a wall clock more than 60 s from trusted time. NTP steps are sub-second to a few seconds, sleep is counted by the monotonic clock, and a time zone or DST change keeps the absolute time, so none of them come near it.
- **Across restarts and reboots** the clock is saved in `<store>/clock.json` at start, every minute and on every tamper change.
  - In the same boot (`kern.bootsessionuuid`) the daemon carries on from the saved reading.
  - After a reboot the wall clock is taken to have kept the offset it had at the last save, and trusted time never goes below the saved trusted time.
- **Reboot holds.** A clock set forward while the machine was off looks like downtime, so every reboot leaves a hold (`RebootHold`, kept in `clock.json`): the trusted time of the last save and the downtime counted since. Until network time confirms it, what was in force at shutdown stays in force while time without the downtime ("held time", trusted time minus the downtime) is still inside it: the segment occurrence a block was in, its allowance period, and a lock window that forbade unlocking. Everything else follows trusted time as before, so a segment that starts by the clock starts at once and one that would have run during the night doesn't run.
  - A block in force both ways blocks if either way blocks; with two allowance periods, the one with less left counts. The daemon takes use reported for either.
  - Holds add up over reboots (each also counts the later downtime) and a hold goes once its held time is 8 days past its shutdown, when nothing that was in force then can still be. No hold goes earlier: any of them may be the only one keeping a segment.
  - The agent gets the holds with every snapshot and decides with them too.
  - Uninstalling decides with them as well: a locked block held in force refuses it, and its wait for the filters' cooldown counts trusted and observed time like any other. `clock.json` stays in the tombstone's store, so the holds survive an uninstall and a set-up again.
- **Network time** (`NetworkTime`, asked by the production daemon only while there are holds): a `HEAD` request over HTTPS to `www.apple.com`, then `www.cloudflare.com`, through the system resolver (the daemon's own while Protection is on). The `Date` header plus `Age` is the time; TLS proves who sent it. Without an answer it asks again after 10 s, doubling up to every 2 minutes. An answer within 60 s of trusted time, or ahead of it, confirms the downtime and ends the holds: an honest overnight boot is held only until then, a few seconds once the network is up. An answer further behind means the clock was set forward while the machine was off: trusted time goes back to it (never below the oldest hold's shutdown plus all the time seen since, so no unconfirmed downtime is kept), the holds end and the clock is flagged as tampered; the agent's report stamps are brought back with it, so metering goes on. Offline, the holds stay (the stricter fallback): what was in force at shutdown keeps the time it had left, counted from the shutdown. The dev daemon asks nothing, so its holds stay until they expire.
- **Status**: while the clock is ignored, `status` carries `clock` (offset and since when), `cornctl status` prints a line, and the daemon logs the change both ways.

**How the flag clears.** Only by setting the system clock to within 60 s of trusted time, which `cornctl status` shows as its `at` time. Until then trusted time keeps real pace, ignores the wall clock, and keeps the offset across reboots. So a lasting flag lasts:

- after the clock was set back while the machine was off (for example from Recovery): trusted time restarts at its last saved value, lags by the downtime, and stays flagged once the clock is set right;
- after an honest clock that was far off at boot and then corrected by NTP.

**Limits.** A forward change made while the machine is off is caught only by network time. Until it answers, the holds keep what was in force at shutdown, but a segment that starts by the forward clock starts early (stricter). A source whose TLS certificate the moved clock makes look invalid never answers, so the holds stay. While the daemon stays offline, a clock set forward keeps trusted time ahead once the held occurrences end, so later segments and periods follow it. A hold also expires after 8 days of uptime seen since its shutdown without network time; if the oldest hold expires first, a later confirmation can take trusted time back only as far as the remaining holds allow, and with no hold left nothing is asked at all, so the earliest forward jump stays in trusted time (as it did before holds existed). Waits count observed time, so they never end early.

What each consumer does with it:

| Consumer | With trusted time |
|---|---|
| Schedule activation | A block segment is active by trusted time, so a clock set past its end doesn't end it, and the minute ticks follow trusted minutes. Across a reboot, the reboot holds keep the segment occurrence in force at shutdown until network time confirms the downtime. |
| Locks | Delay locks and unlock requests end only once their length has passed both by trusted time and in observed time. An unlock window ends at the earlier of its trusted deadline and its observed deadline. Lock windows open by trusted time, and one that forbade unlocking at shutdown stays shut while a reboot hold keeps it. So neither a clock change nor a reboot ends a delay early, and a clock set back doesn't stretch an unlock. |
| Resolver cooldown | The 30-minute wait of a loosening filter change needs 30 minutes both by trusted time and in observed time. |
| Allowances | Periods and resets follow trusted time, so setting the clock back doesn't return to a period with time left, and a reboot hold keeps the period in force at shutdown from resetting. A report counts no more than the trusted time since the previous one. |
| Usage reports | The agent works out its own policy and stamps its reports with the daemon's trusted time. It reads `status` whenever its reading is 30 s old by its monotonic clock, which counts sleep, so the first fetch or report after a wake reads it again; the clock carries the reading in between. A report stamped ahead of the daemon's time is refused whole: nothing is recorded, the agent isn't marked alive, and the agent keeps the use, reads the time again and resends it. |
| Process backstop | The SIGTERM-to-SIGKILL grace counts trusted time. |
| Lists | Refresh and retry times count trusted time. |

## Signing and distribution

- Developer ID + notarization, hardened runtime, **no sandbox**: Apple Events to arbitrary browsers, Accessibility and `libproc` don't fit the sandbox, and the App Store is not a target.
- `com.apple.security.automation.apple-events` + `NSAppleEventsUsageDescription` in the agent.
- No Network Extension in the MVP; it stays a possible successor to dnscrypt-proxy (stage 7).
- Minimum macOS 14.
- Bundle ID prefix `pl.mateusz.corncontrol` (`.agent`, `.daemon`), set in one place in `project.yml` so forks can change it. `DEVELOPMENT_TEAM` lives there too.
- **Installation.** The app registers `corn-controld` with `SMAppService.daemon` and the agent with `SMAppService.agent` on launch, from the plists it carries in `Contents/Library/LaunchDaemons` and `LaunchAgents`. macOS then lists both in System Settings → Login Items and they wait for the user's approval (`requiresApproval`); the window shows each service's state, words for a failed registration and a button that opens that pane, and re-reads the state whenever the app becomes active and every 5 s. `enabled` only means allowed: macOS may leave an approved agent out of the user's session until the next login, so for the agent the app also reads `launchctl print gui/<uid>/<label>` and shows whether it runs. An allowed agent launchd doesn't run is started at once, one way per refresh until it runs (`AgentStart` in CornCore): when launchd lacks the job, the agent alone is unregistered and registered again (a plain `register()` of an enabled service does nothing, and `launchctl bootstrap` refuses a `BundleProgram` plist, which loads only through SMAppService); when launchd has the job but no process, `launchctl kickstart`. Each way runs once per round (a new agent state, e.g. the approval, or **Start Agent** in the window and menu bar starts a new round); once they failed, the line says to log out and back in. The launchctl calls, the re-registration and a wait of up to 3 s for the agent run off the main thread; the window only takes the result. The daemon is never touched for this. The hidden launch argument `--restart-agent-service` (Release too) runs only this start path once, prints each step and launchd's state to stdout and exits 0 only when the agent runs. Dev mode (`--dev DIR`) registers nothing. The app unregisters both services only after the daemon says it is uninstalled (see *Uninstall*). Debug builds take `--unregister-services` for `App/Tests/services-live.sh`, which registers both services from a temporary copy of a signed app, reports their states and unregisters them again.
- **Uninstall.** `requestUninstall` (the app's Uninstall… sheet, `cornctl uninstall`) goes through the daemon like any change. It is refused, naming them, while a block is active under a closed lock or a filter is on under a closed lock (`DaemonController.uninstallRefusal`; the always-locked Protection doesn't count, it leaves through its cooldown); otherwise `DaemonState.uninstall` becomes `requested`, saved with the rest of the state. From then on the daemon aims the resolver at no filter (`Uninstall.resolverFilters`): the filters that were on go through the resolver cooldown as if switched off, so Protection leaves only after its 30 minutes, kept across restarts and counted in observed time. `cancelUninstall` drops the request, and the filters apply again at once. Once nothing is enforced or waiting and a guard pass found the service, pf, the DNS settings and the browser policies down (`Uninstall.resolverGone`, `ResolverGuard.isDown`), the daemon takes it all down once more, removes the resolver's side of the store with the immutable flags cleared (`Uninstall.storeItems`), replaces the state with the tombstone: an empty configuration with `uninstall = done`, and removes its `cornctl` link from `/usr/local/bin`. A locked block that became active, or a filter locked again, meanwhile drops the request instead. A daemon with the tombstone adds no built-in filters, refuses every change, hands the agent an empty configuration and keeps everything down; `cancelUninstall` turns it back into an empty store: the configuration is not kept. The app unregisters the daemon and the agent when the status says `done`, unless that launch registered them again (then the sheet offers to unregister them or set the daemon up again). What stays: `state.json` (the tombstone), `clock.json`, `heartbeat.json` (the daemon keeps beating until it is unregistered), pf on if it was on before, the agent's notices and logs, and the privacy permissions. `Daemon/Tests/uninstall-live.sh` (`sudo`, a test VM only) runs it on a Debug daemon in its root test mode with a 45 s cooldown: the refusals under a locked filter and a locked active block, the wait with Protection and a filter on (everything stays up), a cancel, a daemon restart during the wait, then the service, pf anchor, pinned DNS, browser policies and immutable flags gone, the store down to the tombstone, and the tombstone kept across a restart; it puts back whatever is left like `resolver-live.sh`.
- **Who may talk to the daemon.** The production daemon reads the Team ID from its own signature and accepts only XPC clients that satisfy `anchor apple generic and certificate leaf[subject.OU] = "<team>"` (`ClientCheck` in `CornCore`). Unsigned, ad-hoc or otherwise team-less daemons refuse every client; dev mode accepts any local client. So the app, the agent and `cornctl` must all be signed by the daemon's team; the `cornctl` inside the app is, and one built elsewhere reaches the production daemon only when signed by the same team.
- **Release.** `scripts/release.sh` archives the Release build signed with `Developer ID Application`, hardened runtime and a secure timestamp on every binary, exports it, then runs `codesign --verify --deep --strict`, checks that app, agent, daemon and `Contents/Helpers/cornctl` are there and have the hardened runtime, a timestamp and one Team ID, and runs `spctl --assess` (rejected until notarized). With `NOTARY_KEY`, `NOTARY_KEY_ID` and `NOTARY_ISSUER` (an App Store Connect API key) it submits a separate upload zip to the notary service, waits, staples and assesses again, and only then zips the stapled app as `CornControl.zip`; without them it stops after the signed build and zips it as `CornControl-unnotarized.zip`. `SIGN_IDENTITY` may name the identity or give its SHA-1; the script looks the certificate up and takes the Developer ID path whenever it is a Developer ID Application certificate. `SIGN_KEYCHAIN` names a keychain outside the user's search list: it is put on the list for the run, so archive and export both find the identity, and the list is restored afterwards (the script never unlocks a keychain). `SIGN_IDENTITY=-` (ad-hoc) or an Apple Development identity gives a local check build that can't be notarized. It also checks Sparkle's helpers (`Autoupdate`, `Updater.app`, the Downloader and Installer XPC services when present) for hardened runtime, a timestamp and, in a Developer ID build, a Developer ID signature. `scripts/tests/release-test.sh` checks these paths with stubbed tools, a fake `sign_update`, a stubbed `gh` and a throwaway key.
- **Versions.** `MARKETING_VERSION` in `project.yml` is the version users see and the release tag (`v0.2.0`); `CURRENT_PROJECT_VERSION` is the build number, an integer raised with every release, because Sparkle compares `CFBundleVersion`. `release.sh` refuses a build number that isn't an integer and a built app whose versions differ from `project.yml`.
- **Making and publishing a release.** With a notarized zip and `SPARKLE_ED_KEY_FILE` (the path of Sparkle's private EdDSA key; the script passes only the path to `sign_update --ed-key-file` and never prints the key), `release.sh` signs `CornControl.zip` with `sign_update` (from `SPARKLE_BIN`, else the Sparkle package's artifact in the archive's derived data) and writes `appcast.xml` next to it (`scripts/appcast.sh`): one item with the build number, the version, `sparkle:minimumSystemVersion` 14.0 and an enclosure pointing at `https://github.com/mateuszgorecki/corn-control/releases/download/v<version>/CornControl.zip` with its length and `sparkle:edSignature`. Without the key, or without notarization, it writes no appcast and says why. Only `PUBLISH=1` publishes: `gh release create v<version> CornControl.zip appcast.xml` (marked latest, at the current commit, which must be pushed) with notes written before anything is built (`scripts/release-notes.sh`, kept as `release-notes.md`): the pull requests whose merge commit lies between the latest release's commit and the current one, as `- <title> (#N)` by number, with no authors, no contributor section and every `@` in a title made fullwidth, so the notes mention nobody. GitHub's generated notes are not used. Publishing is refused before anything is built when notarization or the key is missing, when the GitHub Release or the tag exists already (here or only on GitHub), when GitHub doesn't have the current commit (push it first), when GitHub can't be asked, or when the notes can't be written (the latest release isn't in the current commit's history): a published version is never replaced and its tag always points at the commit that was built. A release, start to finish: raise both versions in `project.yml`, commit and push, then `SIGN_KEYCHAIN=… NOTARY_KEY=… NOTARY_KEY_ID=… NOTARY_ISSUER=… SPARKLE_ED_KEY_FILE=… PUBLISH=1 scripts/release.sh`.
- **Updates (Sparkle 2).** Only the app links Sparkle (2.6.4, exact). Its Info.plist (through `project.yml`) names the feed `https://github.com/mateuszgorecki/corn-control/releases/latest/download/appcast.xml`, the EdDSA public key, a check once a day and no automatic installs: Sparkle offers a new version and installs it only after the user accepts. "Check for Updates…" sits in the app menu and the menu bar item; a dev build (`--dev DIR`) shows it disabled and never starts the updater. Sparkle checks the EdDSA signature and that the new app is signed like the old one, then replaces the bundle at the same path and relaunches it. The `SMAppService` registrations point at that path and team, so they stay valid, and the app registers only services that aren't registered, so an update asks for no new approval. An update changes no configuration, lock, cooldown, hold, time record or the not-a-browser list, and the update UI offers no way around a lock.
- **How an update reaches the daemon and the agent.** Each reads the stamp of its own executable (device, inode, size, modification time; `BinaryWatch` in CornCore) at start and every 15 s. Once a different file has been read twice in a row, it exits cleanly and launchd's KeepAlive starts the new binary, so both run the new code within about 30 s of the replacement. A file it can't read never makes it exit, nor does a start whose own file couldn't be read, so an exit can't loop. The daemon first waits for the resolver's guarded writes in flight (each lifts a file's immutable flag and sets it again, so none is left without it) and, on the guard's queue, saves a pf enable reference the guard still holds only in memory (`ResolverGuard.handOver`), so the new daemon owns it; it is put off while a migration from the script runs. Then it reads trusted time, after the wait however long it took, and saves the trusted clock, the state and a heartbeat marked `updateExit` at that time with its metering watermark (`UpdateHandoff`). A save that fails, the reference's included, keeps it running: it logs why and tries again at the next check. It tears nothing down: pf, the resolver's job and settings, the DNS settings and the immutable flags stay in force while it restarts, and the new daemon reads what the old one wrote. Its start after an update exit gets `Heartbeat.updateRestartGrace` (120 s) before the gap counts as an outage, and within that grace takes over the watermark, so the agent's first report is capped from where the old daemon stopped accounting and use counted across the restart is credited; then the mark is cleared; it isn't tampering either (the boot session is the same, so no reboot hold) and resets no wait: cooldowns and delays continue from the saved state (a wait counted in observed time is at most the few seconds of the restart longer). The agent first reports the use it counted, on its feed's queue (`PolicyFeed.flush`), so tab checks, the settings guard and metering go on meanwhile; it exits only once a report was recorded and nothing counted since is unreported (checked on the main queue, where the meter ticks, right before the exit; `AgentUpdateExit`). While the report can't reach the daemon it keeps enforcing and tries again at the next check. A dev agent started with `open` doesn't watch (nothing would start it again); the dev daemon does with the Debug switch `--watch-binary`, which gives its launchd job KeepAlive, and `Daemon/Tests/dev-smoke.sh` replaces its running binary and checks the configuration and the outage record across the restart. It also holds every resolver guard pass 35 s with the Debug switch `--guard-delay`, so one is always under way, and checks that the exit waited for it. `Daemon/Tests/update-live.sh` (`sudo`, a test VM only) does the same in the root test mode: it replaces the running daemon's executable (a launchd job with KeepAlive) and, sampling about every 0.5 s through the swap, checks that pf stays on with the anchor loaded and referenced, the resolver answers and blocks, DNS stays pinned and the uchg files keep their flag; afterwards the token file holds the same pf enable reference, the status, locks and configuration are unchanged and no outage is recorded, and the uninstall that ends the run releases the reference exactly once; it puts back whatever is left like `resolver-live.sh`.

## Repository layout

```
corn-control/
  project.yml                  # XcodeGen: the Xcode project is generated from YAML
  CornCore/                    # Swift package + tests (also builds cornctl)
  App/                         # CornControl.app (SwiftUI)
  UITests/                     # XCUITest of the app + ui-test.sh
  Agent/                       # corn-control-agent.app
  Daemon/                      # corn-controld + launchd plist
  scripts/release.sh           # signed, notarized release build, Sparkle appcast, GitHub Release
  Resources/blocked.html
  corn-control-macos.sh        # current script, until the daemon takes over
  docs/
```

The Linux script lives on the `linux` branch.

## Stages

| # | Stage | Checkable result |
|---|---|---|
| 0 | Skeleton: XcodeGen, `CornCore` with model, matching, scheduling, locks + tests; `cornctl` | `swift test` passes; `cornctl policy` answers whether a URL is blocked at a given time |
| 1 | Daemon: store, XPC, schedule engine, locks; dev mode without root | `cornctl status` shows which blocks are active now |
| 2 | Agent: Apple Events adapters, block page, app and unknown-browser closing | `youtube.com/shorts` and an app blocked on schedule |
| 3 | Agent: Accessibility adapter | Same in Firefox, Zen and Ladybird |
| 4 | UI: block list and editor, segments, locks, unlock, menu bar | everything set up without the CLI |
| 5 | Allowances and notifications | 10 min/day and 30 min/segment allowances work |
| 6 | Filters: DNS and pf moved into the daemon, blocklist subscriptions, block domains in DNS, `chflags` and cooldown | killing the agent doesn't unblock domains; ad filter can be switched on |
| 7 | Daily use: a parallel week on the dev Mac; hardening (clock, Activity Monitor, Screen Time) | the app is the only blocker in use |
| 8 | Later: week grid, pomodoro, timer, Frozen Turkey, statistics, maybe Network Extension | – |

## Decisions

1. Firefox and Zen are in daily use, so the Accessibility adapter is part of the MVP (stage 3), not "later".
2. Tightening a locked block is always allowed.
3. DNS blocklists are **Filters**, separate from Blocks (see above).
4. The repo is in English.
