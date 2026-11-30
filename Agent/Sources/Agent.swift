import AppKit
import CornCore
import UserNotifications

/// Enforces the effective policy in the user session: tier-1 tab redirects, closing blocked apps
/// and browsers the agent can't read.
@MainActor
final class Agent {
    /// One running browser.
    private struct Browser {
        var bundleID: String
        var access: TabAccess?
        var tier1: Tier1State
        var scanning = false
        var lastFullScan: Date = .distantPast
    }

    private let feed: PolicyFeed
    private let page: BlockPage
    private let finder = BrowserFinder()
    private let scanner = TabScanner()
    private let terminator: Terminator
    private let ownBundleID = Bundle.main.bundleIdentifier
    private var browsers: [pid_t: Browser] = [:]
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    /// Front tab about once a second, every tab every `fullScanInterval` seconds.
    private let fullScanInterval: TimeInterval = 10

    init(feed: PolicyFeed, page: BlockPage) {
        self.feed = feed
        self.page = page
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
        AgentLog.say("agent started, block page \(page.base.absoluteString)")
    }

    private func tick() {
        guard let policy = feed.policy(at: Date()) else { return }
        enforceProcesses(policy)
        scanTabs(policy)
    }

    // MARK: Apps and unreadable browsers

    private func enforceProcesses(_ given: EffectivePolicy? = nil) {
        guard let policy = given ?? feed.policy(at: Date()) else { return }
        var processes: [RunningProcess] = []
        var alive = Set<pid_t>()
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            guard let url = app.bundleURL else { continue }
            let pid = app.processIdentifier
            alive.insert(pid)
            let identity = AppIdentity(bundleID: app.bundleIdentifier, path: url.path, executablePath: app.executableURL?.path)
            var tier1: Tier1State?
            let verdict = finder.verdict(for: url, bundleID: app.bundleIdentifier)
            if verdict.isBrowser {
                if browsers[pid] == nil {
                    let state: Tier1State = verdict.access == nil || app.bundleIdentifier == nil
                        ? .unavailable("no tab URL in its scripting dictionary") : .pending
                    browsers[pid] = Browser(bundleID: app.bundleIdentifier ?? url.path, access: verdict.access, tier1: state)
                }
                tier1 = browsers[pid]?.tier1
            }
            processes.append(RunningProcess(pid: pid, name: app.localizedName ?? url.lastPathComponent, identity: identity, browser: tier1))
        }
        browsers = browsers.filter { alive.contains($0.key) }
        for order in ClosePlanner.orders(for: processes, policy: policy, ownBundleID: ownBundleID) where terminator.close(pid: order.pid) {
            switch order.reason {
            case let .blockedApp(block): AgentLog.say("closing \(order.name) (pid \(order.pid)): blocked by \(block)")
            case let .unreadableBrowser(why): AgentLog.say("closing browser \(order.name) (pid \(order.pid)): tier 1 unavailable (\(why)) while a path rule is active")
            }
            notify(order.message)
        }
    }

    // MARK: Tier 1

    private func scanTabs(_ policy: EffectivePolicy) {
        guard policy.hasBlockingWebRules else { return }
        let now = Date()
        for (pid, b) in browsers where !b.scanning {
            guard let access = b.access else { continue }
            if case .unavailable = b.tier1 { continue }
            let all = now.timeIntervalSince(b.lastFullScan) >= fullScanInterval
            browsers[pid]?.scanning = true
            if all { browsers[pid]?.lastFullScan = now }
            scanner.scan(bundleID: b.bundleID, access: access, allTabs: all, policy: policy, page: page) { [weak self] result in
                self?.finished(pid: pid, result)
            }
        }
    }

    private func finished(pid: pid_t, _ result: ScanResult) {
        guard var b = browsers[pid] else { return }
        b.scanning = false
        let before = b.tier1
        switch result.status {
        case .answered: b.tier1 = .working
        case let .unavailable(why): b.tier1 = .unavailable(why)
        case let .noAnswer(why): if before != .pending { AgentLog.say("\(b.bundleID) didn't answer: \(why)") }
        }
        if b.tier1 != before { AgentLog.say("\(b.bundleID) tier 1: \(b.tier1)") }
        browsers[pid] = b
        for (from, to) in result.redirected { AgentLog.say("redirected \(b.bundleID): \(from) -> \(to)") }
        if case .unavailable = b.tier1 { enforceProcesses() }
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
