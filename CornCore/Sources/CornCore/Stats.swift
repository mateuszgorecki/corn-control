import Foundation

/// One attempt a block stopped: a blocked page left or its tab closed, or an app closed.
public struct StopEvent: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case site
        case app
    }

    public var at: Date
    public var block: UUID
    public var kind: Kind
    /// The domain for a site (never a full URL), the bundle ID (else the executable's name) for an app.
    public var target: String

    public init(at: Date, block: UUID, kind: Kind, target: String) {
        self.at = at
        self.block = block
        self.kind = kind
        self.target = target
    }

    /// A site stop for `url`, keeping only its host; `nil` for anything that is not `http(s)`.
    public static func site(_ url: String, block: UUID, at: Date) -> StopEvent? {
        NormalizedURL(url).map { StopEvent(at: at, block: block, kind: .site, target: $0.host) }
    }

    /// An app stop: the bundle ID, else the last path component of `path`.
    public static func app(bundleID: String?, path: String, block: UUID, at: Date) -> StopEvent {
        let target = bundleID.flatMap { $0.isEmpty ? nil : $0 } ?? (path as NSString).lastPathComponent
        return StopEvent(at: at, block: block, kind: .app, target: target)
    }
}

/// One block's numbers on one day (in the daemon's time zone).
public struct DayStats: Codable, Hashable, Sendable {
    /// `yyyy-MM-dd`.
    public var day: String
    public var block: UUID
    public var siteStops = 0
    public var appStops = 0
    public var allowanceSeconds: TimeInterval = 0
    /// Stops per hour of the day, 24 entries.
    public var hours = [Int](repeating: 0, count: 24)
    /// Stops per domain; at most `BlockStats.maxTargets` names a day.
    public var sites: [String: Int] = [:]
    /// Stops per app; at most `BlockStats.maxTargets` names a day.
    public var apps: [String: Int] = [:]

    public init(day: String, block: UUID) {
        self.day = day
        self.block = block
    }
}

/// The daemon's statistics: daily aggregates per block and a capped ring of recent stops, kept
/// `retentionDays` days. Repeated hits of the same block and target within `repeatWindow` count once.
public struct BlockStats: Codable, Sendable, Equatable {
    public static let retentionDays = 90
    public static let recentLimit = 500
    /// Hits of the same block, kind and target closer than this to the previous hit are one attempt.
    public static let repeatWindow: TimeInterval = 10
    /// Distinct domains (or apps) kept per block and day; stops past it count only in the totals.
    public static let maxTargets = 100

    /// Oldest day first, then by block.
    public private(set) var days: [DayStats] = []
    /// Oldest first, at most `recentLimit`.
    public private(set) var recent: [StopEvent] = []
    /// The last hit per block, kind and target (memory only), for the repeat window.
    private var lastHit: [HitKey: Date] = [:]

    private struct HitKey: Hashable, Sendable {
        var block: UUID
        var kind: StopEvent.Kind
        var target: String
    }

    enum CodingKeys: String, CodingKey { case days, recent }

    public init() {}

    public static func == (a: BlockStats, b: BlockStats) -> Bool { a.days == b.days && a.recent == b.recent }

    /// Counts a stop unless it repeats one within `repeatWindow`; returns whether it was counted.
    @discardableResult
    public mutating func record(_ event: StopEvent, clock: WeekClock) -> Bool {
        let key = HitKey(block: event.block, kind: event.kind, target: event.target)
        let previous = lastHit[key]
        // Every hit extends the window, so a tab that keeps reloading the blocked page counts once.
        lastHit[key] = max(previous ?? event.at, event.at)
        if let previous, abs(event.at.timeIntervalSince(previous)) < Self.repeatWindow { return false }
        let hour = clock.calendar.component(.hour, from: event.at)
        update(day: Self.day(event.at, clock: clock), block: event.block) { d in
            switch event.kind {
            case .site:
                d.siteStops += 1
                Self.count(event.target, in: &d.sites)
            case .app:
                d.appStops += 1
                Self.count(event.target, in: &d.apps)
            }
            if d.hours.indices.contains(hour) { d.hours[hour] += 1 }
        }
        recent.append(event)
        if recent.count > Self.recentLimit { recent.removeFirst(recent.count - Self.recentLimit) }
        return true
    }

    /// Adds allowance use of `block` to the day of `date`.
    public mutating func addAllowance(_ seconds: TimeInterval, block: UUID, at date: Date, clock: WeekClock) {
        guard seconds.isFinite, seconds > 0 else { return }
        update(day: Self.day(date, clock: clock), block: block) { $0.allowanceSeconds += seconds }
    }

    /// Drops days and recent stops older than `retentionDays` (counting today); returns whether any were dropped.
    @discardableResult
    public mutating func prune(at now: Date, clock: WeekClock) -> Bool {
        let first = Self.firstDay(days: Self.retentionDays, at: now, clock: clock)
        let before = (days.count, recent.count)
        days.removeAll { $0.day < first.key }
        recent.removeAll { $0.at < first.start }
        lastHit = lastHit.filter { abs(now.timeIntervalSince($0.value)) < Self.repeatWindow }
        return (days.count, recent.count) != before
    }

    /// The numbers of the last `days` days (1 is today alone) at `now`; `configuration` names the blocks.
    public func report(days count: Int, at now: Date, configuration: Configuration, clock: WeekClock) -> StatsReport {
        let span = max(1, min(count, Self.retentionDays))
        let first = Self.firstDay(days: span, at: now, clock: clock)
        let inRange = days.filter { $0.day >= first.key }
        var totals: [UUID: StatsReport.BlockTotals] = [:]
        for d in inRange {
            var t = totals[d.block] ?? StatsReport.BlockTotals(block: d.block, name: "")
            t.siteStops += d.siteStops
            t.appStops += d.appStops
            t.allowanceSeconds += d.allowanceSeconds
            for h in d.hours.indices where h < 24 { t.hours[h] += d.hours[h] }
            for (k, v) in d.sites { t.sites[k, default: 0] += v }
            for (k, v) in d.apps { t.apps[k, default: 0] += v }
            totals[d.block] = t
        }
        // Every configured block in its order, then blocks deleted since that still have numbers.
        var blocks = configuration.blocks.map { b in
            var t = totals.removeValue(forKey: b.id) ?? StatsReport.BlockTotals(block: b.id, name: b.name)
            t.name = b.name
            return t
        }
        blocks += totals.values.sorted { $0.block.uuidString < $1.block.uuidString }.map { t in
            var t = t
            t.name = "deleted block"
            return t
        }
        let daily = inRange.map {
            StatsReport.DayTotals(day: $0.day, block: $0.block, siteStops: $0.siteStops, appStops: $0.appStops,
                                  allowanceSeconds: $0.allowanceSeconds)
        }
        return StatsReport(at: now, days: span, blocks: blocks, daily: daily,
                           recent: recent.filter { $0.at >= first.start }.reversed())
    }

    // MARK: Helpers

    private mutating func update(day: String, block: UUID, _ change: (inout DayStats) -> Void) {
        if let i = days.firstIndex(where: { $0.day == day && $0.block == block }) {
            change(&days[i])
            return
        }
        var d = DayStats(day: day, block: block)
        change(&d)
        days.append(d)
        days.sort { ($0.day, $0.block.uuidString) < ($1.day, $1.block.uuidString) }
    }

    private static func count(_ target: String, in counts: inout [String: Int]) {
        guard counts[target] != nil || counts.count < maxTargets else { return }
        counts[target, default: 0] += 1
    }

    /// `yyyy-MM-dd` of `date` in the clock's calendar.
    public static func day(_ date: Date, clock: WeekClock) -> String {
        let c = clock.calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// The first day of a span of `days` days ending today: its key and its start.
    static func firstDay(days: Int, at now: Date, clock: WeekClock) -> (key: String, start: Date) {
        let today = clock.calendar.startOfDay(for: now)
        let start = clock.calendar.date(byAdding: .day, value: -(days - 1), to: today) ?? today
        return (day(start, clock: clock), start)
    }
}

/// The numbers `cornctl stats` and the app show for a span of days.
public struct StatsReport: Codable, Hashable, Sendable {
    /// One block's totals over the span.
    public struct BlockTotals: Codable, Hashable, Sendable {
        public var block: UUID
        public var name: String
        public var siteStops = 0
        public var appStops = 0
        public var allowanceSeconds: TimeInterval = 0
        /// Stops per hour of the day, 24 entries.
        public var hours = [Int](repeating: 0, count: 24)
        public var sites: [String: Int] = [:]
        public var apps: [String: Int] = [:]

        public init(block: UUID, name: String) {
            self.block = block
            self.name = name
        }

        public var stops: Int { siteStops + appStops }

        /// The `limit` most stopped domains, most first (ties by name).
        public func topSites(_ limit: Int = 5) -> [(name: String, count: Int)] { Self.top(sites, limit) }

        /// The `limit` most stopped apps, most first (ties by name).
        public func topApps(_ limit: Int = 5) -> [(name: String, count: Int)] { Self.top(apps, limit) }

        static func top(_ counts: [String: Int], _ limit: Int) -> [(name: String, count: Int)] {
            counts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(limit).map { ($0.key, $0.value) }
        }
    }

    /// One block's numbers on one day, for the per-day chart.
    public struct DayTotals: Codable, Hashable, Sendable {
        public var day: String
        public var block: UUID
        public var siteStops: Int
        public var appStops: Int
        public var allowanceSeconds: TimeInterval

        public init(day: String, block: UUID, siteStops: Int, appStops: Int, allowanceSeconds: TimeInterval) {
            self.day = day
            self.block = block
            self.siteStops = siteStops
            self.appStops = appStops
            self.allowanceSeconds = allowanceSeconds
        }
    }

    public var at: Date
    /// The span in days; 1 is today alone.
    public var days: Int
    /// Every configured block, then deleted blocks that still have numbers in the span.
    public var blocks: [BlockTotals]
    /// Oldest day first.
    public var daily: [DayTotals]
    /// Newest first.
    public var recent: [StopEvent]

    public init(at: Date, days: Int, blocks: [BlockTotals], daily: [DayTotals], recent: [StopEvent]) {
        self.at = at
        self.days = days
        self.blocks = blocks
        self.daily = daily
        self.recent = recent
    }
}
