import Foundation

/// Seconds of use the agent counted per block since its previous report.
public struct UsageReport: Codable, Hashable, Sendable {
    public var seconds: [UUID: TimeInterval]
    /// The agent's clock when it made the report.
    public var at: Date

    public init(seconds: [UUID: TimeInterval], at: Date) {
        self.seconds = seconds
        self.at = at
    }
}

/// Limits the daemon puts on usage reports.
public enum Metering {
    /// Without a report for this long, every allowance counts as used up (fail closed).
    public static let silenceLimit: TimeInterval = 60
    /// A report made later than this past the daemon's clock is ignored.
    public static let futureTolerance: TimeInterval = 2
    /// Ledger entries older than this are dropped (a week period plus a DST hour, with room to spare).
    public static let retention: TimeInterval = 8 * 24 * 3600
    /// A tick of the agent's meter counts at most this much, so sleep and stalls don't count.
    public static let maxTick: TimeInterval = 2
    /// The user counts as active while the last input event is more recent than this.
    public static let idleLimit: TimeInterval = 180
}

extension UsageLedger {
    /// The seconds a report adds to each block's current period, after the daemon's checks: a report from the
    /// future is ignored, negative or non-finite entries are ignored, and no block gets more than `cap`
    /// (the wall-clock time since the last report). Only blocks counting an allowance at `now` take time,
    /// and no period goes past its allowance.
    public mutating func record(_ report: UsageReport, cap: TimeInterval, policy: EffectivePolicy) -> Bool {
        guard report.at <= policy.at.addingTimeInterval(Metering.futureTolerance), cap > 0 else { return false }
        var changed = false
        for a in policy.active {
            guard case let .metering(period, remaining) = a.state,
                  let seconds = report.seconds[a.block.id], seconds.isFinite, seconds > 0
            else { continue }
            self[period, default: 0] += Swift.min(seconds, cap, remaining)
            changed = true
        }
        return changed
    }

    /// The ledger with `pending` seconds (not yet reported) added to each block's current period at `date`.
    public func adding(_ pending: [UUID: TimeInterval], configuration: Configuration, at date: Date, clock: WeekClock) -> UsageLedger {
        var out = self
        for block in configuration.blocks {
            guard let seconds = pending[block.id], seconds > 0, let (period, _) = block.allowancePeriod(at: date, clock: clock) else { continue }
            out[period, default: 0] += seconds
        }
        return out
    }

    /// Drops periods that started more than `Metering.retention` ago. Entries of a deleted block stay until
    /// then, so a block deleted and imported again keeps what it used.
    public mutating func prune(at now: Date) -> Bool {
        let stale = keys.filter { now.timeIntervalSince($0.start) > Metering.retention }
        for key in stale { removeValue(forKey: key) }
        return !stale.isEmpty
    }

    /// Keeps consumption across an edit. The rule: a period running at `now` that, after the edit, counts a
    /// minute of the week it didn't count before (a split segment, another reset kind, a mode change, a
    /// segment moved onto a key another segment already uses) starts with the most used in any period of
    /// the block that ran before the edit. Minutes that keep their period keep its use as it is. So an edit
    /// never hands out fresh allowance for the period in progress.
    public mutating func carryOver(from old: Configuration, to new: Configuration, at now: Date, clock: WeekClock) {
        let oldBlocks = [UUID: Block](old.blocks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for block in new.blocks {
            guard let before = oldBlocks[block.id] else { continue }
            let oldRunning = Set(before.runningPeriods(at: now, clock: clock))
            let newRunning = Set(block.runningPeriods(at: now, clock: clock))
            var oldActive = Set<AllowancePeriod>(), newActive = Set<AllowancePeriod>()
            if let (p, _) = before.allowancePeriod(at: now, clock: clock) { oldActive.insert(p) }
            if let (p, _) = block.allowancePeriod(at: now, clock: clock) { newActive.insert(p) }
            let sources = oldRunning.union(oldActive)
            var targets = newRunning.subtracting(oldRunning).union(newActive.subtracting(oldActive))
            targets.formUnion(block.periodsGainingMinutes(from: before, running: newRunning.union(newActive), at: now, clock: clock))
            let used = sources.map { self[$0] ?? 0 }.max() ?? 0
            guard used > 0 else { continue }
            for period in targets where (self[period] ?? 0) < used { self[period] = used }
        }
    }
}

/// The period a minute of the week counts towards, without dates: the reset kind and the minute of the
/// week its period starts (the segment's start, the day's midnight, or Monday 00:00).
struct PeriodLabel: Hashable {
    var reset: AllowanceReset
    var start: Int
}

extension Block {
    /// The period label of every minute of the week (`nil` without an allowance); `nil` when a segment lies
    /// outside the week.
    func periodLabels() -> [PeriodLabel?]? {
        guard let rules = ChangeClassifier.minuteRules(self) else { return nil }
        return rules.enumerated().map { m, r in
            guard let r, case let .allowance(_, reset) = r.rule else { return nil }
            return PeriodLabel(reset: reset, start: ((m - r.periodAge) % minutesPerWeek + minutesPerWeek) % minutesPerWeek)
        }
    }

    /// Of the periods in `running` (this block's at `now`), those counting a minute after the edit from
    /// `old` that they didn't count before. All of them when either schedule can't be laid on the week.
    func periodsGainingMinutes(from old: Block, running: Set<AllowancePeriod>, at now: Date, clock: WeekClock) -> Set<AllowancePeriod> {
        guard let before = old.periodLabels(), let after = periodLabels() else { return running }
        var gained = Set<PeriodLabel>()
        for m in 0..<minutesPerWeek { if let l = after[m], l != before[m] { gained.insert(l) } }
        let nowMinute = clock.minuteOfWeek(now)
        return running.filter { p in
            switch p.reset {
            case .week: gained.contains { $0.reset == .week }
            case .day: gained.contains(PeriodLabel(reset: .day, start: nowMinute - nowMinute % minutesPerDay))
            // A segment period runs only while its segment is active, so it is the one labelling this minute.
            case .segment: after[nowMinute].map(gained.contains) ?? true
            }
        }
    }
}

extension Block {
    /// The reset kinds this block's allowances use.
    var allowanceResets: Set<AllowanceReset> {
        let rules = mode == .continuous ? [continuousBreak] : segments.map(\.breakRule)
        return Set(rules.compactMap { if case let .allowance(_, reset) = $0 { reset } else { nil } })
    }

    /// The periods of this block that contain `now`: the day and week ones for every day or week allowance,
    /// and the active segment's one.
    func runningPeriods(at now: Date, clock: WeekClock) -> [AllowancePeriod] {
        var out: [AllowancePeriod] = []
        for reset in allowanceResets {
            switch reset {
            case .day: out.append(AllowancePeriod(blockID: id, reset: .day, start: clock.startOfDay(now)))
            case .week: out.append(AllowancePeriod(blockID: id, reset: .week, start: clock.startOfWeek(now)))
            case .segment: break
            }
        }
        if let (p, _) = allowancePeriod(at: now, clock: clock), p.reset == .segment { out.append(p) }
        return out
    }
}

/// Counts use in the agent: one tick per second adds the elapsed time to every block counting an allowance
/// whose rules catch the frontmost app or the active tab of the frontmost browser, while the user is active.
public struct UsageMeter: Sendable {
    /// Seconds counted per block since the last `take()`.
    public private(set) var pending: [UUID: TimeInterval] = [:]

    public init() {}

    /// Counts `elapsed` seconds (at most `Metering.maxTick`) for the blocks that catch what is in front.
    /// `tabUnreadable` means the frontmost app is a browser whose active tab couldn't be read: then every
    /// block counting an allowance with web rules is counted (fail closed), so denying the agent access to
    /// the browser never stops the allowance from running out. Returns the blocks that were counted.
    @discardableResult
    public mutating func tick(elapsed: TimeInterval, idle: TimeInterval, app: AppIdentity?, url: String?,
                              tabUnreadable: Bool = false, policy: EffectivePolicy) -> Set<UUID> {
        guard elapsed > 0, idle < Metering.idleLimit else { return [] }
        let seconds = min(elapsed, Metering.maxTick)
        var hit: Set<UUID> = []
        for a in app.map(policy.blocks(catching:)) ?? [] where !a.isBlocking { hit.insert(a.block.id) }
        if tabUnreadable {
            for a in policy.active where !a.isBlocking && a.block.web.contains(where: \.isWebRule) { hit.insert(a.block.id) }
        } else {
            for a in url.map(policy.blocks(catching:)) ?? [] where !a.isBlocking { hit.insert(a.block.id) }
        }
        for id in hit { pending[id, default: 0] += seconds }
        return hit
    }

    /// Hands the pending seconds over for a report.
    public mutating func take() -> [UUID: TimeInterval] {
        defer { pending = [:] }
        return pending
    }

    /// Puts back seconds whose report didn't reach the daemon.
    public mutating func restore(_ seconds: [UUID: TimeInterval]) {
        for (id, s) in seconds { pending[id, default: 0] += s }
    }
}
