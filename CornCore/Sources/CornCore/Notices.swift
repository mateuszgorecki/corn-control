import Foundation

/// A user notification about a block: it starts soon, started, ended, or its allowance runs low or out.
public struct Notice: Hashable, Sendable {
    /// Identity of the event (kind, block, and the moment or period it is about); a key is posted once.
    public var key: String
    public var title: String
    public var body: String

    public init(key: String, title: String, body: String) {
        self.key = key
        self.title = title
        self.body = body
    }
}

/// Timing of notices.
public enum NoticeTiming {
    /// Default lead time: the warning before a block starts and the "few minutes left" warning of an allowance.
    public static let defaultLeadMinutes = 5
    /// A start or end older than this isn't announced any more (the agent wasn't running when it happened).
    public static let staleAfter: TimeInterval = 120
}

/// Decides which notices are due at a moment, from the configuration and the effective policy (the daemon's
/// state plus the agent's unreported use). Every event has a stable key and is posted once; `posted` is kept
/// across agent restarts, so a restart never repeats a notice.
public struct NoticePlanner: Sendable {
    /// How long before a block starts it is announced, and how much allowance left counts as "a few minutes".
    public var lead: TimeInterval
    /// Keys already posted, with when they were.
    public private(set) var posted: [String: Date]

    public init(leadMinutes: Int = NoticeTiming.defaultLeadMinutes, posted: [String: Date] = [:]) {
        lead = TimeInterval(max(leadMinutes, 1) * 60)
        self.posted = posted
    }

    /// The notices due at `policy.at` that weren't posted before; they count as posted from now on.
    public mutating func due(configuration: Configuration, policy: EffectivePolicy, clock: WeekClock) -> [Notice] {
        let now = policy.at
        posted = posted.filter { now.timeIntervalSince($0.value) <= Metering.retention }
        var out: [Notice] = []
        for notice in candidates(configuration: configuration, policy: policy, clock: clock) where posted[notice.key] == nil {
            posted[notice.key] = now
            out.append(notice)
        }
        return out
    }

    /// Every notice the moment calls for, posted before or not.
    func candidates(configuration: Configuration, policy: EffectivePolicy, clock: WeekClock) -> [Notice] {
        let now = policy.at
        let active = [UUID: ActiveBlock](policy.active.map { ($0.block.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Notice] = []
        for block in configuration.blocks where block.enabled {
            let id = block.id.uuidString
            if block.mode == .scheduled {
                if active[block.id] != nil {
                    let start = block.runStart(at: now, clock: clock)
                    if now.timeIntervalSince(start) <= NoticeTiming.staleAfter {
                        let until = block.runEnd(at: now, clock: clock).map { " until \(clock.hourMinute($0))" } ?? ""
                        out.append(Notice(key: "start/\(id)/\(Int(start.timeIntervalSince1970))", title: "\(block.name) started",
                                          body: block.allowancePeriod(at: now, clock: clock) == nil
                                              ? "Blocking\(until)." : "Counting its allowance\(until)."))
                    }
                } else {
                    if let end = block.runEnd(before: now, clock: clock) {
                        out.append(Notice(key: "end/\(id)/\(Int(end.timeIntervalSince1970))", title: "\(block.name) ended",
                                          body: "Its rules are off until the next start."))
                    }
                    if let next = block.nextRunStart(after: now, within: lead, clock: clock) {
                        let minutes = Int((next.timeIntervalSince(now) / 60).rounded(.up))
                        out.append(Notice(key: "soon/\(id)/\(Int(next.timeIntervalSince1970))",
                                          title: "\(block.name) starts in \(minutes) min", body: "At \(clock.hourMinute(next))."))
                    }
                }
            }
            guard let a = active[block.id], let (period, minutes) = block.allowancePeriod(at: now, clock: clock) else { continue }
            let periodKey = "\(id)/\(period.reset.rawValue)/\(Int(period.start.timeIntervalSince1970))"
            switch a.state {
            case .blocking:
                out.append(Notice(key: "out/\(periodKey)", title: "\(block.name): allowance used up",
                                  body: "Its rules block until the allowance resets."))
            case let .metering(_, remaining):
                // An allowance no longer than the lead would warn the moment it starts: no warning then.
                if remaining <= lead, TimeInterval(minutes * 60) > lead {
                    out.append(Notice(key: "low/\(periodKey)", title: "\(block.name): \(Int((remaining / 60).rounded(.up))) min left",
                                      body: "Then its rules block until the allowance resets."))
                }
            }
        }
        return out
    }
}

extension WeekClock {
    /// `HH:mm` in the clock's time zone.
    func hourMinute(_ date: Date) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}

extension Block {
    /// Start of the stretch of activity containing `now` (adjacent segments joined), looking back at most a week.
    func runStart(at now: Date, clock: WeekClock) -> Date {
        var start = now
        for _ in 0...segments.count {
            guard let a = activation(at: start, clock: clock), let s = a.segmentStart else { return start }
            start = s
            guard activation(at: s.addingTimeInterval(-1), clock: clock) != nil, now.timeIntervalSince(s) < 7 * 86400 else { return s }
            start = s.addingTimeInterval(-1)
        }
        return start
    }

    /// End of the stretch of activity containing `now`, `nil` when it doesn't end within a week.
    func runEnd(at now: Date, clock: WeekClock) -> Date? {
        var t = now
        for _ in 0...segments.count {
            guard let a = activation(at: t, clock: clock), let i = a.segmentIndex, let s = a.segmentStart else { return t }
            t = s.addingTimeInterval(TimeInterval(segments[i].duration * 60))
            if now.distance(to: t) > 7 * 86400 { return nil }
        }
        return activation(at: t, clock: clock) == nil ? t : nil
    }

    /// The moment in the last `NoticeTiming.staleAfter` seconds (up to `now`) at which a stretch of activity
    /// ended, if any. Schedules change only on whole minutes, so only minute boundaries are checked.
    func runEnd(before now: Date, clock: WeekClock) -> Date? {
        var t = Date(timeIntervalSinceReferenceDate: (now.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
        while now.timeIntervalSince(t) <= NoticeTiming.staleAfter {
            if activation(at: t, clock: clock) == nil, activation(at: t.addingTimeInterval(-1), clock: clock) != nil { return t }
            t = t.addingTimeInterval(-60)
        }
        return nil
    }

    /// The first start of a stretch of activity after `now` and at most `lead` seconds away.
    func nextRunStart(after now: Date, within lead: TimeInterval, clock: WeekClock) -> Date? {
        let thisWeek = clock.startOfWeek(now)
        guard let nextWeek = clock.calendar.date(byAdding: .day, value: 7, to: thisWeek) else { return nil }
        var starts: [Date] = []
        for s in segments where s.isInWeek {
            for week in [thisWeek, nextWeek] { starts.append(clock.atMinuteOfWeek(s.start, weekStart: week)) }
        }
        return starts.filter { $0 > now && $0.timeIntervalSince(now) <= lead && activation(at: $0.addingTimeInterval(-1), clock: clock) == nil }
            .min()
    }
}
