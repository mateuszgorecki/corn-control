import Foundation

/// Calendar helpers. All schedule math goes through a `Calendar` so time zones and DST come from one place.
/// The clock also carries the daemon's reboot holds, so every schedule decision keeps what a reboot with
/// unconfirmed downtime would otherwise end.
public struct WeekClock: Sendable {
    public var calendar: Calendar
    /// Downtime no trusted source has confirmed yet (`TrustedClock.holds`); empty while time is confirmed.
    public var holds: [RebootHold] = []

    public init(calendar: Calendar = .current) {
        var c = calendar
        c.firstWeekday = 2  // Monday
        self.calendar = c
    }

    /// A clock in the system's current time zone, read afresh (the system zone is cached per process
    /// until reset). The daemon takes a new one on every tick, so a time zone change applies at once.
    public static func system() -> WeekClock {
        NSTimeZone.resetSystemTimeZone()
        var calendar = Calendar.current
        calendar.timeZone = TimeZone.current
        return WeekClock(calendar: calendar)
    }

    /// Minutes since Monday 00:00 local time, in `0..<minutesPerWeek`.
    public func minuteOfWeek(_ date: Date) -> Int {
        let c = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        let day = (c.weekday! + 5) % 7  // weekday: 1 = Sunday … 7 = Saturday → 0 = Monday … 6 = Sunday
        return day * minutesPerDay + c.hour! * 60 + c.minute!
    }

    /// Start of the local day containing `date`.
    public func startOfDay(_ date: Date) -> Date { calendar.startOfDay(for: date) }

    /// Monday 00:00 of the week containing `date`.
    public func startOfWeek(_ date: Date) -> Date {
        calendar.dateInterval(of: .weekOfYear, for: date)!.start
    }

    /// Wall-clock time `minuteOfWeek` into the week that starts at `weekStart` (DST-aware).
    public func atMinuteOfWeek(_ minuteOfWeek: Int, weekStart: Date) -> Date {
        let day = minuteOfWeek / minutesPerDay, rem = minuteOfWeek % minutesPerDay
        let dayStart = calendar.date(byAdding: .day, value: day, to: weekStart)!
        return calendar.date(bySettingHour: rem / 60, minute: rem % 60, second: 0, of: dayStart)
            ?? dayStart.addingTimeInterval(TimeInterval(rem * 60))
    }
}

/// Why a block is active right now.
public struct Activation: Hashable, Sendable {
    /// Index into `Block.segments`, `nil` for continuous blocks.
    public var segmentIndex: Int?
    public var breakRule: Break
    /// When the current segment occurrence started, `nil` for continuous blocks.
    public var segmentStart: Date?
}

/// Downtime of one reboot that no trusted source has confirmed yet. The clock may have been set forward
/// while the machine was off, so what was in force when it went down stays in force while time without
/// the downtime (`held(at:)`) is still inside it: a segment occurrence, an allowance period, a lock window
/// that forbade unlocking.
public struct RebootHold: Codable, Hashable, Sendable {
    /// Trusted time when the machine went down (the last reading saved before the reboot).
    public var since: Date
    /// The unconfirmed downtime counted since then (summed over later reboots).
    public var skipped: TimeInterval

    public init(since: Date, skipped: TimeInterval) {
        self.since = since
        self.skipped = skipped
    }

    /// A hold is dropped once its held time is this far past `since`: no segment, period or lock window
    /// that was in force then can still be (a week period plus a DST hour, with room to spare).
    public static let lifetime: TimeInterval = 8 * 24 * 3600

    /// Where time would be at `date` without the downtime; `nil` for a moment before the reboot.
    public func held(at date: Date) -> Date? {
        let held = date.addingTimeInterval(-skipped)
        return held >= since && held < date ? held : nil
    }
}

extension Block {
    /// Whether the block is in force at `date`, and under which segment. With reboot holds on `clock`, a
    /// hard block wins over an allowance, and a held allowance wins over a new one (see `activations`).
    public func activation(at date: Date, clock: WeekClock = WeekClock()) -> Activation? {
        let all = activations(at: date, clock: clock)
        return (all.first { $0.activation.breakRule == .none } ?? all.last)?.activation
    }

    /// Every way the block is in force at `date`: by the schedule at `date` first, then, for each reboot
    /// hold, the segment occurrence (and allowance period) in force at the hold's `since` while its held
    /// time is still inside it, with the moment it was worked out at.
    func activations(at date: Date, clock: WeekClock) -> [(activation: Activation, moment: Date)] {
        var out: [(activation: Activation, moment: Date)] = []
        if let a = scheduledActivation(at: date, clock: clock) { out.append((a, date)) }
        for hold in clock.holds {
            guard let held = hold.held(at: date), let then = scheduledActivation(at: hold.since, clock: clock),
                  let now = scheduledActivation(at: held, clock: clock), then == now
            else { continue }
            let period = periodStart(of: now, at: held, clock: clock)
            guard period == periodStart(of: then, at: hold.since, clock: clock),
                  !out.contains(where: { $0.activation == now && periodStart(of: now, at: $0.moment, clock: clock) == period })
            else { continue }
            out.append((now, held))
        }
        return out
    }

    /// Whether the schedule alone puts the block in force at `date`, and under which segment.
    func scheduledActivation(at date: Date, clock: WeekClock) -> Activation? {
        guard enabled else { return nil }
        switch mode {
        case .continuous:
            return Activation(segmentIndex: nil, breakRule: continuousBreak, segmentStart: nil)
        case .scheduled:
            let m = clock.minuteOfWeek(date)
            guard let i = segments.firstIndex(where: { $0.contains(minuteOfWeek: m) }) else { return nil }
            let seg = segments[i]
            var weekStart = clock.startOfWeek(date)
            if seg.wraps && m < seg.end {  // started last week
                weekStart = clock.calendar.date(byAdding: .day, value: -7, to: weekStart)!
            }
            let start = clock.atMinuteOfWeek(seg.start, weekStart: weekStart)
            return Activation(segmentIndex: i, breakRule: seg.breakRule, segmentStart: start)
        }
    }

    /// Minute-of-week coverage as a bitmap (used to compare schedules).
    public var coverage: [Bool] {
        if mode == .continuous { return Array(repeating: true, count: minutesPerWeek) }
        var map = Array(repeating: false, count: minutesPerWeek)
        for s in segments where s.isInWeek {
            var m = s.start
            for _ in 0..<s.duration { map[m] = true; m = (m + 1) % minutesPerWeek }
        }
        return map
    }

    /// Indexes of segments that overlap another segment of this block (the editor will refuse overlaps).
    public var overlappingSegments: [Int] {
        var owner = Array(repeating: -1, count: minutesPerWeek)
        var bad = Set<Int>()
        for (i, s) in segments.enumerated() where s.isInWeek {
            var m = s.start
            for _ in 0..<s.duration {
                if owner[m] >= 0 { bad.insert(i); bad.insert(owner[m]) } else { owner[m] = i }
                m = (m + 1) % minutesPerWeek
            }
        }
        return bad.sorted()
    }
}

/// Identifies one allowance period, the key of the usage ledger.
public struct AllowancePeriod: Hashable, Codable, Sendable, CustomStringConvertible {
    public var blockID: UUID
    public var reset: AllowanceReset
    /// Start of the period (segment occurrence start, local midnight, or Monday 00:00).
    public var start: Date

    public var description: String { "\(blockID.uuidString.prefix(8))/\(reset.rawValue)@\(Int(start.timeIntervalSince1970))" }
}

extension Block {
    /// The allowance period in force at `date`, if the active rule is an allowance. With reboot holds, the
    /// held period when there is one (see `allowancePeriods`).
    public func allowancePeriod(at date: Date, clock: WeekClock = WeekClock()) -> (period: AllowancePeriod, minutes: Int)? {
        allowancePeriods(at: date, clock: clock).last
    }

    /// The allowance periods in force at `date`: none while any activation blocks outright, otherwise one
    /// per activation (`activations`). Without reboot holds at most one.
    public func allowancePeriods(at date: Date, clock: WeekClock = WeekClock()) -> [(period: AllowancePeriod, minutes: Int)] {
        let all = activations(at: date, clock: clock)
        guard !all.contains(where: { $0.activation.breakRule == .none }) else { return [] }
        var out: [(period: AllowancePeriod, minutes: Int)] = []
        for (a, moment) in all {
            guard case let .allowance(minutes, reset) = a.breakRule, let start = periodStart(of: a, at: moment, clock: clock) else { continue }
            let period = AllowancePeriod(blockID: id, reset: reset, start: start)
            if !out.contains(where: { $0.period == period }) { out.append((period, minutes)) }
        }
        return out
    }

    /// Start of the allowance period `a` counts at `date`; `nil` when its rule is no allowance.
    func periodStart(of a: Activation, at date: Date, clock: WeekClock) -> Date? {
        guard case let .allowance(_, reset) = a.breakRule else { return nil }
        switch reset {
        case .segment: return a.segmentStart ?? clock.startOfDay(date)  // continuous: per day
        case .day: return clock.startOfDay(date)
        case .week: return clock.startOfWeek(date)
        }
    }
}
