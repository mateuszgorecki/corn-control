# corn-control: distraction and adult-content blocker for macOS

corn-control has two parts:

- **DNS filter** (`corn-control-macos.sh`, works today): blocks adult content at the DNS level for the **whole system**, in every browser and every app, with no extensions.
- **Native app** (in development): a Swift app for blocking distractions. Custom blocks for sites, URL paths and apps; weekly schedules; daily allowances; random-text and delay locks; and it works in **any browser**, Firefox and Zen included, without extensions. See [docs/features.md](docs/features.md) and [docs/architecture.md](docs/architecture.md).

> **Arch Linux**: the Linux installer (`corn-control-arch.sh`) lives on the [`linux` branch](https://github.com/mateuszgorecki/corn-control/tree/linux). On Arch-based systems the native app installs as a pacman package built from this branch: see [Linux/README.md](Linux/README.md).

## DNS filter

### Run it

One line, no clone needed:

```bash
curl -fsSL https://raw.githubusercontent.com/mateuszgorecki/corn-control/main/corn-control-macos.sh | sudo bash
```

Or from a clone: `sudo bash corn-control-macos.sh`.

It runs on the stock `/bin/bash` 3.2 and needs nothing installed first (no Homebrew). Everything it sets up is a launchd daemon, so from then on it starts by itself at every boot. You never need to run the script again unless you want to change a setting.

At the end it runs 8 self-checks and asks whether to **lock**. Say no the first time and use the machine normally for a day, then run `sudo corn-control-lock`.

To skip the question, pass a flag (after `-s --` when piping):

| Flag | Effect |
|---|---|
| *(none)* | Ask at the end. If there's no terminal to ask on, don't lock. |
| `--no-lock` | Don't ask, don't lock. For unattended installs. |
| `--lock` | Don't ask, lock right away. |

```bash
curl -fsSL https://raw.githubusercontent.com/mateuszgorecki/corn-control/main/corn-control-macos.sh | sudo bash -s -- --no-lock
```

### What it sets up

| Layer | What it does |
|---|---|
| **Resolver** | `dnscrypt-proxy` listens on `127.0.0.1:53`. It sends queries encrypted to the **CleanBrowsing Adult Filter**, a free filtering resolver. |
| **Blocklists** | HaGeZi **NSFW** (~80k domains), HaGeZi **encrypted-DNS bypass** (~3.3k DoH servers) and **StevenBlack hosts + porn** (~150k domains, includes ads/malware). Together about 220k unique domains. Lists can be plain domains or hosts format; the updater normalizes and de-duplicates them. |
| **SafeSearch** | Google, Bing and DuckDuckGo are forced into safe mode at the DNS level. YouTube is left alone: its Restricted Mode hides comments and channel posts. |
| **Blocked pages** | Browser policy blocks pages a DNS filter can't see, because they live on an allowed domain: by default **YouTube Shorts** (`youtube.com/shorts`). Add more as `host/path` to `BLOCKED_PAGES` at the top of the script. Direct links and reloads are blocked; a Short opened by clicking inside an already-open YouTube tab may still play, since YouTube switches pages without a real navigation. |
| **Firewall** | Plain DNS (53) and DoT (853) are **rejected** unless they go to the local resolver. Public DoH IPs (Cloudflare, Google, Quad9, AdGuard, NextDNS, Mullvad…) are rejected too. |
| **Browsers** | By policy in Firefox, Zen, Chrome, Chromium, Brave and Edge: DoH is off, extensions that need the `proxy` permission (browser "VPN" and proxy extensions) are blocked and disabled if already installed, and proxy settings are locked to a direct connection. Firefox's built-in VPN is turned off, and so are Brave's VPN and "Private window with Tor". Chromium-family browsers also get Google SafeSearch forced on. |
| **Lock** | Config files become immutable. Unlocking means waiting through a **30-minute cooldown**. |

### Details

| Layer | macOS version |
|---|---|
| **Install location** | Everything lives in `/usr/local/corn-control` (`bin/`, `etc/`, `var/` for logs). It's root-owned on purpose: Homebrew on Intel Macs makes `/usr/local/etc` and `/usr/local/sbin` user-writable, and these scripts run as root. `corn-control-lock`, `corn-control-unlock` and `corn-control-update-blocklist` are symlinked into `/usr/local/bin`. |
| **Resolver** | `dnscrypt-proxy` is downloaded from its official GitHub release (latest version, arm64 or x86_64) and runs as the launchd daemon `local.corn-control.dnscrypt-proxy`. Re-run the script to upgrade it. |
| **System DNS** | Every network service (Wi-Fi, Ethernet, Thunderbolt, USB adapters, disabled ones too) gets the manual DNS server `127.0.0.1`, which overrides DHCP and IPv6 router advertisements. Services added later (a new adapter, iPhone hotspot) are pinned by the guard. |
| **iCloud Private Relay** | Safari's Private Relay sends DNS past the local resolver. `mask.icloud.com` and `mask-h2.icloud.com` are blocked, which is Apple's documented signal for Private Relay to switch itself off on this network. |
| **Firewall** | The rules above live in the pf anchor `corn_control`. `/etc/pf.conf` isn't edited: the main ruleset is loaded from it with one extra `anchor "corn_control"` line, and pf is enabled with `pfctl -E`. |
| **Browsers** | Policies go to `/Library/Managed Preferences/<domain>.plist` for Firefox, Zen, Chrome, Chromium, Brave and Edge. Managed Preferences take priority over anything set in `~/Library/Preferences`. Existing keys in those files are kept (an existing file is backed up once to `/usr/local/corn-control/etc/managed/<domain>.plist.orig`). Without MDM, macOS may empty that folder at boot, so the guard puts the files back. Safari has no DoH setting and uses system DNS, but it also has no policy for blocked pages, so Shorts stay reachable there. |
| **Guard** | The launchd daemon `local.corn-control.guard` runs at boot and every 5 minutes. It restores the pf anchor, the resolver and updater daemons, DNS on every network service, and the browser policies. |
| **Blocklist refresh** | The launchd daemon `local.corn-control.update` runs daily around noon (after wake if the Mac was asleep). If a download comes back broken (fewer than 20000 entries), the old list stays. |
| **Lock** | `chflags uchg` on the configs, launchd plists, scripts, the dnscrypt-proxy binary and the policy files, including `allowed-names.txt`. Unlocking has the same 30-minute cooldown. |

### Commands

```bash
sudo corn-control-lock
sudo corn-control-unlock
sudo corn-control-update-blocklist
sudo nano /usr/local/corn-control/etc/allowed-names.txt                # un-block a false positive (unlock first)
sudo nano /usr/local/corn-control/etc/extra-blocked.txt                # add your own domains (unlock first)
sudo launchctl kickstart -k system/local.corn-control.dnscrypt-proxy   # restart the resolver
```

### Test it yourself

```bash
dig +short forcesafesearch.google.com && dig +short www.google.com   # same IP = SafeSearch works
dig @8.8.8.8 apple.com                                               # should fail (firewall)
curl -m4 https://1.1.1.1/dns-query                                   # should fail (DoH blocked)
networksetup -getdnsservers Wi-Fi                                    # 127.0.0.1
sudo pfctl -a corn_control -s rules -v                               # counters show blocked attempts
```

### Things to know

- **Hotel / airport Wi-Fi with a login page** may not open the portal, because the portal's DNS is ignored.
- **VPN apps and "Encrypted DNS" profiles.** A VPN that pushes its own DNS doesn't bypass the filter (pf rejects plain DNS to it), but it can break name resolution while it's connected. In the VPN app, set custom DNS to `127.0.0.1`. Configuration profiles with DNS settings and apps that install a DNS proxy (System Settings → General → VPN & Filters / Device Management) can override system DNS. corn-control can't block those, so treat installing one as a warning sign.
- **Chrome policies** are checked at `chrome://policy`. Chrome, Brave and Edge apply these policies on unmanaged Macs, but a few other Chrome policies (not the ones used here) only work under MDM.
- **Root can undo anything**: `sudo launchctl bootout` stops any daemon. The lock and cooldown don't make it impossible, they make it slow and deliberate. That's the point: stopping an impulse, not an admin.

- **Browser VPN/proxy extensions** are blocked through the `proxy` permission. Firefox needs version 153 or newer for this. Legitimate extensions that ask for that permission (e.g. FoxyProxy) are blocked as well. The locked proxy settings also block a corporate proxy, so if you need one, change `ProxySettings` / `Proxy` in the policies.
- **Proxies and VPNs aren't blocked** by the CleanBrowsing *Adult* filter itself. The *Family* filter blocks them. To make it stricter, change `UPSTREAM="cleanbrowsing-family"` and `CB_BOOTSTRAP=("185.228.168.168" "185.228.169.168")` at the top of the script and re-run it.
- **Tor Browser** bypasses DNS entirely (Brave's built-in Tor windows are disabled by policy, the standalone Tor Browser isn't). If you want to close that door as well, don't install it, or add Tor directory hosts to the extra-blocked list.
- **Restart open browsers** after the first run so they load the policies. Check that they loaded under `about:policies` (Firefox) or `chrome://policy` / `brave://policy`.

### Troubleshooting

- *"dnscrypt-proxy is not answering"*: run `tail -n 50 /usr/local/corn-control/var/dnscrypt-proxy.log`. System DNS is left untouched in that case.
- *"Port 53 is already in use"*: another local DNS server (dnsmasq, a Docker DNS proxy, AdGuard) is running. Stop it and re-run.
- *Remove everything*: `sudo corn-control-unlock`, then:

  ```bash
  for l in guard update dnscrypt-proxy; do
    sudo launchctl bootout system/local.corn-control.$l
    sudo rm /Library/LaunchDaemons/local.corn-control.$l.plist
  done
  sudo pfctl -a corn_control -F all && sudo pfctl -f /etc/pf.conf
  networksetup -listallnetworkservices | tail -n +2 | sed 's/^\*//' |
    while IFS= read -r s; do sudo networksetup -setdnsservers "$s" empty; done
  cd "/Library/Managed Preferences" && sudo rm -f org.mozilla.firefox.plist app.zen-browser.zen.plist \
    com.google.Chrome.plist org.chromium.Chromium.plist com.brave.Browser.plist com.microsoft.Edge.plist
  sudo rm -rf /usr/local/corn-control /usr/local/bin/corn-control-*
  ```

  If `/usr/local/corn-control/etc/managed/` has `.plist.orig` backups, copy them back into `/Library/Managed Preferences` before deleting the folder.
- *Moving from the script to the app*: once the app's daemon runs and its lists are downloaded, run `sudo corn-control-unlock` (30 minutes), then `cornctl migrate`. The daemon takes over DNS, pf and the browser policies with one short pause in name resolution, brings your extra domains and allowed names into the Adult filter and the blocked page into a block "From the script" (30-minute delay lock), then removes the script's files. If its own resolver doesn't answer, the script's comes back as it was. It refuses while the script is locked and says why.

## Native app (in development)

Stage 0 is in place: the shared `CornCore` package (data model, rule matching, weekly schedules, allowances, locks) with tests, the `cornctl` CLI, and an XcodeGen project with stub targets for the app, the user agent and the root daemon. Nothing is enforced yet.

### Install

1. Copy `CornControl.app` to `/Applications` and open it.
2. The app registers its two background services: the root daemon `corn-controld` (the single source of truth for blocks and locks) and the user agent that watches browsers and apps. macOS asks you to allow them: open **System Settings → General → Login Items & Extensions** (the app's **Open Login Items…** button goes there) and turn corn-control on under "Allow in the Background".
3. Back in the app, each service shows `running`; the app starts the agent right after you allow it. Until then the window says which one is still waiting for approval, or that the agent is allowed but not running.
4. `cornctl` comes with the app: once the daemon runs, type `cornctl status` (or `cornctl migrate`, below) in Terminal, nothing to build. The daemon keeps `/usr/local/bin/cornctl` linked to the copy inside the app (`Contents/Helpers/cornctl`), and the window says whether it is. It never replaces a `cornctl` there that it didn't put there.

### Move to another computer

`cornctl export --to corn-control.json` writes the whole configuration to a file (blocks, locks and filters; no statistics or running unlocks), and `cornctl import --from corn-control.json` takes it in on the other computer, a Mac or Linux. If a filter's list address holds a sign-in (a user name or password, or a parameter named like a token, key or password), the export writes nothing and names the filter; `--with-sign-ins` exports the address with its sign-in, so keep that file to yourself. A secret in the address's path isn't recognized. With `--check` the import only says what it would change. An import that would loosen a locked block or filter is refused. On Linux, app rules for Mac apps are kept but close nothing until you choose the Linux app for each: see [Moving from a Mac](Linux/README.md#moving-from-a-mac).

### Uninstall

Choose **Uninstall…** in the app's toolbar (or run `cornctl uninstall`). The daemon decides, the same way it decides every change:

- While a block is active under a closed lock, or a filter is on under a closed lock (Adult, for example), uninstalling is not possible. The sheet names the block or filter that stands in the way: uninstall once the block ends, or after unlocking it. Protection is always locked, so it doesn't count; it goes through its cooldown instead (next point).
- Otherwise it starts right away. Protection goes the way it goes when it is switched off: after its 30-minute cooldown, which a restart doesn't shorten. Until then you can cancel (**Cancel Uninstalling**, or `cornctl uninstall --cancel`) and everything stays as it was.
- Then the daemon stops enforcing blocks, takes down the resolver, pf, the DNS settings and the browser policies, removes its files and the `cornctl` link in `/usr/local/bin` and leaves a tombstone, so it sets nothing up again. Only then does the app unregister the daemon and the agent (if the app isn't running, the next time you open it). Move `CornControl.app` to the Trash afterwards.

What stays: the tombstone and the daemon's clock in `/Library/Application Support/corn-control`, pf switched on if it was on before, the agent's notices and logs in your Library, and the Automation and Accessibility permissions (remove them in **System Settings → Privacy & Security**). Your configuration is not kept: the blocks, the filters and their settings, the locks and the allowance use are all gone after an uninstall. To use corn-control again, open the app and choose **Uninstall… → Set Up Again**. It starts from the built-in filters and no blocks, so save your setup first (`cornctl export --to FILE`) if you want it back.

If the app goes to the Trash without uninstalling, the daemon's files stay locked on disk and its resolver keeps running until the next restart. After that restart no name resolves, because DNS still points at 127.0.0.1. To recover:

1. In **System Settings → Network**, open each network service, then **Details… → DNS**, and remove `127.0.0.1`. Or in Terminal:

   ```bash
   networksetup -listallnetworkservices | tail -n +2 | sed 's/^\*//' |
     while IFS= read -r s; do sudo networksetup -setdnsservers "$s" empty; done
   ```

2. Remove corn-control in **System Settings → General → Login Items & Extensions**.
3. Remove the daemon's files and the browser policies it wrote. First copy any `.plist.orig` from `/Library/Application Support/corn-control/policies/originals` back into `/Library/Managed Preferences` (without the `.orig`):

   ```bash
   sudo chflags -R nouchg "/Library/Application Support/corn-control"
   sudo rm -rf "/Library/Application Support/corn-control"
   ```

   The browser policy files the daemon wrote in `/Library/Managed Preferences` are locked too: unlock each one with `sudo chflags nouchg FILE` before you delete it. Remove the `cornctl` link as well: `sudo rm /usr/local/bin/cornctl`.

### Build a release

```bash
scripts/release.sh                       # Developer ID signed, hardened; notarization skipped (CornControl-unnotarized.zip)
NOTARY_KEY=… NOTARY_KEY_ID=… NOTARY_ISSUER=… scripts/release.sh   # also notarize and staple (CornControl.zip)
SIGN_IDENTITY=- scripts/release.sh       # ad-hoc, for a local check only
NOTARY_KEY=… NOTARY_KEY_ID=… NOTARY_ISSUER=… SPARKLE_ED_KEY_FILE=… scripts/release.sh             # also sign the zip for Sparkle and write appcast.xml
NOTARY_KEY=… NOTARY_KEY_ID=… NOTARY_ISSUER=… SPARKLE_ED_KEY_FILE=… PUBLISH=1 scripts/release.sh   # and publish the GitHub Release v<version>
```

It needs XcodeGen and a `Developer ID Application` identity in the keychain (`SIGN_KEYCHAIN` for another keychain). The notary variables are an App Store Connect API key: its `.p8` path, key ID and issuer ID; keep them out of the repository. `SPARKLE_ED_KEY_FILE` is the path of Sparkle's private EdDSA key (never commit or print it). Raise `MARKETING_VERSION` and the integer `CURRENT_PROJECT_VERSION` in `project.yml` for every release, and push the commit before publishing; publishing refuses a version that is already released. The app ends up in `.build/release/`. Installed copies check that release's appcast once a day and offer the update; see *Signing and distribution* in `docs/architecture.md`. Forks set `BUNDLE_ID_PREFIX` and `DEVELOPMENT_TEAM` in `project.yml`.

```bash
cd CornCore && swift test                         # unit tests
swift run cornctl policy --config blocks.json --at 2026-12-01T19:30 --url https://youtube.com/shorts/x   # blocks.json: a Configuration (Model.swift) as JSON
```

To build the app bundle (needs [XcodeGen](https://github.com/yonaskolb/XcodeGen)):

```bash
xcodegen generate
xcodebuild -project CornControl.xcodeproj -scheme CornControl CODE_SIGNING_ALLOWED=NO build
```

The bundle ID prefix and signing team are set once in `project.yml`.

## License

[MIT](LICENSE)
