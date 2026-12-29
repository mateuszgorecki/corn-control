import Foundation

/// Seconds of use the agent counted per allowance period since its previous report. Each second is keyed
/// by the period it was used in, so use reported just after a period boundary is charged to the old period.
public struct UsageReport: Codable, Hashable, Sendable {
    public var seconds: [AllowancePeriod: TimeInterval]
    /// The agent's clock when it made the report.
    public var at: Date
    /// Bundle IDs of the apps the agent counts as browsers, for the daemon's backstop while the agent is
    /// silent; `nil` from an agent that doesn't say.
    public var browsers: [String]?
    /// The stops the agent performed since its previous report, for the statistics; `nil` from an agent that
    /// doesn't say (and ignored by a daemon that keeps none).
    public var stops: [StopEvent]?
    /// The browsers the agent closed because it couldn't read them, apart from `stops` so a daemon that
    /// doesn't know them still reads the report; `nil` when there were none.
    public var browserCloses: [StopEvent]?
    /// The agent's version; `nil` from an agent that doesn't say.
    public var agent: ComponentVersion?
    /// Sent while the agent terminates (SIGTERM): its use is recorded, but a dying agent enforces nothing, so
    /// the report doesn't count as liveness. `nil` from an agent that doesn't say (counts, as before).
    public var final: Bool?
    /// Whether the agent has finished at least one full enforcement tick. `false` until then: such a report
    /// is not liveness and its browser list (not gathered yet) is ignored. `nil` from an agent that doesn't say.
    public var enforcing: Bool?
    /// The browsers the agent reads and how (the Linux agent, for `cornctl status`); `nil` from an agent that
    /// doesn't say.
    public var seen: [AgentBrowser]?
    /// Whether the user is there and where the agent's idle time comes from (the Linux agent, for `cornctl status`);
    /// `nil` from an agent that doesn't say.
    public var presence: String?

    public init(seconds: [AllowancePeriod: TimeInterval], at: Date, browsers: [String]? = nil, stops: [StopEvent]? = nil,
                agent: ComponentVersion? = nil, final: Bool? = nil, enforcing: Bool? = nil) {
        self.seconds = seconds
        self.at = at
        self.browsers = browsers
        // Closed browsers go in a list of their own; an empty list is left out.
        self.stops = stops.map { $0.filter(\.isAttempt) }.flatMap { $0.isEmpty ? nil : $0 }
        browserCloses = stops.map { $0.filter { !$0.isAttempt } }.flatMap { $0.isEmpty ? nil : $0 }
        self.agent = agent
        self.final = final
        self.enforcing = enforcing
    }

    enum CodingKeys: String, CodingKey { case seconds, at, browsers, stops, browserCloses, agent, final, enforcing, seen, presence }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seconds = try c.decode([AllowancePeriod: TimeInterval].self, forKey: .seconds)
        at = try c.decode(Date.self, forKey: .at)
        browsers = try c.decodeIfPresent([String].self, forKey: .browsers)
        stops = try c.decodeStops(forKey: .stops)?.filter(\.isAttempt)
        browserCloses = try c.decodeStops(forKey: .browserCloses)?.filter { !$0.isAttempt }
        agent = try c.decodeIfPresent(ComponentVersion.self, forKey: .agent)
        final = try c.decodeIfPresent(Bool.self, forKey: .final)
        enforcing = try c.decodeIfPresent(Bool.self, forKey: .enforcing)
        seen = try c.decodeIfPresent([AgentBrowser].self, forKey: .seen)
        presence = try c.decodeIfPresent(String.self, forKey: .presence)
    }

    /// Every stop and closed browser the report brings.
    public var allStops: [StopEvent] { (stops ?? []) + (browserCloses ?? []) }

    /// Whether the report shows an agent that runs and enforces, so the backstop stays off: neither a final
    /// report nor one sent before the agent's first full tick.
    public var showsLiveness: Bool { final != true && enforcing != false }
}

/// One browser the agent sees, and whether it can read its tabs.
public struct AgentBrowser: Codable, Hashable, Sendable {
    /// The executable's file name.
    public var name: String
    public var pid: Int32
    /// How its tabs are read (`reading through AT-SPI`, `waiting for the first read`), or why they can't be.
    public var reading: String
    /// No way to read its tabs: it is closed while a block needs to see paths or exceptions.
    public var unreadable: Bool

    public init(name: String, pid: Int32, reading: String, unreadable: Bool) {
        self.name = name
        self.pid = pid
        self.reading = reading
        self.unreadable = unreadable
    }

    /// Its line in `cornctl status`.
    public var line: String { "  \(name) (pid \(pid)): \(reading)" }
}

/// Limits the daemon puts on usage reports.
public enum Metering {
    /// Without a report for this long, every allowance counts as used up (fail closed).
    public static let silenceLimit: TimeInterval = 60
    /// A report made later than this past the daemon's clock is ignored. Also the slack before the previous
    /// report within which a period may have ended and still take time (the agent takes its seconds a moment
    /// before the daemon records them).
    public static let futureTolerance: TimeInterval = 2
    /// Ledger entries older than this are dropped (a week period plus a DST hour, with room to spare).
    public static let retention: TimeInterval = 8 * 24 * 3600
    /// A tick of the agent's meter counts at most this much, so sleep and stalls don't count.
    public static let maxTick: TimeInterval = 2
    /// The user counts as active while the last input event is more recent than this.
    public static let idleLimit: TimeInterval = 180
}

extension UsageLedger {
    /// Adds a report to the periods it names, after the daemon's checks: a report from the future is ignored,
    /// negative or non-finite entries are ignored, a period counts only if it is an allowance period its block
    /// was in at some moment since `since` (the previous report), no block gets more than the wall-clock time
    /// since then in total, and no period goes past its allowance. Returns whether the ledger changed.
    public mutating func record(_ report: UsageReport, since: Date, at now: Date, configuration: Configuration,
                                clock: WeekClock) -> Bool {
        let cap = now.timeIntervalSince(since)
        guard report.at <= now.addingTimeInterval(Metering.futureTolerance), cap > 0 else { return false }
        let blocks = [UUID: Block](configuration.blocks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var left: [UUID: TimeInterval] = [:]
        var changed = false
        let entries = report.seconds.sorted { ($0.key.start, $0.key.reset.rawValue) < ($1.key.start, $1.key.reset.rawValue) }
        for (period, seconds) in entries {
            guard seconds.isFinite, seconds > 0, let block = blocks[period.blockID],
                  let minutes = block.allowanceMinutes(of: period, from: since.addingTimeInterval(-Metering.futureTolerance),
                                                       to: now, clock: clock)
            else { continue }
            let add = Swift.min(seconds, left[block.id] ?? cap, TimeInterval(minutes * 60) - self[period, default: 0])
            guard add > 0 else { continue }
            self[period, default: 0] += add
            left[block.id] = (left[block.id] ?? cap) - add
            changed = true
        }
        return changed
    }

    /// The ledger with `pending` seconds (not yet reported) added to the periods they were counted in.
    public func adding(_ pending: [AllowancePeriod: TimeInterval]) -> UsageLedger {
        merging(pending.filter { $0.value > 0 }, uniquingKeysWith: +)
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

extension Block {
    /// The allowance minutes of `period` if this block was in it at some moment between `start` and `now`
    /// (both ends included): the largest the period had at those moments, so a lower limit before a boundary
    /// inside a shared day or week period doesn't cut use counted under the higher one after it. Schedules
    /// change only on whole minutes, so the moments checked are the ends and the minute boundaries between
    /// them (at most a dozen).
    func allowanceMinutes(of period: AllowancePeriod, from start: Date, to now: Date, clock: WeekClock) -> Int? {
        let first = Swift.max(period.start, start)
        guard period.blockID == id, first <= now else { return nil }
        var moments = [first, now]
        var minute = (first.timeIntervalSinceReferenceDate / 60).rounded(.up) * 60
        while minute < now.timeIntervalSinceReferenceDate, moments.count < 12 {
            moments.append(Date(timeIntervalSinceReferenceDate: minute))
            minute += 60
        }
        return moments.compactMap { moment in
            allowancePeriods(at: moment, clock: clock).first { $0.period == period }?.minutes
        }.max()
    }
}

/// Counts use in the agent: one tick per second adds the elapsed time to every block counting an allowance
/// whose rules catch the frontmost app or the active tab of the frontmost browser, while the user is active.
/// The time goes to the allowance period in force at the tick, so a later report charges the right one.
public struct UsageMeter: Sendable {
    /// Seconds counted per allowance period since the last `take()`.
    public private(set) var pending: [AllowancePeriod: TimeInterval] = [:]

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
        var hit: [ActiveBlock] = app.map(policy.blocks(catching:)) ?? []
        if tabUnreadable {
            hit += policy.active.filter { $0.block.web.contains(where: \.isWebRule) }
        } else {
            hit += url.map(policy.blocks(catching:)) ?? []
        }
        var counted: Set<UUID> = []
        for a in hit {
            guard case let .metering(period, _) = a.state, counted.insert(a.block.id).inserted else { continue }
            pending[period, default: 0] += seconds
        }
        return counted
    }

    /// Hands the pending seconds over for a report.
    public mutating func take() -> [AllowancePeriod: TimeInterval] {
        defer { pending = [:] }
        return pending
    }

    /// Puts back seconds whose report didn't reach the daemon.
    public mutating func restore(_ seconds: [AllowancePeriod: TimeInterval]) {
        for (period, s) in seconds { pending[period, default: 0] += s }
    }
}
