import Foundation

/// The series of the app's statistics charts, taken from a `StatsReport`.
public enum StatsChart {
    /// The stops of one block on one day (`at` is the day's start) or in one hour of the day (`at` is unused).
    public struct Point: Hashable, Sendable {
        public var block: UUID
        /// The block's label in the legend (`labels`).
        public var label: String
        public var day: Date?
        public var hour: Int?
        public var stops: Int
    }

    /// A legend label per block, in the report's order: its name, numbered when it is taken (by another
    /// block's name or an earlier label), so every label is unique. Charts key their series by `block`.
    public static func labels(_ r: StatsReport) -> [(block: UUID, label: String)] {
        let names = Set(r.blocks.map(\.name))
        var used: Set<String> = []
        return r.blocks.map { b in
            var label = b.name
            var n = 1
            // A name seen before, or a numbered label another block is called by, takes the next free number.
            while used.contains(label) || (n > 1 && names.contains(label)) {
                n += 1
                label = "\(b.name) (\(n))"
            }
            used.insert(label)
            return (b.block, label)
        }
    }

    /// The color of a block's series, by its place among all blocks (so it keeps it across periods):
    /// one of `paletteCount` fixed colors, past them a generated hue (golden-ratio steps, two brightness
    /// levels), so every block keeps a series of its own.
    public enum SeriesColor: Hashable, Sendable {
        case palette(Int)
        case generated(hue: Double, brightness: Double)
    }

    public static func color(at index: Int, paletteCount: Int) -> SeriesColor {
        if index < paletteCount { return .palette(index) }
        let k = index - paletteCount
        let hue = (0.13 + Double(k) * 0.618_033_988_75).truncatingRemainder(dividingBy: 1)
        return .generated(hue: hue, brightness: k % 2 == 0 ? 0.62 : 0.85)
    }

    /// Stops per block and day, oldest day first, blocks in the report's order; days and blocks without
    /// stops are left out.
    public static func daily(_ r: StatsReport, calendar: Calendar) -> [Point] {
        let names = labelMap(r)
        let order = Dictionary(r.blocks.enumerated().map { ($1.block, $0) }, uniquingKeysWith: { a, _ in a })
        return r.daily
            .filter { $0.siteStops + $0.appStops > 0 }
            .compactMap { d in
                day(d.day, calendar: calendar).map {
                    Point(block: d.block, label: names[d.block] ?? "deleted block", day: $0, stops: d.siteStops + d.appStops)
                }
            }
            .sorted { ($0.day ?? .distantPast, order[$0.block] ?? .max) < ($1.day ?? .distantPast, order[$1.block] ?? .max) }
    }

    /// Stops per block and hour of the day, by hour, blocks in the report's order; hours without stops
    /// are left out.
    public static func hourly(_ r: StatsReport) -> [Point] {
        let names = labelMap(r)
        return (0..<24).flatMap { h in
            r.blocks.compactMap { b in
                guard b.hours.indices.contains(h), b.hours[h] > 0 else { return nil }
                return Point(block: b.block, label: names[b.block] ?? b.name, hour: h, stops: b.hours[h])
            }
        }
    }

    /// The report's days: from the start of its first day to the start of the day after its last.
    public static func span(_ r: StatsReport, calendar: Calendar) -> ClosedRange<Date> {
        let today = calendar.startOfDay(for: r.at)
        let first = calendar.date(byAdding: .day, value: -(max(1, r.days) - 1), to: today) ?? today
        let end = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        return first...end
    }

    /// The start of the `yyyy-MM-dd` day in `calendar`, `nil` for anything else.
    public static func day(_ key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    // MARK: Tooltips

    /// What a hovered bar segment shows: the block, its stops and the sites and apps behind them.
    public struct Detail: Hashable, Sendable {
        public struct Count: Hashable, Sendable {
            public var name: String
            public var count: Int
        }

        public var block: UUID
        public var label: String
        public var stops: Int
        /// The most stopped domains, most first (ties by name).
        public var sites: [Count]
        /// The most stopped apps by bundle ID (or executable name), like `sites`.
        public var apps: [Count]
        /// How many of `stops` the sites and apps come from when fewer than all of them: they were taken from
        /// the report's recent stops, which keep only the newest; `nil` when they cover every stop.
        public var listed: Int?
    }

    /// Sites (and apps) a tooltip names.
    public static let detailLimit = 3

    /// The segment of a stacked bar at height `y`: `points` are the bar's segments, bottom one first; `nil`
    /// below or above the bar.
    public static func segment(_ points: [Point], at y: Double) -> Point? {
        guard y >= 0 else { return nil }
        var top = 0.0
        for p in points {
            top += Double(p.stops)
            if y < top { return p }
        }
        return nil
    }

    /// The bar of the day that starts at `day` in `points` (from `daily`), bottom segment first.
    public static func bar(_ points: [Point], day: Date) -> [Point] { points.filter { $0.day == day } }

    /// The bar of `hour` in `points` (from `hourly`), bottom segment first.
    public static func bar(_ points: [Point], hour: Int) -> [Point] { points.filter { $0.hour == hour } }

    /// The tooltip of `point`'s segment, a day's (from `daily`) or an hour's (from `hourly`): the sites and
    /// apps come from the day's numbers, else (an hour, or a daemon that doesn't send them) from the report's
    /// recent stops in it.
    public static func detail(_ point: Point, in r: StatsReport, calendar: Calendar) -> Detail {
        var sites: [String: Int]?
        var apps: [String: Int]?
        let inPoint: (StopEvent) -> Bool
        if let day = point.day {
            let totals = r.daily.first { $0.block == point.block && Self.day($0.day, calendar: calendar) == day }
            sites = totals?.sites
            apps = totals?.apps
            inPoint = { calendar.startOfDay(for: $0.at) == day }
        } else {
            let hour = point.hour
            inPoint = { calendar.component(.hour, from: $0.at) == hour }
        }
        var listed: Int?
        if sites == nil || apps == nil {
            let stops = r.recent.filter { $0.block == point.block && $0.isAttempt && inPoint($0) }
            sites = sites ?? counts(stops.filter { $0.kind == .site })
            apps = apps ?? counts(stops.filter { $0.kind == .app })
            if stops.count < point.stops { listed = stops.count }
        }
        func top(_ c: [String: Int]?) -> [Detail.Count] {
            StatsReport.BlockTotals.top(c ?? [:], detailLimit).map { Detail.Count(name: $0.name, count: $0.count) }
        }
        return Detail(block: point.block, label: point.label, stops: point.stops, sites: top(sites), apps: top(apps),
                      listed: listed)
    }

    /// Where a tooltip goes beside the pointer: on the side of the chart with more room (`trailing`: right of
    /// the pointer), `gap` away from it, and at most `width` wide so it ends `margin` inside the chart's edge.
    public struct Placement: Hashable, Sendable {
        public var trailing: Bool
        public var width: Double
    }

    /// The widest a tooltip gets; longer lines wrap.
    public static let tooltipWidth = 280.0

    /// The placement of a tooltip for the pointer at `x` across a chart `chartWidth` wide.
    public static func placement(x: Double, chartWidth: Double, gap: Double = 12, margin: Double = 4) -> Placement {
        let x = min(max(x, 0), chartWidth)
        let trailing = x < chartWidth / 2
        let room = trailing ? chartWidth - x : x
        return Placement(trailing: trailing, width: min(tooltipWidth, max(0, room - gap - margin)))
    }

    static func counts(_ stops: [StopEvent]) -> [String: Int] {
        stops.reduce(into: [:]) { $0[$1.target, default: 0] += 1 }
    }

    static func labelMap(_ r: StatsReport) -> [UUID: String] {
        Dictionary(labels(r).map { ($0.block, $0.label) }, uniquingKeysWith: { a, _ in a })
    }
}
