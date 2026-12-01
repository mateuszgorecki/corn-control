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
    /// A notice the system refused is tried again after this long while it still applies; the wait doubles
    /// with every further refusal, up to `retryLimit`.
    public static let retryAfter: TimeInterval = 60
    /// The longest wait between two tries of a refused notice.
    public static let retryLimit: TimeInterval = 3600
    /// A notice handed out whose result never came back counts as refused after this long.
    public static let answerTimeout: TimeInterval = 30
}

/// Decides which notices are due at a moment, from the effective policy (the daemon's state plus the agent's
/// unreported use) and the configuration it was worked out from. Every event has a stable key. A key counts as
/// posted only once the notification centre took it (`delivered`); `posted` is kept across agent restarts, so
/// a restart never repeats a notice. A notice being submitted isn't handed out again. One the system refused
/// (e.g. while notifications aren't allowed) is handed out again while it still applies: after a wait that
/// doubles with every refusal, or at once when the notification permission changes.
public struct NoticePlanner: Sendable {
    /// A key handed out and not posted yet.
    struct Attempt: Sendable {
        /// When it may be handed out again (`distantFuture` while in flight).
        var until: Date
        /// How often the system refused it.
        var refusals = 0
        /// When it was last handed out (set while in flight).
        var handedOut: Date?
    }

    /// How long before a block starts it is announced, and how much allowance left counts as "a few minutes".
    public var lead: TimeInterval
    /// Keys the notification centre took, with when.
    public private(set) var posted: [String: Date]
    /// Keys handed out and not posted yet; a refused key is dropped as soon as it no longer applies.
    private(set) var attempts: [String: Attempt] = [:]

    public init(leadMinutes: Int = NoticeTiming.defaultLeadMinutes, posted: [String: Date] = [:]) {
        lead = TimeInterval(max(leadMinutes, 1) * 60)
        self.posted = posted
    }

    /// The notices due at `policy.at` that aren't posted, in flight or waiting for a retry; they count as in
    /// flight until `delivered` or `refused`, or until `NoticeTiming.answerTimeout` passes without either.
    public mutating func due(policy: EffectivePolicy, clock: WeekClock) -> [Notice] {
        let now = policy.at
        posted = posted.filter { now.timeIntervalSince($0.value) <= Metering.retention }
        // A notice whose result never came back (a lost completion) counts as refused, so it isn't stuck.
        for (key, a) in attempts where a.until == .distantFuture {
            if let handedOut = a.handedOut, now.timeIntervalSince(handedOut) >= NoticeTiming.answerTimeout {
                refused(key, handedOut: handedOut, at: handedOut.addingTimeInterval(NoticeTiming.answerTimeout))
            }
        }
        let applicable = candidates(policy: policy, clock: clock) { [posted] key in posted[key] == nil }
        let keys = Set(applicable.map(\.key))
        attempts = attempts.filter { $0.value.until == .distantFuture || keys.contains($0.key) }
        let notices = applicable.filter { attempts[$0.key].map { $0.until <= now } ?? true }
        for notice in notices {
            attempts[notice.key, default: Attempt(until: now)].until = .distantFuture
            attempts[notice.key]?.handedOut = now
        }
        return notices
    }

    /// How often the system refused the notice with `key` so far.
    public func refusals(of key: String) -> Int {
        attempts[key]?.refusals ?? 0
    }

    /// The notification centre took the notice with `key`: it is never handed out again.
    public mutating func delivered(_ key: String, at date: Date) {
        attempts[key] = nil
        posted[key] = date
    }

    /// The system refused the notice with `key` handed out at `handedOut` (the `policy.at` of that `due`): it
    /// is handed out again after `NoticeTiming.retryAfter`, doubled for every earlier refusal, at most
    /// `NoticeTiming.retryLimit`. An answer to any other hand-out than the one in flight is ignored: a late
    /// refusal neither overwrites a retry in flight nor counts an attempt the timeout already counted.
    public mutating func refused(_ key: String, handedOut: Date, at date: Date) {
        guard let a = attempts[key], a.until == .distantFuture, a.handedOut == handedOut else { return }
        let refusals = a.refusals + 1
        let wait = min(NoticeTiming.retryAfter * pow(2, Double(min(refusals - 1, 16))), NoticeTiming.retryLimit)
        attempts[key] = Attempt(until: date.addingTimeInterval(wait), refusals: refusals)
    }

    /// The notification permission changed: every refused notice that still applies is handed out again at
    /// the next `due`.
    public mutating func permissionChanged(at date: Date) {
        for (key, a) in attempts where a.until != .distantFuture { attempts[key]?.until = min(a.until, date) }
    }

    /// The notices the moment calls for whose key passes `wanted` (the costlier ones are worked out only then).
    func candidates(policy: EffectivePolicy, clock: WeekClock, wanted: (String) -> Bool = { _ in true }) -> [Notice] {
        let now = policy.at
        let active = [UUID: ActiveBlock](policy.active.map { ($0.block.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Notice] = []
        for block in policy.configuration.blocks where block.enabled {
            let id = block.id.uuidString
            if block.mode == .scheduled {
                if let a = active[block.id] {
                    if let start = block.runStart(at: now, clock: clock) {
                        let key = "start/\(id)/\(Int(start.timeIntervalSince1970))"
                        if wanted(key) {
                            let until = block.runEnd(at: now, clock: clock).map { " until \(clock.hourMinute($0))" } ?? ""
                            out.append(Notice(key: key, title: "\(block.name) started",
                                              body: a.isBlocking ? "Blocking\(until)." : "Counting its allowance\(until)."))
                        }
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
            // The period the policy counts in, so a notice names the one being metered.
            guard let a = active[block.id], let (period, minutes) = a.allowance else { continue }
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
        return out.filter { wanted($0.key) }
    }
}

extension WeekClock {
    /// `HH:mm` in the clock's time zone.
    func hourMinute(_ date: Date) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}

/// Schedules change only on whole minutes of local time. Time zones are whole minutes off UTC, so every
/// change falls on a whole minute of absolute time too: the notice helpers below walk absolute minutes and
/// ask the schedule at each, so a skipped or repeated hour at a DST change is seen as it is enforced.
extension Block {
    /// Whether a scheduled block's segments cover `date` (as `activation(at:)`, cheaper).
    func isScheduled(at date: Date, clock: WeekClock) -> Bool {
        let m = clock.minuteOfWeek(date)
        return segments.contains { $0.contains(minuteOfWeek: m) }
    }

    /// Whole minutes of absolute time: the one at or before `date`.
    static func minuteFloor(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
    }

    /// The moment in the last `NoticeTiming.staleAfter` seconds (up to `now`) at which the block went from
    /// inactive to active, if any. A repeated local hour gives a second, distinct start.
    func runStart(at now: Date, clock: WeekClock) -> Date? {
        var t = Self.minuteFloor(now)
        while now.timeIntervalSince(t) <= NoticeTiming.staleAfter {
            if isScheduled(at: t, clock: clock), !isScheduled(at: t.addingTimeInterval(-60), clock: clock) { return t }
            t = t.addingTimeInterval(-60)
        }
        return nil
    }

    /// The moment the stretch of activity containing `now` ends, `nil` when not within 8 days.
    func runEnd(at now: Date, clock: WeekClock) -> Date? {
        var t = Self.minuteFloor(now)
        for _ in 0..<(8 * minutesPerDay) {
            t = t.addingTimeInterval(60)
            if !isScheduled(at: t, clock: clock) { return t }
        }
        return nil
    }

    /// The moment in the last `NoticeTiming.staleAfter` seconds (up to `now`) at which a stretch of activity
    /// ended, if any.
    func runEnd(before now: Date, clock: WeekClock) -> Date? {
        var t = Self.minuteFloor(now)
        while now.timeIntervalSince(t) <= NoticeTiming.staleAfter {
            if !isScheduled(at: t, clock: clock), isScheduled(at: t.addingTimeInterval(-60), clock: clock) { return t }
            t = t.addingTimeInterval(-60)
        }
        return nil
    }

    /// The first moment after `now` and at most `lead` seconds away at which the block goes from inactive
    /// to active.
    func nextRunStart(after now: Date, within lead: TimeInterval, clock: WeekClock) -> Date? {
        var t = Self.minuteFloor(now)
        var before = isScheduled(at: t, clock: clock)
        while true {
            t = t.addingTimeInterval(60)
            guard t.timeIntervalSince(now) <= lead else { return nil }
            let active = isScheduled(at: t, clock: clock)
            if active, !before { return t }
            before = active
        }
    }
}
