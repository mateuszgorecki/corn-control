import Foundation

/// What a block does from some moment on, as far as its schedule says.
public enum SchedulePhase: Codable, Hashable, Sendable {
    case inactive
    case blocking
    case allowance(minutes: Int)

    init(_ rule: Break?) {
        switch rule {
        case nil: self = .inactive
        case .none?: self = .blocking
        case let .allowance(minutes, _)?: self = .allowance(minutes: minutes)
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

extension Block {
    /// When the block's state next changes by its schedule: the end of the current run (adjacent and
    /// overlapping segments with the same rule merged), or the next start while it is out of schedule. With
    /// `usedUp`, the end of the used-up allowance period counts too, whichever comes first. `nil` when off or
    /// when nothing changes (a continuous block, or a schedule that covers the whole week with one rule).
    /// With reboot holds on `clock`, a held activation ends as much later as its held time lags behind.
    public func nextChange(at date: Date, usedUp: Bool = false, clock: WeekClock = WeekClock()) -> ScheduleChange? {
        guard enabled else { return nil }
        let all = activations(at: date, clock: clock)
        let chosen = all.first { $0.activation.breakRule == .none } ?? all.last
        guard let (activation, moment) = chosen else { return nextStart(after: date, clock: clock) }
        let lag = date.timeIntervalSince(moment)
        let rule = activation.breakRule
        let end = mode == .scheduled
            ? runEnd(from: moment, rule: rule, clock: clock).map { ScheduleChange(at: $0.at.addingTimeInterval(lag), then: $0.then) }
            : nil
        if usedUp, case let .allowance(minutes, reset) = rule,
           let resetAt = periodEnd(of: reset, at: moment, clock: clock)?.addingTimeInterval(lag), end.map({ resetAt < $0.at }) ?? true {
            return ScheduleChange(at: resetAt, then: .allowance(minutes: minutes))
        }
        return end
    }

    /// The next time after `date` the schedule puts the block in force, with its rule; `nil` without segments.
    func nextStart(after date: Date, clock: WeekClock) -> ScheduleChange? {
        guard mode == .scheduled else { return nil }
        let m = clock.minuteOfWeek(date)
        let offsets = segments.filter(\.isInWeek).map { ($0.start - m + minutesPerWeek) % minutesPerWeek }
        guard let d = offsets.filter({ $0 > 0 }).min() else { return nil }
        return ScheduleChange(at: wallClock(weekMinute: m + d, from: date, clock: clock), then: SchedulePhase(self.rule(atWeekMinute: m + d)))
    }

    /// Where the run of segments with `rule` that holds at `date` ends. A segment-reset allowance ends with
    /// its segment, since the next one starts a new period. `nil` when the run covers the whole week.
    func runEnd(from date: Date, rule: Break, clock: WeekClock) -> ScheduleChange? {
        let m = clock.minuteOfWeek(date)
        let merges: Bool = if case .allowance(_, .segment) = rule { false } else { true }
        var p = m
        repeat {
            guard let i = segments.firstIndex(where: { $0.contains(minuteOfWeek: p % minutesPerWeek) }) else { break }
            guard segments[i].breakRule == rule, p == m || merges else { break }
            p += remaining(of: segments[i], at: p)
        } while p - m < minutesPerWeek
        guard p - m < minutesPerWeek else { return nil }
        return ScheduleChange(at: wallClock(weekMinute: p, from: date, clock: clock), then: SchedulePhase(self.rule(atWeekMinute: p)))
    }

    /// When the allowance period in force at `date` resets. Continuous blocks count a segment reset per day.
    func periodEnd(of reset: AllowanceReset, at date: Date, clock: WeekClock) -> Date? {
        switch reset {
        case .segment where mode == .scheduled:
            let m = clock.minuteOfWeek(date)
            guard let seg = segments.first(where: { $0.contains(minuteOfWeek: m) }) else { return nil }
            return wallClock(weekMinute: m + remaining(of: seg, at: m), from: date, clock: clock)
        case .segment, .day:
            return clock.calendar.date(byAdding: .day, value: 1, to: clock.startOfDay(date))
        case .week:
            return clock.calendar.date(byAdding: .day, value: 7, to: clock.startOfWeek(date))
        }
    }

    /// Minutes from week minute `p` to the end of `seg`, which contains it (a whole week for a segment that
    /// covers the whole week).
    private func remaining(of seg: Segment, at p: Int) -> Int {
        let r = (seg.end - p % minutesPerWeek + minutesPerWeek) % minutesPerWeek
        return r == 0 ? minutesPerWeek : r
    }

    /// The rule in force at week minute `p` (any number of weeks on), the way `scheduledActivation` picks it.
    private func rule(atWeekMinute p: Int) -> Break? {
        segments.first { $0.contains(minuteOfWeek: p % minutesPerWeek) }?.breakRule
    }

    /// Wall-clock time of week minute `p` counted from the start of the week of `date` (`p` may run into
    /// later weeks).
    private func wallClock(weekMinute p: Int, from date: Date, clock: WeekClock) -> Date {
        let weekStart = clock.calendar.date(byAdding: .day, value: 7 * (p / minutesPerWeek), to: clock.startOfWeek(date))!
        return clock.atMinuteOfWeek(p % minutesPerWeek, weekStart: weekStart)
    }
}
