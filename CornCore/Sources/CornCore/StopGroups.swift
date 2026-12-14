import Foundation

/// Stops grouped for the Statistics lists: runs of the same block, per block, and per day then block.
/// Browsers closed because they couldn't be read form groups of their own, never inside a block's.
public enum StopGroups {
    /// What a group holds: the stops of one block, or closed browsers.
    public enum Key: Hashable, Sendable {
        case block(UUID)
        case browserClosed

        var name: String {
            switch self {
            case let .block(id): id.uuidString
            case .browserClosed: "browserClosed"
            }
        }
    }

    /// Stops of one key, newest first; never empty.
    public struct Group: Hashable, Sendable, Identifiable {
        /// Stays the same while the group gains newer stops, so an expanded group stays expanded.
        public var id: String
        public var key: Key
        public var stops: [StopEvent]

        public var newest: Date { stops[0].at }
        public var count: Int { stops.count }
    }

    /// One day's groups, newest group first.
    public struct Day: Hashable, Sendable, Identifiable {
        /// The day's start.
        public var day: Date
        public var groups: [Group]

        public var id: Date { day }
        /// Stopped attempts that day (closed browsers are not attempts).
        public var stops: Int { groups.filter { $0.key != .browserClosed }.reduce(0) { $0 + $1.count } }
    }

    /// Consecutive stops of the same block (or closed browsers) as one group each, newest first. `stops` and
    /// `closes` are newest first, as a report has them.
    public static func runs(stops: [StopEvent], closes: [StopEvent] = []) -> [Group] {
        var groups: [Group] = []
        for e in merged(stops, closes) {
            let key = key(e)
            if let last = groups.last, last.key == key {
                groups[groups.count - 1].stops.append(e)
            } else {
                groups.append(Group(id: "", key: key, stops: [e]))
            }
        }
        // Named by the oldest stop, which a newer stop of the same run doesn't change.
        return groups.map { g in
            var g = g
            g.id = "\(g.key.name)@\(stopName(g.stops[g.stops.count - 1]))"
            return g
        }
    }

    /// One group per block (and one for closed browsers), the group with the newest stop first.
    public static func byBlock(stops: [StopEvent], closes: [StopEvent] = []) -> [Group] {
        var order: [Key] = []
        var byKey: [Key: [StopEvent]] = [:]
        for e in merged(stops, closes) {
            let key = key(e)
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(e)
        }
        return order.map { Group(id: $0.name, key: $0, stops: byKey[$0] ?? []) }
    }

    /// Per day in `calendar`, newest day first, each grouped `byBlock`.
    public static func byDay(stops: [StopEvent], closes: [StopEvent] = [], calendar: Calendar) -> [Day] {
        var order: [Date] = []
        var byDay: [Date: [StopEvent]] = [:]
        for e in merged(stops, closes) {
            let day = calendar.startOfDay(for: e.at)
            if byDay[day] == nil { order.append(day) }
            byDay[day, default: []].append(e)
        }
        return order.map { day in
            let events = byDay[day] ?? []
            let groups = byBlock(stops: events.filter(\.isAttempt), closes: events.filter { !$0.isAttempt }).map { g in
                var g = g
                g.id = "\(Int(day.timeIntervalSinceReferenceDate))/\(g.id)"
                return g
            }
            return Day(day: day, groups: groups)
        }
    }

    /// Stops and closes in one list, newest first (a stop before a close at the same moment).
    static func merged(_ stops: [StopEvent], _ closes: [StopEvent]) -> [StopEvent] {
        (stops.filter(\.isAttempt) + closes.filter { !$0.isAttempt }).enumerated()
            .sorted { ($0.element.at, $1.offset) > ($1.element.at, $0.offset) }
            .map(\.element)
    }

    static func key(_ e: StopEvent) -> Key { e.isAttempt ? .block(e.block) : .browserClosed }

    static func stopName(_ e: StopEvent) -> String {
        e.id?.uuidString ?? "\(e.at.timeIntervalSinceReferenceDate)"
    }
}
