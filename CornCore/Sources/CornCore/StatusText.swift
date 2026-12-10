import Foundation

/// Short English texts for a block's state and lock, with the time of the next change and a countdown to it.
/// `now` is the time to count from (the daemon's trusted time, carried on between status polls).
public enum StatusText {
    /// What the block does now and what happens next, one entry per line.
    public static func activity(_ s: BlockStatus, now: Date, calendar: Calendar) -> [String] {
        func at(_ d: Date) -> String { clock(d, now: now, calendar: calendar) }
        let next = s.next
        switch s.activity {
        case .disabled:
            return ["off"]
        case .inactive:
            guard let next else { return ["not active now"] }
            var line = "starts at \(at(next.at)) · in \(duration(next.at.timeIntervalSince(now)))"
            if case let .allowance(minutes) = next.then { line += " · \(minutes) min allowance" }
            return [line]
        case .blocking:
            guard let next else { return ["blocking (no end)"] }
            var lines = ["blocking until \(at(next.at)) · \(duration(next.at.timeIntervalSince(now))) left"]
            if case let .allowance(minutes) = next.then { lines.append("from \(at(next.at)): \(minutes) min allowance") }
            return lines
        case let .metering(remaining):
            return ["\(duration(remaining)) left" + (next.map { " · until \(at($0.at))" } ?? "")]
        case .allowanceUsedUp:
            guard let next else { return ["allowance used up"] }
            let word = if case .allowance = next.then { "back at" } else { "until" }
            return ["allowance used up · \(word) \(at(next.at)) (in \(duration(next.at.timeIntervalSince(now))))"]
        }
    }

    /// How the block or filter is locked, with a countdown where the lock carries a time.
    public static func lock(_ l: BlockStatus.LockStatus, now: Date, calendar: Calendar) -> String {
        switch l {
        case .none: "no lock"
        case .locked: "locked"
        case let .unlocked(until):
            until.map { "unlocked until \(clock($0, now: now, calendar: calendar)) (\(duration($0.timeIntervalSince(now))) left)" }
                ?? "unlockable now (lock window)"
        case let .waiting(until): "unlocks at \(clock(until, now: now, calendar: calendar)) (in \(duration(until.timeIntervalSince(now))))"
        case .challenge: "unlock challenge pending"
        case .permanent: "always locked"
        }
    }

    /// `17:00` for a time today (or the coming midnight), `Mon 08:00` for another day.
    public static func clock(_ d: Date, now: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.weekday, .hour, .minute], from: d)
        let time = Describe.time(c.hour! * 60 + c.minute!)
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!
        if calendar.isDate(d, inSameDayAs: now) || d == tomorrow { return time }
        return "\(Describe.dayNames[(c.weekday! + 5) % 7]) \(time)"
    }

    /// A span rounded up to whole minutes: `12 min`, `2 h`, `2 h 10 min`, `3 d 4 h` (minutes left out from a
    /// day on). Nothing left reads `0 min`.
    public static func duration(_ t: TimeInterval) -> String {
        let total = max(0, Int((t / 60).rounded(.up)))
        let days = total / minutesPerDay, hours = total % minutesPerDay / 60, minutes = total % 60
        if days > 0 { return hours > 0 ? "\(days) d \(hours) h" : "\(days) d" }
        if hours > 0 { return minutes > 0 ? "\(hours) h \(minutes) min" : "\(hours) h" }
        return "\(minutes) min"
    }
}
