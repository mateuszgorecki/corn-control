import CornAgent
import CornCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Enforces the effective policy in the user's graphical session on Linux: reads the pages every browser window
/// shows through AT-SPI, makes blocked ones go away (`PageGuard`), and closes browsers it can't read while a block
/// needs to see paths or exceptions. Its usage reports are the daemon's heartbeat. Blocked apps are the daemon's.
@MainActor
final class LinuxAgent {
    private struct Tracked {
        var process: BrowserProcess
        let session: BrowserSession
        var tracker = TierTracker(tier: .accessibility)
        var scanning = false
        /// A read was answered, or it fell to closing.
        var settled = false
        var logged: TierState?
        var front = FrontTabRecord()
        /// The last read was answered (`ReadPlan` reads the others every tick).
        var answered = false
        var lastRead = Date.distantPast
        /// Reads in a row that ended because the browser's bus connection went (`ReadPlan.Browser.gone`).
        var gone = 0
    }

    private let feed: PolicyFeed
    private let compositor: HyprlandSockets?
    private let scanner = BrowserScanner()
    private var browsers: [Int32: Tracked] = [:]
    private var terminator: Terminator!
    private var active: CompositorWindow?
    private var enforced = false
    private var lastMeter: Date?
    private var counting: Set<UUID> = []
    private var timers: [DispatchSourceTimer] = []
    private var wakePending = false
    private var plan = ReadPlan()
    private var lastEnvironmentCheck = Date.distantPast
    private var notBrowsers: [String] = []
    /// Whether the user is there (the compositor's idle notification, logind), for the meter.
    private var presence = Presence()
    private var loggedPresence: String?
    /// Block notices (as on macOS) and what the agent closed, as desktop notifications.
    private let notices: AgentNotices
    /// The tray icon (`TrayIcon`), on its own thread and bus connection.
    private var tray: TrayIcon?
    private let devDirectory: URL?
    /// When the tray last started the window: a burst of clicks starts it once.
    private var lastOpen: Date?

    init(feed: PolicyFeed, compositor: HyprlandSockets?, noticeFile: URL, noticeLeadMinutes: Int, devDirectory: URL?,
         notifier: NotificationPoster = DesktopNotifications()) {
        self.feed = feed
        self.compositor = compositor
        self.devDirectory = devDirectory
        notices = AgentNotices(file: noticeFile, leadMinutes: noticeLeadMinutes, poster: notifier, log: { say($0) }) { work in
            DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
        }
        terminator = Terminator(control: SignalControl()) { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
        }
    }

    func start() {
        feed.start()
        let tick = DispatchSource.makeTimerSource(queue: .main)
        tick.schedule(deadline: .now() + 0.5, repeating: 1, leeway: .milliseconds(100))
        tick.setEventHandler { MainActor.assumeIsolated { self.tick() } }
        tick.resume()
        timers = [tick]
        if let compositor {
            compositor.watch { event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self.wake(event) } }
            }
            say("watching \(compositor.name) (\(compositor.folder() ?? "no instance yet"))")
        } else {
            say("no compositor the agent knows: blocked pages close their browser")
        }
        watchPresence()
        let tray = TrayIcon(open: { token in
            DispatchQueue.main.async { MainActor.assumeIsolated { self.openWindow(token: token) } }
        }, log: { say($0) })
        tray.start(trayState(at: feed.now()))
        self.tray = tray
        say("notices \(Int(notices.lead / 60)) min ahead, posted ones kept in \(notices.file.path)")
        say("agent started")
    }

    /// A compositor event: reads the browsers soon (a tab switch or a page load changes the window title; a new
    /// window may be a new browser). Events close together give one read.
    private func wake(_ event: CompositorEvent) {
        // The meter matches the focused window by its title: a new title of that window is read too.
        switch event {
        case .focus: refreshActive()
        case let .title(address) where address == active?.address: refreshActive()
        default: break
        }
        var processes = false
        switch event {
        case .opened, .closed: processes = true
        case .focus, .title: break
        }
        if processes { processesChanged = true }
        guard !wakePending else { return }
        wakePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            MainActor.assumeIsolated {
                self.wakePending = false
                guard let policy = self.feed.policy(at: self.feed.now()) else { return }
                if self.processesChanged {
                    self.processesChanged = false
                    self.refreshBrowsers(policy)
                }
                self.plan.readAll(at: Date())
                self.scanAll(policy)
            }
        }
    }

    /// A window opened, closed or took focus since the last look at the processes.
    private var processesChanged = false

    /// The settings browsers need to show their pages over AT-SPI (`AccessibilitySettings`); the Chromium switch
    /// can't be given this way (see `Linux/README.md`).
    static let accessibilityEnvironment: KeyValuePairs = ["GNOME_ACCESSIBILITY": "1", "ACCESSIBILITY_ENABLED": "1"]
    private var environmentGiven: String?

    /// Gives a Hyprland instance the accessibility settings once (again after it restarted), for the browsers it
    /// starts from then on. `environment.d` gives them to the programs the user's systemd starts.
    private func giveEnvironment() {
        guard let compositor, let folder = compositor.folder(), folder != environmentGiven else { return }
        do {
            try compositor.setEnvironment(Self.accessibilityEnvironment)
            environmentGiven = folder
            say("\(compositor.name) starts programs with GNOME_ACCESSIBILITY=1 and ACCESSIBILITY_ENABLED=1 from now on")
        } catch {
            environmentGiven = folder
            say("can't give \(compositor.name) the accessibility settings: \(error)")
        }
    }

    private func refreshActive() {
        active = try? compositor?.activeWindow()
    }

    private func tick() {
        if OwnExecutable.replaced() {
            say("a new corn-control-agent is on disk: exiting so systemd starts it")
            feed.flush(final: true) { _ in exit(0) }
            return
        }
        let wall = Date()
        if abs(wall.timeIntervalSince(lastEnvironmentCheck)) >= ReadPlan.safetyInterval {
            lastEnvironmentCheck = wall
            giveEnvironment()
        }
        let now = feed.now()
        let current = feed.policy(at: now)
        tray?.update(trayState(policy: current))
        guard let policy = current else { return }
        let due = plan.due(at: wall, policy: policy,
                           browsers: browsers.mapValues { ReadPlan.Browser(answered: $0.answered, lastRead: $0.lastRead, gone: $0.gone) },
                           front: active?.pid, away: presence.away)
        if due.processes {
            // The safety poll, or the policy changed: look at the focus and the processes again too.
            refreshActive()
            refreshBrowsers(policy)
        }
        closeUnreadable(policy)
        if due.all { scanAll(policy) } else if !due.some.isEmpty { scanAll(policy, only: due.some) }
        meter(policy, at: now)
        notices.post(policy: policy, clock: feed.clock(), now: feed.now())
        report()
    }

    // MARK: Browsers

    private func refreshBrowsers(_ policy: EffectivePolicy) {
        let listed = policy.configuration.notBrowsers
        if listed != notBrowsers { notBrowsers = listed }
        var running = Set<Int32>()
        for p in scanner.scan(notBrowsers: notBrowsers) {
            running.insert(p.pid)
            if let known = browsers[p.pid], known.process.started == p.started { continue }
            browsers[p.pid] = Tracked(process: p, session: BrowserSession(process: p))
            say("browser \(p.name) (pid \(p.pid), \(p.engine?.rawValue ?? "engine unknown")) seen"
                + (p.missingSettings.map { ": \($0)" } ?? ""))
        }
        browsers = browsers.filter { running.contains($0.key) }
        feed.setBrowsers(Set(browsers.values.map(\.process.executable)))
    }

    private func scanAll(_ policy: EffectivePolicy, only: Set<Int32>? = nil) {
        guard policy.hasWebRules else { return }
        for (pid, b) in browsers where !b.scanning && !b.tracker.state.isUnavailable && only.map({ $0.contains(pid) }) ?? true {
            browsers[pid]?.scanning = true
            browsers[pid]?.lastRead = Date()
            b.session.scan(policy: policy, compositor: compositor, now: { [feed] in feed.now() }) { result in
                MainActor.assumeIsolated { self.finished(pid: pid, started: b.process.started, result) }
            }
        }
    }

    private func finished(pid: Int32, started: UInt64, _ result: BrowserScan) {
        guard var b = browsers[pid], b.process.started == started else { return }
        b.scanning = false
        b.answered = result.outcome == .answered
        // No outcome: the connection to the browser's bus went (`BrowserSession.scanNow`). Read again at the next
        // tick, which connects anew; when that goes too, at the next event or safety poll.
        b.gone = result.outcome == nil ? b.gone + 1 : 0
        if let outcome = result.outcome {
            if outcome == .unreadable, let missing = b.process.missingSettings {
                // Started without the settings AT-SPI needs: no later read will show more.
                b.tracker = TierTracker(tier: .accessibility, state: .unavailable("\(missing) (\(result.detail ?? "unreadable"))"))
            } else {
                b.tracker.record(outcome)
            }
            if outcome == .answered || b.tracker.state.isUnavailable { b.settled = true }
        }
        if b.tracker.state != b.logged {
            b.logged = b.tracker.state
            say("\(b.process.name) (pid \(pid)): \(Self.reading(b.tracker.state))" + (result.detail.map { " (\($0))" } ?? ""))
        }
        recordFront(&b, result)
        for note in result.notes {
            switch note.action {
            case .moved, .notYet: continue
            case let .closedTab(window):
                say("closed a tab of \(b.process.name) (pid \(pid), window \(window)): \(note.url) by rule \(note.rule) of \"\(note.block)\", "
                    + "\(Self.ms(note.took)) after the read began (read \(Self.ms(result.readTime)))")
                notices.close(CloseNotice.tab(browser: b.process.name, page: note.url, block: note.block), now: feed.now())
            case let .closeBrowser(why):
                say("closing \(b.process.name) (pid \(pid)): \(note.url) by rule \(note.rule) of \"\(note.block)\" didn't go (\(why))")
                notices.close(CloseNotice.browserClosed(browser: b.process.name, page: note.url, block: note.block), now: feed.now())
            }
        }
        for stop in result.stops { feed.noteStop(stop) }
        browsers[pid] = b
        if result.closeBrowser != nil { terminator.close(pid: pid) }
        if result.again {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                MainActor.assumeIsolated {
                    guard let policy = self.feed.policy(at: self.feed.now()) else { return }
                    self.scanAll(policy, only: [pid])
                }
            }
        }
        markEnforcedOnce()
    }

    /// The front tab for the meter: the page of the window that has focus, when it is this browser's.
    private func recordFront(_ b: inout Tracked, _ result: BrowserScan) {
        guard result.outcome != nil, let active, active.pid == b.process.pid else { return }
        let matching = result.windows.filter { $0.title == active.title }
        let window = matching.count == 1 ? matching[0] : (result.windows.count == 1 ? result.windows[0] : nil)
        guard let window, window.readable, window.pages.count <= 1 else { return }
        b.front.record(read: true, url: window.pages.first?.url, at: feed.now())
    }

    /// Closes browsers no read can see into while a block needs to see paths or exceptions.
    private func closeUnreadable(_ policy: EffectivePolicy) {
        let processes = browsers.values.map { b in
            RunningProcess(pid: b.process.pid, name: b.process.name,
                           identity: AppIdentity(bundleID: nil, path: b.process.executable, executablePath: b.process.executable),
                           browser: b.tracker.state)
        }
        for order in ClosePlanner.orders(for: processes, policy: policy) {
            guard case let .unreadableBrowser(why) = order.reason, terminator.close(pid: order.pid) else { continue }
            say("closing browser \(order.name) (pid \(order.pid)): can't read its pages (\(why)) while a block with paths or exceptions is active")
            if let block = policy.urlVisibilityBlock {
                notices.close(CloseNotice.unreadable(browser: order.name, block: block.name, missing: browsers[order.pid]?.process.missingSettings,
                                                   engine: browsers[order.pid]?.process.engine), now: feed.now())
            }
            if let b = browsers[order.pid],
               let stop = order.stop(identity: AppIdentity(bundleID: nil, path: b.process.executable, executablePath: b.process.executable),
                                     policy: policy, at: feed.now()) {
                feed.noteStop(stop)
            }
        }
    }

    /// Tells the feed once every browser was read (or falls to closing): reports count as liveness from then on.
    private func markEnforcedOnce() {
        guard !enforced, browsers.values.allSatisfy(\.settled) else { return }
        enforced = true
        say("enforced once (\(browsers.count) browsers read): reports count as liveness from now on")
        feed.markEnforced()
    }

    // MARK: Tray icon

    private func trayState(at now: Date) -> TrayState { trayState(policy: feed.policy(at: now)) }

    /// What the tray shows, from the policy the agent enforces and what its feed knows of the daemon.
    private func trayState(policy: EffectivePolicy?) -> TrayState {
        let health = feed.health()
        return TrayState(policy: policy, reachable: health.reachable, status: health.status)
    }

    /// Starts the window (or raises it: it is a single instance) for the tray, at most once in 2 seconds.
    private func openWindow(token: String?) {
        let wall = Date()
        if let lastOpen, abs(wall.timeIntervalSince(lastOpen)) < 2 { return }
        lastOpen = wall
        let environment = ProcessInfo.processInfo.environment
        let runtime = environment["XDG_RUNTIME_DIR"] ?? "/run/user/\(getuid())"
        let wayland = WaylandSocket.path(runtime: runtime, hyprlandFolder: compositor?.folder(), environment: environment) {
            try? String(contentsOfFile: $0, encoding: .utf8)
        }
        let own = (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")) ?? CommandLine.arguments[0]
        guard let command = WindowCommand.make(agentExecutable: own, devDirectory: devDirectory?.path, environment: environment,
                                               wayland: wayland, token: token, isExecutable: { access($0, X_OK) == 0 })
        else {
            say("tray: can't open the window: no corn-control next to the agent or on PATH")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.environment = command.environment
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            say("tray: opening the window (\(command.executable))")
        } catch {
            say("tray: can't open the window: \(error)")
        }
    }

    // MARK: Metering and reports

    /// Starts watching the compositor's input idle (`IdleWatch`, the socket of the Hyprland instance in use) and the
    /// logind session (`LoginWatch`).
    private func watchPresence() {
        let environment = ProcessInfo.processInfo.environment
        let runtime = environment["XDG_RUNTIME_DIR"] ?? "/run/user/\(getuid())"
        let compositor = compositor
        IdleWatch(locate: {
            WaylandSocket.path(runtime: runtime, hyprlandFolder: compositor?.folder(), environment: environment) {
                try? String(contentsOfFile: $0, encoding: .utf8)
            }
        }).start { reading in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch reading {
                    case let .input(input, ignoresInhibitors):
                        self.presence.input = input
                        self.presence.ignoresInhibitors = ignoresInhibitors
                        self.presence.unknownWhy = nil
                    case let .unknown(why):
                        self.presence.input = nil
                        self.presence.unknownWhy = why
                    }
                    self.presenceChanged()
                }
            }
        }
        LoginWatch().start { state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.presence.login = state
                    self.presenceChanged()
                }
            }
        }
        presenceChanged()
    }

    private func presenceChanged() {
        let summary = presence.summary
        feed.setPresence(summary)
        guard summary != loggedPresence else { return }
        loggedPresence = summary
        say("user: \(summary)")
    }

    /// Counts allowances for the focused window's program or page while the user is there (`Presence`): not after
    /// `Metering.idleLimit` without input, nor while the screen is locked or the system sleeps. When idle can't be
    /// known, the user counts as active, which counts more, never less.
    private func meter(_ policy: EffectivePolicy, at now: Date) {
        if !enforced, browsers.isEmpty { markEnforcedOnce() }
        let elapsed = lastMeter.map { now.timeIntervalSince($0) } ?? 0
        lastMeter = now
        var app: AppIdentity?
        var url: String?
        var unreadable = false
        if let active, let exe = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(active.pid)/exe") {
            app = AppIdentity(bundleID: nil, path: exe, executablePath: exe)
            if let b = browsers[active.pid] {
                switch b.front.reading(at: now, tier: b.tracker.state.isUnavailable ? .close : .accessibility) {
                case let .present(u): url = u
                case .absent: break
                case .unreadable: unreadable = true
                }
            }
        }
        let counted = feed.meter(elapsed: elapsed, idle: presence.idle, app: app, url: url, tabUnreadable: unreadable, policy: policy)
        guard counted != counting else { return }
        counting = counted
        let names = policy.active.filter { counted.contains($0.block.id) }.map(\.block.name)
        say(names.isEmpty ? "counting no allowance" : "counting allowance of \(names.joined(separator: ", "))")
    }

    private func report() {
        feed.setSeen(browsers.values.sorted { $0.process.pid < $1.process.pid }.map { b in
            // A browser not read yet (no block with web rules) that lacks the settings says so already.
            if case .pending = b.tracker.state, let missing = b.process.missingSettings {
                return AgentBrowser(name: b.process.name, pid: b.process.pid, reading: "unreadable: \(missing)", unreadable: true)
            }
            return AgentBrowser(name: b.process.name, pid: b.process.pid, reading: Self.reading(b.tracker.state),
                                unreadable: b.tracker.state.isUnavailable)
        })
    }

    static func reading(_ state: TierState) -> String {
        switch state {
        case .pending: "waiting for the first read"
        case .working: "reading its pages through AT-SPI"
        case let .unavailable(why): "unreadable: \(why)"
        }
    }

    static func ms(_ t: TimeInterval) -> String { "\(Int((t * 1000).rounded())) ms" }
}

/// `ProcessControl` over signals, for the browsers the agent closes. A pid is signalled only while it still runs
/// the process it was asked to close (same start time).
@MainActor
struct SignalControl: ProcessControl {
    private static var started: [Int32: UInt64] = [:]

    func terminate(pid: Int32) {
        Self.started[pid] = ProcessStart.ticks(pid)
        kill(pid, SIGTERM)
    }

    func forceTerminate(pid: Int32) {
        guard isRunning(pid: pid) else { return }
        kill(pid, SIGKILL)
        Self.started[pid] = nil
    }

    func isRunning(pid: Int32) -> Bool {
        guard let then = Self.started[pid], let now = ProcessStart.ticks(pid) else { return false }
        return then == now
    }
}

enum OwnExecutable {
    /// The agent's executable was replaced or removed since it started (an update).
    static func replaced() -> Bool {
        ((try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")) ?? "").hasSuffix(" (deleted)")
    }
}
