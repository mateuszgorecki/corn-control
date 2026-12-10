import AppKit
import CoreGraphics
import CornCore
import UserNotifications

/// Enforces the effective policy in the user session: tab redirects through tier 1 (Apple Events) or
/// tier 2 (Accessibility), closing blocked apps and browsers no tier can read (tier 4).
@MainActor
final class Agent {
    /// One running browser process.
    private struct Browser {
        var name: String
        var bundleID: String?
        /// `nil` when tier 1 isn't offered (no writable tab URL, or forced to tier 2).
        var session: BrowserSession?
        let ax: AXSession
        var tiers: BrowserTiers
        /// The tier last logged, so changes are logged once.
        var logged: Tier?
        var scanning = false
        /// A tier-2 scan runs while tier 1 still waits (`BrowserTiers.backup`).
        var backupScanning = false
        var lastFullScan: Date = .distantPast
        /// Index into `pages` of the first block page this browser accepted.
        var firstPage = 0
        /// The front tab's URL from the last scan that read it, and when (for metering).
        var front = FrontTabRecord()
        /// The kind of answer tier 1's URL getter last gave, logged when it changes.
        var frontAnswer: String?
        /// The Automation consent to this process when last checked; `nil` before the check that precedes
        /// the first tier-1 event.
        var consent: AutomationConsent?
        /// A scan of it was answered and its result applied (`FirstEnforcement`).
        var settled = false
        /// The key its Automation prompt counts under (once per agent run).
        var consentKey: String { bundleID ?? name }
    }

    private let feed: PolicyFeed
    /// Block pages in order of preference: the bundled file, then the `127.0.0.1` copy.
    private let pages: [BlockPage]
    /// Bundle IDs whose tier 1 is ignored (dev test switch `--tier2`).
    private let forceTier2: Set<String>
    private let finder = BrowserFinder()
    private let terminator: Terminator
    /// Closes System Settings and the guarded panes' extensions, forcing them after `paneGrace` seconds.
    private let settingsTerminator: Terminator
    private let paneTerminator: Terminator
    private static let paneGrace: TimeInterval = 0.5
    private let ownBundleID = Bundle.main.bundleIdentifier
    private var browsers: [pid_t: Browser] = [:]
    private var timer: Timer?
    private var tier2Timer: Timer?
    private var observers: [NSObjectProtocol] = []
    /// The Accessibility permission as last checked (a live input to tier choice).
    private var trusted = AXIsProcessTrusted()
    private var askedForAccessibility = false
    /// Dev test switch `--assume-active`: the user counts as active without input events.
    private let assumeActive: Bool
    /// The daemon's time at the last meter tick; `nil` before the first one.
    private var lastMeterTick: Date?
    /// The blocks the last meter tick counted, so changes are logged once.
    private var counting: Set<UUID> = []
    /// Which block notices are due; its posted keys are saved to `noticeFile` so a restart repeats none.
    private var notices: NoticePlanner
    private let noticeFile: URL
    /// The notification permission as last read, and when it is read next (a change retries refused notices).
    private var permission: UNAuthorizationStatus?
    private var nextPermissionCheck = Date.distantPast
    private let permissionInterval: TimeInterval = 5
    /// Which browsers' Automation prompt this run caused (each prompts once).
    private var automation = AutomationRequests()
    /// When browsers whose tier 1 failed have their Automation consent checked again (it may be allowed since).
    private var nextConsentCheck = Date.distantPast
    /// Whether the agent has enforced once; its reports keep the daemon's backstop off from then on.
    private var firstEnforcement = FirstEnforcement()

    /// Tier 1: front tab about once a second, every tab every `fullScanInterval` seconds.
    /// Tier 2: the focused window every `tier2Interval` seconds (no background tabs), so a blocked page
    /// lands on the block page within 2 s of loading.
    private let fullScanInterval: TimeInterval = 10
    private let tier2Interval: TimeInterval = 0.5

    init(feed: PolicyFeed, pages: [BlockPage], noticeFile: URL, noticeLeadMinutes: Int, forceTier2: Set<String> = [],
         assumeActive: Bool = false) {
        self.feed = feed
        self.noticeFile = noticeFile
        notices = NoticePlanner(leadMinutes: noticeLeadMinutes, posted: Self.loadPosted(noticeFile))
        self.pages = pages
        self.forceTier2 = forceTier2
        self.assumeActive = assumeActive
        let later: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
        }
        terminator = Terminator(control: WorkspaceProcesses(), after: later)
        settingsTerminator = Terminator(control: WorkspaceProcesses(), grace: Self.paneGrace, after: later)
        paneTerminator = Terminator(control: SignalProcesses(), grace: Self.paneGrace, after: later)
    }

    func start() {
        feed.start()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if !granted {
                AgentLog.say("notifications not allowed; closing apps and changing blocks silently\(error.map { ": \($0.localizedDescription)" } ?? "")")
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.enforceProcesses() }
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated { if let pid { self?.browsers[pid] = nil } }
        })
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tier2Timer = Timer.scheduledTimer(withTimeInterval: tier2Interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let policy = self.feed.policy(at: self.feed.now()) else { return }
                self.useNotBrowsers(policy)
                self.guardSettings(policy)
                self.scanTabs(policy, tier: .accessibility)
            }
        }
        if !forceTier2.isEmpty { AgentLog.say("test switch: tier 1 ignored for \(forceTier2.sorted().joined(separator: ", "))") }
        if assumeActive { AgentLog.say("test switch: the user counts as active") }
        AgentLog.say("notices \(Int(notices.lead / 60)) min ahead, posted ones kept in \(noticeFile.path)")
        AgentLog.say("agent started, Accessibility \(trusted ? "allowed" : "not allowed"), block pages \(pages.map(\.base.absoluteString).joined(separator: ", "))")
    }

    /// Runs the update exit once an update replaced the executable (see `exitForUpdate`).
    private lazy var updateExit = AgentUpdateExiter(
        flush: { [feed] done in feed.flush(done) },
        unreported: { [feed] in feed.hasUnreported() },
        lockedOut: { RunningCode.ownChangedOnDisk() },
        schedule: { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) } },
        exit: { reason in
            AgentLog.say(reason)
            exit(0)
        },
        log: AgentLog.say)

    /// An update replaced the agent's executable: reports the counted use, then exits so launchd's KeepAlive
    /// starts the new binary. The report goes out on the feed's queue, so enforcement and metering go on
    /// meanwhile; the agent exits once a report was recorded and nothing counted since is unreported (checked on
    /// the main queue, where the meter ticks, right before the exit), or at once when the daemon refuses this
    /// process for good (its code no longer matches the file on disk). Otherwise it keeps enforcing and tries
    /// again every few seconds on its own (`AgentUpdateExiter`).
    func exitForUpdate() { updateExit.start() }

    private func tick() {
        let now = feed.now()
        // One snapshot per tick: notices read the configuration the policy was worked out from.
        guard let policy = feed.policy(at: now) else { return }
        useNotBrowsers(policy)
        meter(policy, at: now)
        checkPermission(at: now)
        recheckConsent(at: now)
        postNotices(policy)
        enforceProcesses(policy)
        scanTabs(policy, tier: .appleEvents)
        markEnforcedOnce(policy)
    }

    /// Tells the feed once the agent has really enforced (`FirstEnforcement`): a scan of every tracked browser
    /// was answered and applied, or it falls to tier 4. From then on its reports keep the daemon's backstop off.
    private func markEnforcedOnce(_ policy: EffectivePolicy) {
        guard !firstEnforcement.done else { return }
        let states = browsers.values.map { FirstEnforcement.browser(settled: $0.settled, tiers: $0.tiers, accessibilityTrusted: trusted) }
        guard firstEnforcement.tick(hasWebRules: policy.hasWebRules, browsers: states) else { return }
        AgentLog.say("enforced once (\(states.count) browsers settled): reports count as liveness from now on")
        feed.markEnforced()
    }

    /// Applies the user's not-a-browser list from `policy`'s configuration: when it changed, the browser cache
    /// is dropped and listed apps stop being tracked, so their tabs are no longer read or metered.
    private func useNotBrowsers(_ policy: EffectivePolicy) {
        guard finder.use(notBrowsers: policy.configuration.notBrowsers) else { return }
        browsers = browsers.filter { !finder.isListed($0.value.bundleID) }
    }

    // MARK: Metering

    /// Counts the time since the last tick for blocks with allowance left that catch the frontmost app or
    /// the active tab of the frontmost browser, while the user is active.
    private func meter(_ policy: EffectivePolicy, at now: Date) {
        let elapsed = lastMeterTick.map { now.timeIntervalSince($0) } ?? 0
        lastMeterTick = now
        // `kCGAnyInputEventType` (~0); should it ever be refused, the user counts as active (counts more, not less).
        let anyInput = CGEventType(rawValue: ~0)
        let idle = assumeActive ? 0 : anyInput.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) } ?? 0
        var app: AppIdentity?
        var url: String?
        var unreadable = false
        if let front = NSWorkspace.shared.frontmostApplication, let bundle = front.bundleURL {
            app = AppIdentity(bundleID: front.bundleIdentifier, path: bundle.path, executablePath: front.executableURL?.path)
            if let b = browsers[front.processIdentifier] {
                // A browser whose front tab wasn't read lately (no tier reads it, or reads failed) counts
                // against every web allowance: fail closed.
                switch b.front.reading(at: now, tier: b.tiers.active(accessibilityTrusted: trusted)) {
                case let .present(read): url = read
                case .absent: break
                case .unreadable: unreadable = true
                }
            }
        }
        let counted = feed.meter(elapsed: elapsed, idle: idle, app: app, url: url, tabUnreadable: unreadable, policy: policy)
        guard counted != counting else { return }
        counting = counted
        let names = policy.active.filter { counted.contains($0.block.id) }.map(\.block.name)
        let why = unreadable ? " (front browser tab unreadable)" : ""
        AgentLog.say(names.isEmpty ? "counting no allowance" : "counting allowance of \(names.joined(separator: ", "))\(why)")
    }

    // MARK: Apps and unreadable browsers

    private func enforceProcesses(_ given: EffectivePolicy? = nil) {
        guard let policy = given ?? feed.policy(at: feed.now()) else { return }
        useNotBrowsers(policy)
        refreshTrust()
        var processes: [RunningProcess] = []
        // Running apps classified as browsers now; a tracked one that quit or no longer is one drops out below.
        var browsing = Set<pid_t>()
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            guard let url = app.bundleURL else { continue }
            let pid = app.processIdentifier
            let identity = AppIdentity(bundleID: app.bundleIdentifier, path: url.path, executablePath: app.executableURL?.path)
            var state: TierState?
            let verdict = finder.verdict(for: url, bundleID: app.bundleIdentifier)
            if verdict.isBrowser {
                browsing.insert(pid)
                if browsers[pid] == nil {
                    let forced = app.bundleIdentifier.map(forceTier2.contains) ?? false
                    let session = forced ? nil : verdict.tabs.map { BrowserSession(pid: pid, dictionary: $0) }
                    browsers[pid] = Browser(name: "\(app.bundleIdentifier ?? url.path) (pid \(pid))", bundleID: app.bundleIdentifier, session: session,
                                            ax: AXSession(pid: pid), tiers: BrowserTiers(scriptable: session != nil))
                }
                if var b = browsers[pid] {
                    logTier(&b)
                    browsers[pid] = b
                    state = b.tiers.state(accessibilityTrusted: trusted)
                }
            }
            processes.append(RunningProcess(pid: pid, name: app.localizedName ?? url.lastPathComponent, identity: identity, browser: state))
        }
        browsers = browsers.filter { browsing.contains($0.key) }
        feed.setBrowsers(finder.browserIDs())
        let identities = Dictionary(processes.map { ($0.pid, $0.identity) }, uniquingKeysWith: { a, _ in a })
        for order in ClosePlanner.orders(for: processes, policy: policy, ownBundleID: ownBundleID) where terminator.close(pid: order.pid) {
            let block: Block?
            switch order.reason {
            case let .blockedApp(name):
                AgentLog.say("closing \(order.name) (pid \(order.pid)): blocked by \(name)")
                block = identities[order.pid].flatMap { policy.blockingBlock(for: $0) }
            case let .unreadableBrowser(why):
                AgentLog.say("closing browser \(order.name) (pid \(order.pid)): tier 4 (\(why)) while a path rule is active")
                block = policy.urlVisibilityBlock
            }
            if let block, let identity = identities[order.pid] {
                feed.noteStop(.app(bundleID: identity.bundleID, path: identity.path, block: block.id, at: feed.now()))
            }
            notify(order.message)
        }
    }

    /// Closes System Settings while it shows the Date & Time or Login Items pane and a locked block is blocking
    /// (every `tier2Interval` seconds, so it closes within 2 s of opening).
    private func guardSettings(_ policy: EffectivePolicy) {
        let engine = LockEngine(clock: feed.clock())
        let locks = feed.lockStates()
        guard SettingsGuard.guardingBlock(policy: policy, locks: locks, engine: engine) != nil else { return }
        let settings = NSRunningApplication.runningApplications(withBundleIdentifier: SettingsGuard.settingsBundleID)
            .filter { !$0.isTerminated }.map(\.processIdentifier)
        guard !settings.isEmpty, let order = SettingsGuard.order(processes: SessionProcesses.list(), settingsPIDs: settings,
                                                                 policy: policy, locks: locks, engine: engine)
        else { return }
        var started = false
        for pid in order.pids {
            let closing = settings.contains(pid) ? settingsTerminator.close(pid: pid) : paneTerminator.close(pid: pid)
            started = started || closing
        }
        guard started else { return }
        AgentLog.say("closing System Settings (pids \(order.pids.map(String.init).joined(separator: ", "))): "
            + "\(order.panes.map(\.title).joined(separator: ", ")) open while \(order.block) is locked")
        notify(order.message)
    }

    /// Checks the Accessibility permission, and asks for it once when a browser needs tier 2.
    private func refreshTrust() {
        let now = AXIsProcessTrusted()
        if now != trusted { AgentLog.say("Accessibility \(now ? "allowed" : "not allowed") now") }
        trusted = now
        guard !trusted, !askedForAccessibility, browsers.values.contains(where: { $0.tiers.appleEvents.state.isUnavailable }) else { return }
        askedForAccessibility = true
        // The value of `kAXTrustedCheckOptionPrompt`, a global var Swift 6 won't read.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    private func logTier(_ b: inout Browser) {
        let tier = b.tiers.active(accessibilityTrusted: trusted)
        guard tier != b.logged else { return }
        b.logged = tier
        var why = ""
        if case let .unavailable(reason) = b.tiers.state(accessibilityTrusted: trusted) { why = " (\(reason))" }
        else if tier == .accessibility, case let .unavailable(reason) = b.tiers.appleEvents.state { why = " (tier 1: \(reason))" }
        AgentLog.say("\(b.name) uses \(tier)\(why)")
    }

    // MARK: Tiers 1 and 2

    /// Starts a scan of every idle browser whose active tier is `tier`, and on tier 2 also of every browser whose
    /// tier 1 still waits (an unanswered Automation prompt must not leave its tabs unenforced).
    private func scanTabs(_ policy: EffectivePolicy, tier only: Tier) {
        guard policy.hasWebRules else { return }
        let now = feed.now()
        // Each browser has its own queues: a stalled one only holds up its own next scan.
        for (pid, b) in browsers {
            if only == .accessibility, !b.backupScanning, b.tiers.backup(accessibilityTrusted: trusted) == .accessibility {
                browsers[pid]?.backupScanning = true
                b.ax.scan(policy: policy, pages: pages, firstPage: b.firstPage, now: { [feed] in feed.now() }) { [weak self] result in
                    self?.finished(pid: pid, tier: .accessibility, backup: true, result)
                }
            }
            guard !b.scanning else { continue }
            let tier = b.tiers.active(accessibilityTrusted: trusted)
            guard tier == only else { continue }
            let done: @MainActor @Sendable (ScanResult) -> Void = { [weak self] result in self?.finished(pid: pid, tier: tier, backup: false, result) }
            switch tier {
            case .appleEvents:
                guard let session = b.session else { continue }
                if b.consent == nil {
                    // Before the first event: macOS prompts for an event only while nobody asked yet.
                    browsers[pid]?.scanning = true
                    session.checkConsent { [weak self] consent in self?.consentChecked(pid: pid, consent) }
                    continue
                }
                let all = now.timeIntervalSince(b.lastFullScan) >= fullScanInterval
                browsers[pid]?.scanning = true
                if all { browsers[pid]?.lastFullScan = now }
                session.scan(allTabs: all, firstContact: b.tiers.appleEvents.firstContact, policy: policy, pages: pages,
                             firstPage: b.firstPage, now: { [feed] in feed.now() }, done: done)
            case .accessibility:
                browsers[pid]?.scanning = true
                b.ax.scan(policy: policy, pages: pages, firstPage: b.firstPage, now: { [feed] in feed.now() }, done: done)
            case .close:
                continue
            }
        }
    }

    /// The consent check before a browser's first tier-1 event: lets that event ask (once per browser), or
    /// leaves tier 1 for this process when macOS wouldn't prompt.
    private func consentChecked(pid: pid_t, _ consent: AutomationConsent) {
        guard var b = browsers[pid] else { return }
        b.scanning = false
        b.consent = consent
        let before = b.tiers.active(accessibilityTrusted: trusted)
        switch automation.firstContact(b.consentKey, consent: consent) {
        case .send:
            let asking = consent == .notAsked ? ", asking now (the prompt names \(AutomationSettings.entryName))" : ""
            AgentLog.say("\(b.name) Automation: \(consent.label)\(asking)")
        case let .skip(why):
            AgentLog.say("\(b.name) Automation: \(consent.label), tier 1 not tried (\(why); "
                + "System Settings → Privacy & Security → Automation → \(AutomationSettings.entryName))")
            b.tiers.record(.denied, for: .appleEvents)
        }
        logTier(&b)
        browsers[pid] = b
        if b.tiers.active(accessibilityTrusted: trusted) != before { enforceProcesses() }
    }

    /// Every `permissionInterval` seconds, checks the Automation consent of browsers whose tier 1 failed after
    /// a consent check; one allowed since gets tier 1 again (as if the browser had just started).
    private func recheckConsent(at now: Date) {
        guard now >= nextConsentCheck else { return }
        nextConsentCheck = now.addingTimeInterval(permissionInterval)
        for (pid, b) in browsers where !b.scanning && b.consent != nil && b.tiers.appleEvents.state.isUnavailable {
            guard let session = b.session else { continue }
            browsers[pid]?.scanning = true
            session.checkConsent { [weak self] consent in self?.consentRechecked(pid: pid, consent) }
        }
    }

    private func consentRechecked(pid: pid_t, _ consent: AutomationConsent) {
        guard var b = browsers[pid] else { return }
        b.scanning = false
        let retry = AutomationRequests.retry(last: b.consent, now: consent)
        if consent != b.consent { AgentLog.say("\(b.name) Automation: \(consent.label) now") }
        b.consent = consent
        if retry {
            let before = b.tiers.active(accessibilityTrusted: trusted)
            b.tiers.retryAppleEvents()
            logTier(&b)
            browsers[pid] = b
            if b.tiers.active(accessibilityTrusted: trusted) != before { enforceProcesses() }
        } else {
            browsers[pid] = b
        }
    }

    /// A scan of `tier` came back; `backup`: a tier-2 scan while tier 1 still waits (`BrowserTiers.backup`).
    private func finished(pid: pid_t, tier: Tier, backup: Bool, _ result: ScanResult) {
        guard var b = browsers[pid] else { return }
        if backup { b.backupScanning = false } else { b.scanning = false }
        // Only an answer enforced anything; a failed scan moves the browser on to another tier or to tier 4.
        if !b.settled, FirstEnforcement.settles(result.outcome, frontRead: result.frontRead, backup: backup) {
            b.settled = true
            if backup { AgentLog.say("\(b.name) enforced through tier 2 while tier 1 waits (Automation prompt or first Apple Event)") }
        }
        b.front.record(read: result.frontRead, url: result.frontURL, at: feed.now())
        if let answer = result.frontAnswer, answer != b.frontAnswer {
            AgentLog.say("\(b.name) tier 1 front tab URL: \(answer)\(result.frontRead ? "" : " (unread)")")
            b.frontAnswer = answer
        }
        let before = b.tiers.active(accessibilityTrusted: trusted)
        if let outcome = result.outcome { b.tiers.record(outcome, for: tier) }
        if let page = result.sweep.acceptedPage, page != b.firstPage {
            AgentLog.say("\(b.name) refused \(pages[b.firstPage].base.scheme ?? "") block page, using \(pages[page].base.absoluteString)")
            b.firstPage = page
        }
        if result.outcome == .timedOut { AgentLog.say("\(b.name) didn't answer on \(tier): \(result.detail ?? "")") }
        for (from, to) in result.sweep.redirected { AgentLog.say("redirected \(b.name) via \(tier): \(from) -> \(to)") }
        for url in result.sweep.closed { AgentLog.say("closed a tab of \(b.name) via \(tier): \(url) (no block page took)") }
        // Stamped with the block that enforced them and when, even if the scan failed after them.
        for stop in result.sweep.stops { feed.noteStop(stop) }
        let after = b.tiers.active(accessibilityTrusted: trusted)
        if after != before, let detail = result.detail { AgentLog.say("\(b.name) \(tier) failed: \(detail)") }
        logTier(&b)
        browsers[pid] = b
        if after != before { enforceProcesses() }
    }

    // MARK: Notifications

    /// Posts the block notices due under `policy` (the daemon's state plus unreported use, and the configuration
    /// it was worked out from). A notice counts as posted (and is saved) only once the notification centre took
    /// it; a refused one is retried later.
    private func postNotices(_ policy: EffectivePolicy) {
        for notice in notices.due(policy: policy, clock: feed.clock()) {
            let refusals = notices.refusals(of: notice.key)
            AgentLog.say("notice \(refusals > 0 ? "retried after \(refusals) refusal\(refusals == 1 ? "" : "s")" : "due"): \(notice.title) (\(notice.key))")
            post(notice.title, notice.body, identifier: notice.key) { [weak self] posted in
                guard let self else { return }
                if posted {
                    notices.delivered(notice.key, at: feed.now())
                    savePosted()
                } else {
                    notices.refused(notice.key, handedOut: policy.at, at: feed.now())
                }
            }
        }
    }

    /// Reads the notification permission every `permissionInterval` seconds; when it changes, refused notices
    /// that still apply are tried again at once.
    private func checkPermission(at now: Date) {
        guard now >= nextPermissionCheck else { return }
        nextPermissionCheck = now.addingTimeInterval(permissionInterval)
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status = settings.authorizationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, status != permission else { return }
                    if permission != nil {
                        AgentLog.say("notification permission changed to \(status.name), retrying refused notices")
                        notices.permissionChanged(at: feed.now())
                    }
                    permission = status
                }
            }
        }
    }

    private func notify(_ message: String) {
        post("CornControl", message, identifier: UUID().uuidString)
    }

    /// Posts a notification, logs it once the notification centre lists it as delivered, and tells `done`
    /// on the main actor whether the notification centre took it.
    private func post(_ title: String, _ body: String, identifier: String, done: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) { error in
            DispatchQueue.main.async { MainActor.assumeIsolated { done?(error == nil) } }
            if let error {
                AgentLog.say("notification \(identifier) not posted: \(error.localizedDescription)")
                return
            }
            UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
                let shown = delivered.contains { $0.request.identifier == identifier }
                AgentLog.say("notification \(identifier) \(shown ? "delivered" : "posted, not listed as delivered"): \(title)")
            }
        }
    }

    private static func loadPosted(_ url: URL) -> [String: Date] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        do {
            return try JSONDecoder().decode([String: Date].self, from: data)
        } catch {
            AgentLog.say("can't read \(url.path), starting without posted notices: \(error)")
            return [:]
        }
    }

    private func savePosted() {
        do {
            try FileManager.default.createDirectory(at: noticeFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(notices.posted).write(to: noticeFile, options: .atomic)
        } catch {
            AgentLog.say("can't save posted notices to \(noticeFile.path): \(error)")
        }
    }
}

extension UNAuthorizationStatus {
    /// The status as a word for the log.
    var name: String {
        switch self {
        case .notDetermined: "not determined"
        case .denied: "denied"
        case .authorized: "allowed"
        case .provisional: "provisional"
        case .ephemeral: "ephemeral"
        @unknown default: "unknown (\(rawValue))"
        }
    }
}

/// `ProcessControl` over `NSRunningApplication`.
@MainActor
struct WorkspaceProcesses: ProcessControl {
    func terminate(pid: Int32) { _ = NSRunningApplication(processIdentifier: pid)?.terminate() }
    func forceTerminate(pid: Int32) { _ = NSRunningApplication(processIdentifier: pid)?.forceTerminate() }
    func isRunning(pid: Int32) -> Bool { NSRunningApplication(processIdentifier: pid).map { !$0.isTerminated } ?? false }
}
