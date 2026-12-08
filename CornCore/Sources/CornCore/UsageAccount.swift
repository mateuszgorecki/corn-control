import Foundation

/// The agent's view of allowance use: the daemon's last state, the seconds counted since the last
/// report (`meter`), and the seconds of the report on its way (`inFlight`). Every second counted is in
/// exactly one of the meter, `inFlight` or the daemon's ledger, and a move between them happens in one
/// mutation, so the policy never shows allowance coming back while use changes hands.
public struct UsageAccount: Sendable {
    public private(set) var state: DaemonState?
    public private(set) var meter = UsageMeter()
    /// Seconds taken from the meter for the report being sent.
    public private(set) var inFlight: [AllowancePeriod: TimeInterval] = [:]

    public init() {}

    /// The policy at `date` from the last known daemon state plus unreported use; `nil` before the first answer.
    /// The daemon's reboot holds go onto `clock`.
    public func policy(at date: Date, clock: WeekClock) -> EffectivePolicy? {
        guard let state else { return nil }
        let usage = state.usage.adding(meter.pending).adding(inFlight)
        return EffectivePolicy(configuration: state.configuration, at: date, usage: usage, clock: self.clock(clock))
    }

    /// `clock` with the daemon's reboot holds from the last state.
    public func clock(_ clock: WeekClock) -> WeekClock {
        var clock = clock
        clock.holds = state?.holds ?? []
        return clock
    }

    /// Counts one meter tick (see `UsageMeter.tick`); returns the blocks counted.
    public mutating func tick(elapsed: TimeInterval, idle: TimeInterval, app: AppIdentity?, url: String?, tabUnreadable: Bool,
                              policy: EffectivePolicy) -> Set<UUID> {
        meter.tick(elapsed: elapsed, idle: idle, app: app, url: url, tabUnreadable: tabUnreadable, policy: policy)
    }

    /// Whether some counted use hasn't been recorded by the daemon yet (in the meter or on its way).
    public var hasUnreported: Bool {
        meter.pending.contains { $0.value > 0 } || inFlight.contains { $0.value > 0 }
    }

    /// Moves the meter's seconds into `inFlight` and returns them for a report.
    public mutating func takeReport() -> [AllowancePeriod: TimeInterval] {
        inFlight = meter.take()
        return inFlight
    }

    /// The daemon answered the report with `state`, whose ledger now holds the in-flight seconds.
    /// Returns whether the configuration or locks changed.
    @discardableResult
    public mutating func acknowledge(_ state: DaemonState) -> Bool {
        inFlight = [:]
        return update(state)
    }

    /// The report didn't reach the daemon: its seconds go back to the meter for the next one.
    public mutating func reportFailed() {
        meter.restore(inFlight)
        inFlight = [:]
    }

    /// Takes a state the daemon sent (a fetch). Returns whether the configuration or locks changed.
    @discardableResult
    public mutating func update(_ s: DaemonState) -> Bool {
        defer { state = s }
        return state?.configuration != s.configuration || state?.locks != s.locks
    }
}
