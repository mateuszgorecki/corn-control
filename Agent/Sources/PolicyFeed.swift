import CornCore
import CornXPC
import Foundation

/// Fetches the daemon's state every few seconds and answers the effective policy at any moment.
/// The last state is kept while the daemon is unreachable, so time-based changes still apply.
/// Also holds the usage meter and reports what it counted to the daemon every `reportInterval` seconds
/// (an empty report is the agent's heartbeat). Use not yet acknowledged by the daemon counts in `policy(at:)`.
final class PolicyFeed: @unchecked Sendable {
    private let client: DaemonClient
    private let queue = DispatchQueue(label: "pl.mateusz.corncontrol.agent.policy")
    private let lock = NSLock()
    private var state: DaemonState?
    private var meter = UsageMeter()
    /// Seconds taken from the meter for the report being sent.
    private var inFlight: [UUID: TimeInterval] = [:]
    private var reachable: Bool?
    private var reportsFailing = false
    private var timers: [DispatchSourceTimer] = []

    init(endpoint: DaemonEndpoint, interval: TimeInterval = 2, reportInterval: TimeInterval = 5) {
        client = DaemonClient(endpoint: endpoint, timeout: 5)
        let fetch = DispatchSource.makeTimerSource(queue: queue)
        fetch.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(200))
        fetch.setEventHandler { [weak self] in self?.fetch() }
        let report = DispatchSource.makeTimerSource(queue: queue)
        report.schedule(deadline: .now() + reportInterval, repeating: reportInterval, leeway: .milliseconds(500))
        report.setEventHandler { [weak self] in self?.report() }
        timers = [fetch, report]
    }

    func start() { timers.forEach { $0.resume() } }

    /// The policy at `date` from the last known daemon state plus unreported use; `nil` before the first answer.
    func policy(at date: Date) -> EffectivePolicy? {
        let (state, unreported) = lock.withLock { () -> (DaemonState?, [UUID: TimeInterval]) in
            var all = meter.pending
            for (id, s) in inFlight { all[id, default: 0] += s }
            return (state, all)
        }
        guard let state else { return nil }
        let clock = WeekClock.system()
        let usage = state.usage.adding(unreported, configuration: state.configuration, at: date, clock: clock)
        return EffectivePolicy(configuration: state.configuration, at: date, usage: usage, clock: clock)
    }

    /// Counts one meter tick (see `UsageMeter.tick`); returns the blocks counted.
    func meter(elapsed: TimeInterval, idle: TimeInterval, app: AppIdentity?, url: String?, tabUnreadable: Bool,
               policy: EffectivePolicy) -> Set<UUID> {
        lock.withLock { meter.tick(elapsed: elapsed, idle: idle, app: app, url: url, tabUnreadable: tabUnreadable, policy: policy) }
    }

    private func fetch() {
        do {
            guard case let .snapshot(s) = try client.send(.snapshot) else { throw UnexpectedReply() }
            update(s)
            if reachable != true { AgentLog.say("connected to \(client.endpoint.serviceName)") }
            reachable = true
        } catch {
            if reachable != false { AgentLog.say("daemon unreachable, keeping the last policy: \(error)") }
            reachable = false
        }
    }

    /// Sends the counted use; on failure it goes back to the meter for the next report.
    private func report() {
        let seconds = lock.withLock { () -> [UUID: TimeInterval] in
            inFlight = meter.take()
            return inFlight
        }
        do {
            guard case let .snapshot(s) = try client.send(.reportUsage(UsageReport(seconds: seconds, at: Date()))) else {
                throw UnexpectedReply()
            }
            // One lock section: no tick may see the seconds gone from `inFlight` but not yet in the ledger.
            update(s) { inFlight = [:] }
            if reportsFailing { AgentLog.say("usage reports reach the daemon again") }
            reportsFailing = false
        } catch {
            lock.withLock {
                meter.restore(inFlight)
                inFlight = [:]
            }
            if !reportsFailing { AgentLog.say("usage report failed, keeping the use for the next one: \(error)") }
            reportsFailing = true
        }
    }

    /// Takes the daemon's state; `alongside` runs in the same lock section.
    private func update(_ s: DaemonState, alongside: () -> Void = {}) {
        let changed = lock.withLock { () -> Bool in
            alongside()
            defer { state = s }
            return state?.configuration != s.configuration || state?.locks != s.locks
        }
        if changed { AgentLog.say("policy source updated: \(s.configuration.blocks.count) blocks") }
    }

    struct UnexpectedReply: Error, CustomStringConvertible {
        var description: String { "unexpected reply to a snapshot request" }
    }
}
