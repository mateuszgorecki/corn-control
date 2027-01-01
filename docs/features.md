# Features

What corn-control is meant to do. **MVP** marks what the first usable version needs; the rest comes later.

## Blocks

A block is a named set of rules with its own schedule, breaks and lock. Blocks are independent: an exception in one block never unblocks a site caught by another.

### What a block can contain

**Sites** (MVP)
- Domain: `reddit.com` blocks the domain and all of its subdomains, any path.
- Subdomain: `music.youtube.com` blocks only that subdomain and its subdomains.
- Path: `youtube.com/shorts` blocks that path and everything below it (`/shorts/abc`, not `/shortsy`).
- `*` matches any text: `*.xxx` blocks a whole top-level domain, `*unicorn*` any URL containing the word, `google.com/*q=*unicorn*` only such searches.
- `*.*` blocks the whole web (allowlist mode: exceptions let sites through).
- Matching ignores case, the scheme, `www.` and the port. Only `http(s)` pages are checked.

**Exceptions** (MVP): the same syntax; they let through what the block would catch.

**Apps** (MVP): an `.app` (matched by bundle ID, so moving or renaming doesn't help), a whole folder, or a single executable.

The whole configuration goes to a file and back with `cornctl export` and `cornctl import`, also between macOS and Linux: an app rule of the other system is kept and closes nothing until its app is chosen. A list address with a sign-in is exported only with `--with-sign-ins`; without it the export stops and names the filter.

Later: ready-made categories, import and export of rule lists, search keywords.

### When a block is active

- **Continuous** (MVP): on until switched off, if the lock allows it.
- **Weekly schedule** (MVP): segments of the week, e.g. Mon–Fri 9:00–17:00. Segments in one block don't overlap. Each segment has its own break rule.
- Later: timer (block for the next N minutes), autostart (at a time, at login or wake).

### Breaks: controlled time off while a block is active

- **None** (MVP).
- **Allowance** (MVP): N minutes of use per segment, day or week. While some is left, the block counts time instead of blocking. Only the frontmost app or active tab counts, and only while you are active.
- Later: pomodoro (alternating work and break), reward (earn a break by working), random-text break, delay break, a limited number of visits.

### Locks: how hard it is to loosen a block

Tightening a locked block (adding a site, extending a schedule, shortening an allowance) is always allowed. Loosening it (turning it off, removing a rule, adding an exception, deleting the block) needs an unlock. A block that is turned off blocks nothing, so deleting it, or importing a configuration without it, needs none. While a delay unlock waits, the app shows when the block unlocks and `cornctl status` from when changes are allowed. An unlock has no end: the block stays unlocked, across restarts and updates, until it is locked again with `Lock again` in the list or the editor, or `cornctl lock BLOCK` (always allowed, it tightens); its configured lock then holds as before. While a block is locked, its editor offers only stricter changes: removing, switching off, deleting and adding exceptions are disabled, and a typed change that loosens it (a shorter segment, more allowance minutes, a shorter delay) is flagged before Save, with an unlock offer.

- **None** (MVP).
- **Random text** (MVP): type out N random characters or words. Pasting is disabled; the text can be hidden, and the input can be cleared on a typo.
- **Delay** (MVP): wait N minutes after asking to unlock.
- **Lock window** (MVP): unlocking is impossible during given hours (or only possible during them).
- Later: timer lock (no changes until a date), restart lock, password for a partner or parent.

## Filters

Always-on DNS blocklists, separate from blocks: adult content, ads and trackers, malware, plus the resolver settings (filtering upstream, SafeSearch, blocking DNS-over-HTTPS bypasses). Each filter has its own allowlist and its own lock. See [architecture.md](architecture.md#two-concepts-blocks-and-filters).

## Browsers

Works in **any browser without extensions**, including Firefox, Zen and browsers nobody has heard of yet (MVP). See [architecture.md](architecture.md#any-browser-support) for how browsers are found and how each one is enforced.

## Whole-computer lock

Later: lock the screen, log out or shut down for a set time or on a schedule, optionally with a list of allowed apps.

## Anti-circumvention

- Killing the user agent doesn't lift blocks (MVP: root daemon, DNS, process backstop).
- Unknown or unreadable browsers are closed while a block needs URL paths (MVP).
- While a locked block is blocking, opening the Date & Time or Login Items & Extensions pane closes System Settings within 2 s, with a notification. Other panes stay open, and filters alone (Protection included) never do this.
- Later: Activity Monitor, Screen Time settings and the installer while a lock is active.

## Statistics and notifications

- Notifications (MVP): block start and end, a warning N minutes ahead (default 5), a warning when N minutes of allowance are left, allowance used up; each posted once, also across agent restarts.
- Block statistics: the daemon counts every stopped attempt per block (a blocked page left or its tab closed, an app closed, by the agent or the daemon's backstop; repeated hits of the same tab (or app) within 10 s of the attempt are one attempt, and a stop sent again is counted once) and the minutes of allowance used. Kept in `stats.json` next to the state as daily aggregates (sites vs apps, per hour, per domain or app) plus the last 500 stops, for 90 days; only domains, never full URLs. A failing stats write never changes blocking. `cornctl stats [--days N] [--json]` prints them. A browser closed because it couldn't be read (the agent's tier 4, or the daemon's backstop while the agent is silent) is no attempt: it is kept apart, per block and day and per browser, and shown as "Browser closed: couldn't read it · N". A site stop names the browser it happened in (its bundle ID) where the agent knows it. For a block with an allowance the daemon keeps when it was used up, once a day ("allowance used up at 13:23"). An uninstall removes `stats.json`.
- The app's Statistics view shows the same for Today, 7 or 30 days: per block the stops (sites vs apps), the minutes of allowance used and the top sites and apps; stops per day stacked by block, stops by hour of the day, and the recent stops, newest first (a site with its browser: "x.com · Safari"); per block the days browsers were closed because they couldn't be read, and on Today when the allowance was used up.
- Later: time per site and app.

## Interfaces

- Menu bar icon with the current state and allowance left (MVP).
- A window with blocks and filters, a block editor and the unlock sheet (MVP); a visual week grid later.
- `cornctl` CLI for scripts and testing, shipped inside the app and linked into `/usr/local/bin` while the app is installed.
- Updates: the app checks for a new version once a day (Sparkle, signed releases on GitHub) and installs it only after you accept; "Check for Updates…" in the app menu and the menu bar. The daemon and the agent switch to the new version on their own within a minute, without a gap in blocking and without changing blocks, locks, cooldowns or holds.
