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

    static func labelMap(_ r: StatsReport) -> [UUID: String] {
        Dictionary(labels(r).map { ($0.block, $0.label) }, uniquingKeysWith: { a, _ in a })
    }
}
