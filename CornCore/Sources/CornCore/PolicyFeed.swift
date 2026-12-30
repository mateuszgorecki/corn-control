import Foundation

/// A way to send requests to the daemon and wait for its reply (the agent's is the XPC `DaemonClient`).
public protocol DaemonConnection: Sendable {
    /// The daemon's service name, for log lines.
    var serviceName: String { get }
    func send(_ request: DaemonRequest) throws -> DaemonReply
}

/// Fetches the daemon's state every few seconds and answers the effective policy at any moment.
/// The last state is kept while the daemon is unreachable, so time-based changes still apply.
/// Also holds the usage meter and reports what it counted to the daemon every `reportInterval` seconds
/// (an empty report is the agent's heartbeat). Use not yet acknowledged by the daemon counts in `policy(at:)`.
public final class PolicyFeed: @unchecked Sendable {
    private let client: any DaemonConnection
    private let log: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "pl.mateusz.corncontrol.agent.policy")
    private let lock = NSLock()
    /// The daemon's state, the meter and the report in flight; every access holds `lock`.
    private var account = UsageAccount()
    /// The daemon's trusted time, read from a status reply; every access holds `lock`. The agent decides
    /// with it, so setting the system clock doesn't change what the agent blocks or reports.
    private var anchor: TimeAnchor?
    /// Read the anchor again at the next use (a report was refused); the old one stays in use until then.
    private var anchorDoubted = false
    /// The last fetch reached the daemon (`nil` before the first); every access holds `lock`.
    private var reachable: Bool?
    /// The last status read (every 30 s, for the time anchor); every access holds `lock`.
    private var lastStatus: StatusReport?
    private var reportsFailing = false
    private var timers: [DispatchSourceTimer] = []
    /// Bundle IDs of the browsers the agent knows, sent with every report once listed; every access holds `lock`.
    private var browsers: [String]?
    /// The browsers the agent sees and how it reads them, sent with every report once set; every access holds `lock`.
    private var seen: [AgentBrowser]?
    private var presence: String?
    /// Whether the user is there, for the next reports (`UsageReport.presence`).
    public func setPresence(_ text: String) {
        lock.withLock { presence = text }
    }

    /// The agent has enforced once (`markEnforced`); every access holds `lock`.
    private var enforced = false
    /// The agent is terminating (a final flush was asked for): every report from then on is final, the periodic
    /// ones and any still queued included; every access holds `lock`.
    private var terminating = false

    /// `log` gets a line for each change worth logging (reachability, failing reports, a new policy).
    /// `version` is the agent's, sent with every report.
    public init(client: any DaemonConnection, log: @escaping @Sendable (String) -> Void, interval: TimeInterval = 2,
                reportInterval: TimeInterval = 5, version: ComponentVersion? = nil) {
        self.client = client
        self.version = version
        self.log = log
        self.interval = interval
        self.reportInterval = reportInterval
    }

    private let interval: TimeInterval
    private let reportInterval: TimeInterval
    private let version: ComponentVersion?

    /// Starts fetching the daemon's state and sending reports. Call once.
    public func start() {
        let fetch = DispatchSource.makeTimerSource(queue: queue)
        fetch.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(200))
        fetch.setEventHandler { [weak self] in self?.fetch() }
        let report = DispatchSource.makeTimerSource(queue: queue)
        report.schedule(deadline: .now() + reportInterval, repeating: reportInterval, leeway: .milliseconds(500))
        report.setEventHandler { [weak self] in self?.report() }
        timers = [fetch, report]
        timers.forEach { $0.resume() }
    }

    /// The daemon's trusted time now; the system clock until the daemon first answers.
    public func now() -> Date {
        let monotonic = Self.monotonic()
        return lock.withLock { anchor?.now(monotonic: monotonic) } ?? Date()
    }

    /// Seconds of a clock that keeps running through sleep and ignores the date.
    public static func monotonic() -> TimeInterval { Double(SleepInclusiveClock.nanoseconds(CLOCK_MONOTONIC_RAW)) / 1e9 }

    /// The policy at `date` from the last known daemon state plus unreported use, with the configuration it
    /// was worked out from (`EffectivePolicy.configuration`); `nil` before the first answer.
    public func policy(at date: Date) -> EffectivePolicy? {
        let clock = WeekClock.system()
        return lock.withLock { account.policy(at: date, clock: clock) }
    }

    /// The system's schedule clock with the daemon's reboot holds from the last known state.
    public func clock() -> WeekClock {
        let clock = WeekClock.system()
        return lock.withLock { account.clock(clock) }
    }

    /// The lock state per block from the last known daemon state (empty before the first answer).
    public func lockStates() -> [UUID: LockState] {
        lock.withLock { account.state?.locks ?? [:] }
    }

    /// The browsers to name in the next reports.
    public func setBrowsers(_ ids: Set<String>) {
        let sorted = ids.sorted()
        lock.withLock { browsers = sorted }
    }

    /// The browsers to describe in the next reports (`UsageReport.seen`).
    public func setSeen(_ browsers: [AgentBrowser]) {
        lock.withLock { seen = browsers }
    }

    /// The agent has enforced once (`FirstEnforcement`): its reports count as liveness from now on.
    public func markEnforced() {
        lock.withLock { enforced = true }
    }

    /// Counts one meter tick (see `UsageMeter.tick`); returns the blocks counted.
    public func meter(elapsed: TimeInterval, idle: TimeInterval, app: AppIdentity?, url: String?, tabUnreadable: Bool,
               policy: EffectivePolicy) -> Set<UUID> {
        lock.withLock { account.tick(elapsed: elapsed, idle: idle, app: app, url: url, tabUnreadable: tabUnreadable, policy: policy) }
    }

    /// Whether the last fetch reached the daemon (`nil` before the first one) and the last status read, for the
    /// tray icon; reading them asks the daemon nothing.
    public func health() -> (reachable: Bool?, status: StatusReport?) {
        lock.withLock { (reachable, lastStatus) }
    }

    /// Notes a stop the agent performed; it goes to the daemon with the next report.
    public func noteStop(_ stop: StopEvent) {
        lock.withLock { account.noteStop(stop) }
    }

    private func fetch() {
        do {
            // Before the first state, so the first policy already runs on the daemon's time.
            try refreshAnchor()
            guard case let .snapshot(s) = try client.send(.snapshot) else { throw UnexpectedReply() }
            logIfChanged(lock.withLock { account.update(s) }, s)
            if lock.withLock({ reachable }) != true { log("connected to \(client.serviceName)") }
            lock.withLock { reachable = true }
        } catch {
            if lock.withLock({ reachable }) != false { log("daemon unreachable, keeping the last policy: \(error)") }
            lock.withLock { reachable = false }
        }
    }

    /// Reads the daemon's time again when the anchor is missing or stale (30 s of monotonic time, so the
    /// first use after a wake always reads it).
    private func refreshAnchor() throws {
        let stale = lock.withLock { anchorDoubted || (anchor?.isStale(monotonic: Self.monotonic()) ?? true) }
        guard stale else { return }
        guard case let .status(report) = try client.send(.status) else { throw UnexpectedReply() }
        let next = TimeAnchor(time: report.at, monotonic: Self.monotonic())
        lock.withLock {
            lastStatus = report
            anchor = next
            anchorDoubted = false
        }
    }

    /// Sends the counted use now on the feed's queue, without blocking the caller, and calls `done` on the main
    /// queue with whether the daemon recorded it. The agent calls it before it exits for an update, and with
    /// `final` on SIGTERM: a final report records the use but doesn't count as liveness. `final` latches at once,
    /// in the caller, so no report sent after it (a periodic one, or one already queued) claims liveness.
    public func flush(final: Bool = false, _ done: @escaping @MainActor @Sendable (Bool) -> Void) {
        if final { lock.withLock { terminating = true } }
        queue.async { [self] in
            let recorded = report()
            DispatchQueue.main.async { MainActor.assumeIsolated { done(recorded) } }
        }
    }

    /// Whether some counted use hasn't been recorded by the daemon yet. The meter ticks on the main queue, so
    /// read on it with no tick in between, false means an exit now loses nothing.
    public func hasUnreported() -> Bool { lock.withLock { account.hasUnreported } }

    /// Sends the counted use; on failure, a refusal included, it goes back to the meter for the next report.
    /// The report is stamped with a fresh anchor, so one taken before a sleep can't make it look early or late.
    /// True when the daemon recorded it.
    @discardableResult
    private func report() -> Bool {
        do { try refreshAnchor() } catch {
            if !reportsFailing { log("can't read the daemon's time, keeping the use for the next report: \(error)") }
            reportsFailing = true
            return false
        }
        let (seconds, stops, browsers, enforced, final, seen, presence) = lock.withLock {
            (account.takeReport(), account.stopsInFlight, browsers, enforced, terminating, seen, presence)
        }
        do {
            var usage = UsageReport(seconds: seconds, at: now(), browsers: browsers, stops: stops.isEmpty ? nil : stops,
                                    agent: version, final: final ? true : nil, enforcing: enforced)
            usage.seen = seen
            usage.presence = presence
            let reply = try client.send(.reportUsage(usage))
            if case let .failed(why) = reply {
                // Not recorded: read the daemon's time again before the next try.
                lock.withLock { anchorDoubted = true }
                throw Refused(description: why)
            }
            guard case let .snapshot(s) = reply else { throw UnexpectedReply() }
            // One mutation under the lock: no tick sees the seconds gone from `inFlight` but not yet in the ledger.
            logIfChanged(lock.withLock { account.acknowledge(s) }, s)
            if reportsFailing { log("usage reports reach the daemon again") }
            reportsFailing = false
            return true
        } catch {
            lock.withLock { account.reportFailed() }
            if !reportsFailing { log("usage report failed, keeping the use for the next one: \(error)") }
            reportsFailing = true
            return false
        }
    }

    private func logIfChanged(_ changed: Bool, _ s: DaemonState) {
        if changed { log("policy source updated: \(s.configuration.blocks.count) blocks") }
    }

    struct Refused: Error, CustomStringConvertible {
        var description: String
    }

    struct UnexpectedReply: Error, CustomStringConvertible {
        var description: String { "unexpected reply from the daemon" }
    }
}
