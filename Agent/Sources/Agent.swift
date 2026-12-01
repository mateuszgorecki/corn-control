import AppKit
import CornCore
import UserNotifications

/// Enforces the effective policy in the user session: tab redirects through tier 1 (Apple Events) or
/// tier 2 (Accessibility), closing blocked apps and browsers no tier can read (tier 4).
@MainActor
final class Agent {
    /// One running browser process.
    private struct Browser {
        var name: String
        /// `nil` when tier 1 isn't offered (no writable tab URL, or forced to tier 2).
        var session: BrowserSession?
        let ax: AXSession
        var tiers: BrowserTiers
        /// The tier last logged, so changes are logged once.
        var logged: Tier?
        var scanning = false
        var lastFullScan: Date = .distantPast
        /// Index into `pages` of the first block page this browser accepted.
        var firstPage = 0
    }

    private let feed: PolicyFeed
    /// Block pages in order of preference: the bundled file, then the `127.0.0.1` copy.
    private let pages: [BlockPage]
    /// Bundle IDs whose tier 1 is ignored (dev test switch `--tier2`).
    private let forceTier2: Set<String>
    private let finder = BrowserFinder()
    private let terminator: Terminator
    private let ownBundleID = Bundle.main.bundleIdentifier
    private var browsers: [pid_t: Browser] = [:]
    private var timer: Timer?
    private var tier2Timer: Timer?
    private var observers: [NSObjectProtocol] = []
    /// The Accessibility permission as last checked (a live input to tier choice).
    private var trusted = AXIsProcessTrusted()
    private var askedForAccessibility = false

    /// Tier 1: front tab about once a second, every tab every `fullScanInterval` seconds.
    /// Tier 2: the focused window every `tier2Interval` seconds (no background tabs), so a blocked page
    /// lands on the block page within 2 s of loading.
    private let fullScanInterval: TimeInterval = 10
    private let tier2Interval: TimeInterval = 0.5

    init(feed: PolicyFeed, pages: [BlockPage], forceTier2: Set<String> = []) {
        self.feed = feed
        self.pages = pages
        self.forceTier2 = forceTier2
        terminator = Terminator(control: WorkspaceProcesses()) { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
        }
    }

    func start() {
        feed.start()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if !granted { AgentLog.say("notifications not allowed; closing apps silently") }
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
                guard let self, let policy = self.feed.policy(at: Date()) else { return }
                self.scanTabs(policy, tier: .accessibility)
            }
        }
        if !forceTier2.isEmpty { AgentLog.say("test switch: tier 1 ignored for \(forceTier2.sorted().joined(separator: ", "))") }
        AgentLog.say("agent started, Accessibility \(trusted ? "allowed" : "not allowed"), block pages \(pages.map(\.base.absoluteString).joined(separator: ", "))")
    }

    private func tick() {
        guard let policy = feed.policy(at: Date()) else { return }
        enforceProcesses(policy)
        scanTabs(policy, tier: .appleEvents)
    }

    // MARK: Apps and unreadable browsers

    private func enforceProcesses(_ given: EffectivePolicy? = nil) {
        guard let policy = given ?? feed.policy(at: Date()) else { return }
        refreshTrust()
        var processes: [RunningProcess] = []
        var alive = Set<pid_t>()
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            guard let url = app.bundleURL else { continue }
            let pid = app.processIdentifier
            alive.insert(pid)
            let identity = AppIdentity(bundleID: app.bundleIdentifier, path: url.path, executablePath: app.executableURL?.path)
            var state: TierState?
            let verdict = finder.verdict(for: url, bundleID: app.bundleIdentifier)
            if verdict.isBrowser {
                if browsers[pid] == nil {
                    let forced = app.bundleIdentifier.map(forceTier2.contains) ?? false
                    let session = forced ? nil : verdict.tabs.map { BrowserSession(pid: pid, dictionary: $0) }
                    browsers[pid] = Browser(name: "\(app.bundleIdentifier ?? url.path) (pid \(pid))", session: session,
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
        browsers = browsers.filter { alive.contains($0.key) }
        for order in ClosePlanner.orders(for: processes, policy: policy, ownBundleID: ownBundleID) where terminator.close(pid: order.pid) {
            switch order.reason {
            case let .blockedApp(block): AgentLog.say("closing \(order.name) (pid \(order.pid)): blocked by \(block)")
            case let .unreadableBrowser(why): AgentLog.say("closing browser \(order.name) (pid \(order.pid)): tier 4 (\(why)) while a path rule is active")
            }
            notify(order.message)
        }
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

    /// Starts a scan of every idle browser whose active tier is `tier`.
    private func scanTabs(_ policy: EffectivePolicy, tier only: Tier) {
        guard policy.hasBlockingWebRules else { return }
        let now = Date()
        // Each browser has its own queues: a stalled one only holds up its own next scan.
        for (pid, b) in browsers where !b.scanning {
            let tier = b.tiers.active(accessibilityTrusted: trusted)
            guard tier == only else { continue }
            let done: @MainActor @Sendable (ScanResult) -> Void = { [weak self] result in self?.finished(pid: pid, tier: tier, result) }
            switch tier {
            case .appleEvents:
                guard let session = b.session else { continue }
                let all = now.timeIntervalSince(b.lastFullScan) >= fullScanInterval
                browsers[pid]?.scanning = true
                if all { browsers[pid]?.lastFullScan = now }
                session.scan(allTabs: all, firstContact: b.tiers.appleEvents.firstContact, policy: policy, pages: pages,
                             firstPage: b.firstPage, done: done)
            case .accessibility:
                browsers[pid]?.scanning = true
                b.ax.scan(policy: policy, pages: pages, firstPage: b.firstPage, done: done)
            case .close:
                continue
            }
        }
    }

    private func finished(pid: pid_t, tier: Tier, _ result: ScanResult) {
        guard var b = browsers[pid] else { return }
        b.scanning = false
        let before = b.tiers.active(accessibilityTrusted: trusted)
        if let outcome = result.outcome { b.tiers.record(outcome, for: tier) }
        if let page = result.acceptedPage, page != b.firstPage {
            AgentLog.say("\(b.name) refused \(pages[b.firstPage].base.scheme ?? "") block page, using \(pages[page].base.absoluteString)")
            b.firstPage = page
        }
        if result.outcome == .timedOut { AgentLog.say("\(b.name) didn't answer on \(tier): \(result.detail ?? "")") }
        for (from, to) in result.redirected { AgentLog.say("redirected \(b.name) via \(tier): \(from) -> \(to)") }
        for url in result.closed { AgentLog.say("closed a tab of \(b.name) via \(tier): \(url) (no block page took)") }
        let after = b.tiers.active(accessibilityTrusted: trusted)
        if after != before, let detail = result.detail { AgentLog.say("\(b.name) \(tier) failed: \(detail)") }
        logTier(&b)
        browsers[pid] = b
        if after != before { enforceProcesses() }
    }

    // MARK: Notifications

    private func notify(_ message: String) {
        let content = UNMutableNotificationContent()
        content.title = "CornControl"
        content.body = message
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

/// `ProcessControl` over `NSRunningApplication`.
@MainActor
struct WorkspaceProcesses: ProcessControl {
    func terminate(pid: Int32) { _ = NSRunningApplication(processIdentifier: pid)?.terminate() }
    func forceTerminate(pid: Int32) { _ = NSRunningApplication(processIdentifier: pid)?.forceTerminate() }
    func isRunning(pid: Int32) -> Bool { NSRunningApplication(processIdentifier: pid).map { !$0.isTerminated } ?? false }
}
