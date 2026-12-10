import Foundation

/// What a block does from some moment on, as enforcement would have it.
public enum SchedulePhase: Codable, Hashable, Sendable {
    case inactive
    /// Rules block (a used-up allowance included).
    case blocking
    /// Rules count time; `minutes` is what is left of the period then (rounded up).
    case allowance(minutes: Int)

    /// Phases of one kind are one state: an allowance changing periods is still an allowance.
    func sameKind(as other: SchedulePhase) -> Bool {
        switch (self, other) {
        case (.inactive, .inactive), (.blocking, .blocking), (.allowance, .allowance): true
        default: false
        }
    }
}

/// The next moment a block's state changes, and what the block does from then.
public struct ScheduleChange: Codable, Hashable, Sendable {
    public var at: Date
    public var then: SchedulePhase

    public init(at: Date, then: SchedulePhase) {
        self.at = at
        self.then = then
    }
}

/// What the daemon knows about a block's next change.
public enum UpcomingChange: Codable, Hashable, Sendable {
    case change(ScheduleChange)
    /// Nothing changes within `Block.changeHorizon` (a continuous block, a schedule covering the whole week).
    case never
}

extension Block {
    /// How far ahead `nextChange` looks: a week, plus a DST hour, with room to spare.
    public static let changeHorizon: TimeInterval = 8 * 24 * 3600

    /// When the block's state next changes and what follows, judged the way enforcement judges it
    /// (`EffectivePolicy` for this block alone at each moment where something can change): reboot holds on
    /// `clock`, DST, and allowances with `usage` as it stands (no further use assumed), shared periods
    /// included. `allowancesSuspended` is taken to last. `.never` for a disabled block.
    public func nextChange(at date: Date, usage: UsageLedger = [:], allowancesSuspended: Bool = false,
                           clock: WeekClock = WeekClock()) -> UpcomingChange {
        guard enabled else { return .never }
        let config = Configuration(blocks: [self])
        func phase(_ t: Date) -> SchedulePhase {
            let p = EffectivePolicy(configuration: config, at: t, usage: usage, allowancesSuspended: allowancesSuspended, clock: clock)
            guard let a = p.active.first else { return .inactive }
            if case let .metering(_, remaining) = a.state { return .allowance(minutes: Int((remaining / 60).rounded(.up))) }
            return .blocking
        }
        let now = phase(date)
        for t in changeCandidates(after: date, clock: clock) {
            let then = phase(t)
            if !then.sameKind(as: now) { return .change(ScheduleChange(at: t, then: then)) }
        }
        return .never
    }

    /// Every moment after `date` (within `changeHorizon`) where this block's state can change: the real
    /// instants whose wall-clock time is a segment boundary or a midnight (period resets), each also an hour
    /// either side (DST repeats or skips an hour), and each of those shifted by every reboot hold's lag (the
    /// held time reaches the boundary that much later). Extra candidates are harmless: only a different
    /// state counts.
    func changeCandidates(after date: Date, clock: WeekClock) -> [Date] {
        let cal = clock.calendar
        let lags = [0] + clock.holds.map(\.skipped)
        // Boundaries as (day of week 0 = Monday, or nil for every day; minute of day).
        var marks: [(day: Int?, minute: Int)] = [(nil, 0)]
        if mode == .scheduled {
            for s in segments where s.isInWeek {
                for m in [s.start, s.end] { marks.append((m / minutesPerDay, m % minutesPerDay)) }
            }
        }
        let horizon = date.addingTimeInterval(Self.changeHorizon)
        var firstDay = cal.startOfDay(for: date.addingTimeInterval(-(lags.max() ?? 0)))
        firstDay = cal.date(byAdding: .day, value: -1, to: firstDay)!
        var out = Set<Date>()
        var dayStart = firstDay
        while dayStart <= horizon {
            let weekday = (cal.component(.weekday, from: dayStart) + 5) % 7
            for mark in marks where mark.day == nil || mark.day == weekday {
                let t = cal.date(bySettingHour: mark.minute / 60, minute: mark.minute % 60, second: 0, of: dayStart)
                    ?? dayStart.addingTimeInterval(TimeInterval(mark.minute * 60))
                for shift in [-3600.0, 0, 3600] {
                    for lag in lags {
                        let c = t.addingTimeInterval(shift + lag)
                        if c > date && c <= horizon { out.insert(c) }
                    }
                }
            }
            dayStart = cal.date(byAdding: .day, value: 1, to: dayStart)!
        }
        return out.sorted()
    }
}
