import Foundation

/// Calendar helpers. All schedule math goes through a `Calendar` so time zones and DST come from one place.
public struct WeekClock: Sendable {
    public var calendar: Calendar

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

extension Block {
    /// Whether the block is in force at `date`, and under which segment.
    public func activation(at date: Date, clock: WeekClock = WeekClock()) -> Activation? {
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
    /// The allowance period in force at `date`, if the active rule is an allowance.
    public func allowancePeriod(at date: Date, clock: WeekClock = WeekClock()) -> (period: AllowancePeriod, minutes: Int)? {
        guard let a = activation(at: date, clock: clock), case let .allowance(minutes, reset) = a.breakRule else { return nil }
        let start: Date
        switch reset {
        case .segment: start = a.segmentStart ?? clock.startOfDay(date)  // continuous: per day
        case .day: start = clock.startOfDay(date)
        case .week: start = clock.startOfWeek(date)
        }
        return (AllowancePeriod(blockID: id, reset: reset, start: start), minutes)
    }
}
