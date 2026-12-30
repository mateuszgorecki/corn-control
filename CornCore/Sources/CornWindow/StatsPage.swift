import CornCore
import Foundation

/// The spans the statistics show, as on macOS.
public enum StatsPeriod: Int, CaseIterable, Sendable {
    case today = 1
    case week = 7
    case month = 30

    public var title: String {
        switch self {
        case .today: "Today"
        case .week: "7 days"
        case .month: "30 days"
        }
    }
}

/// The statistics page: the span chosen, and the daemon's last report or why there is none. It asks the daemon
/// (`request`) when shown, when the span changes and every `interval` seconds while it stays shown.
public struct StatsSession: Sendable {
    public var period = StatsPeriod.week
    public private(set) var report: StatsReport?
    /// Why the numbers can't be shown, `nil` while the daemon answers.
    public private(set) var problem: String?
    public static let interval: TimeInterval = 5

    public init() {}

    public var request: DaemonRequest { .stats(days: period.rawValue) }

    /// Takes the answer to `.stats(days: days)`; an answer for a span no longer chosen still counts for the problem
    /// but isn't shown as numbers.
    public mutating func answered(_ outcome: Outcome, days: Int) {
        switch outcome {
        case let .reply(.stats(r)):
            report = r
            problem = nil
        // A daemon from before statistics can't decode the request.
        case let .reply(.failed(why)) where why.hasPrefix("bad request"):
            problem = "This corn-controld keeps no statistics; update corn-control."
        case let .reply(.failed(why)), let .reply(.refused(why)):
            problem = "Statistics can't be loaded: \(why)"
        case let .unreachable(why):
            problem = "Statistics can't be loaded: \(why)"
        case .reply:
            problem = "Statistics can't be loaded: unexpected reply"
        }
    }

    /// The report for the span chosen, `nil` while it is still asked for (or a problem is shown).
    public var shown: StatsReport? {
        guard problem == nil, let report, report.days == period.rawValue else { return nil }
        return report
    }
}

/// A stacked bar chart drawn by the window: one bar per day of the span or per hour of the day, one segment per
/// block with stops, bottom segment first. Every value is also text (`lines`, each bar's `name` and `text`), so the
/// chart is readable without seeing its colours.
public struct StatsBars: Equatable, Sendable {
    public struct Segment: Equatable, Sendable {
        public var point: StatsChart.Point
        /// The block's place among the report's blocks: its colour and pattern (`StatsSeries`).
        public var series: Int
    }

    public struct Bar: Equatable, Sendable {
        /// The axis label ("12 Dec", "09"), empty where the axis leaves it out.
        public var axis: String
        /// The bar's day or hour in full ("Mon 12 Dec", "09:00–09:59").
        public var name: String
        public var segments: [Segment]
        public var total: Int { segments.reduce(0) { $0 + $1.point.stops } }

        /// "Mon 12 Dec: 3 stops (Focus 2, Social 1)", "Mon 12 Dec: no stops".
        public var text: String {
            guard total > 0 else { return "\(name): no stops" }
            return "\(name): \(total) stop\(total == 1 ? "" : "s") ("
                + segments.map { "\($0.point.label) \($0.point.stops)" }.joined(separator: ", ") + ")"
        }
    }

    public var bars: [Bar]
    /// The top of the value axis: a tick at or above the highest bar.
    public var top: Int
    /// The value axis's ticks, 0 first.
    public var ticks: [Int]

    /// The text of every bar with stops, for the chart's accessible description and its list of values.
    public var lines: [String] { bars.filter { $0.total > 0 }.map(\.text) }

    init(bars: [Bar]) {
        self.bars = bars
        let highest = bars.map(\.total).max() ?? 0
        let step = Self.step(highest)
        top = max(step, Int((Double(highest) / Double(step)).rounded(.up)) * step)
        ticks = Array(stride(from: 0, through: top, by: step))
    }

    /// A tick step of 1, 2 or 5 times a power of ten that gives at most four steps up to `highest`.
    static func step(_ highest: Int) -> Int {
        var magnitude = 1
        while true {
            for m in [1, 2, 5] where highest <= m * magnitude * 4 { return m * magnitude }
            magnitude *= 10
        }
    }

    /// Stops per day, a bar for every day of the span (days without stops are empty bars).
    public static func daily(_ r: StatsReport, calendar: Calendar) -> StatsBars {
        let points = StatsChart.daily(r, calendar: calendar)
        let series = seriesIndex(r)
        let span = StatsChart.span(r, calendar: calendar)
        var days: [Date] = []
        var day = span.lowerBound
        while day < span.upperBound {
            days.append(day)
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        let every = r.days > 7 ? 5 : 1
        let bars = days.enumerated().map { i, d in
            Bar(axis: i % every == 0 ? dayFormat("d MMM", calendar).string(from: d) : "",
                name: dayFormat("EEE d MMM", calendar).string(from: d),
                segments: StatsChart.bar(points, day: d).map { Segment(point: $0, series: series[$0.block] ?? 0) })
        }
        return StatsBars(bars: bars)
    }

    /// Stops per hour of the day, 24 bars.
    public static func hourly(_ r: StatsReport) -> StatsBars {
        let points = StatsChart.hourly(r)
        let series = seriesIndex(r)
        let bars = (0 ..< 24).map { h in
            Bar(axis: h % 3 == 0 ? String(format: "%02d", h) : "", name: String(format: "%02d:00–%02d:59", h, h),
                segments: StatsChart.bar(points, hour: h).map { Segment(point: $0, series: series[$0.block] ?? 0) })
        }
        return StatsBars(bars: bars)
    }

    /// The segment of bar `bar` at value `value` (from the axis's 0), `nil` off the bar.
    public func segment(bar: Int, value: Double) -> Segment? {
        guard bars.indices.contains(bar) else { return nil }
        let segments = bars[bar].segments
        guard let point = StatsChart.segment(segments.map(\.point), at: value) else { return nil }
        return segments.first { $0.point == point }
    }

    static func seriesIndex(_ r: StatsReport) -> [UUID: Int] {
        Dictionary(r.blocks.enumerated().map { ($1.block, $0) }, uniquingKeysWith: { a, _ in a })
    }

    static func dayFormat(_ format: String, _ calendar: Calendar) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = format
        return f
    }
}

/// How a block's series is drawn: a colour from a fixed palette that reads on light and dark backgrounds (generated
/// hues past it, as on macOS), and a fill pattern, so two series differ without colour too.
public enum StatsSeries {
    /// Red, green and blue from 0 to 1.
    public typealias RGB = (red: Double, green: Double, blue: Double)

    /// The fixed colours, in macOS's order (blue, orange, purple, green, pink, indigo, teal, yellow, red, mint, cyan,
    /// brown), as libadwaita's palette has them.
    public static let palette: [RGB] = [
        (0.21, 0.52, 0.89), (1.00, 0.47, 0.00), (0.57, 0.25, 0.67), (0.18, 0.76, 0.49), (0.88, 0.38, 0.63),
        (0.38, 0.35, 0.85), (0.13, 0.63, 0.62), (0.96, 0.76, 0.07), (0.88, 0.11, 0.14), (0.40, 0.80, 0.65),
        (0.20, 0.70, 0.85), (0.60, 0.42, 0.28),
    ]

    public enum Pattern: CaseIterable, Sendable {
        case solid, diagonal, dots, horizontal, crosshatch, vertical
    }

    public static func color(_ series: Int) -> RGB {
        switch StatsChart.color(at: series, paletteCount: palette.count) {
        case let .palette(i): return palette[i]
        case let .generated(hue, brightness): return rgb(hue: hue, saturation: 0.7, brightness: brightness)
        }
    }

    public static func pattern(_ series: Int) -> Pattern { Pattern.allCases[series % Pattern.allCases.count] }

    static func rgb(hue: Double, saturation s: Double, brightness v: Double) -> RGB {
        let h = (hue - hue.rounded(.down)) * 6
        let i = Int(h) % 6
        let f = h - h.rounded(.down)
        let p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f))
        switch i {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }
}

/// The texts of one report, as the macOS window shows them: the legend, each block's numbers, and the stops.
public struct StatsContent: Sendable {
    public let report: StatsReport
    let calendar: Calendar
    let time: @Sendable (Date) -> String

    /// `time` writes an hour and minute.
    public init(_ report: StatsReport, calendar: Calendar = .current, time: @escaping @Sendable (Date) -> String = StatsContent.clock) {
        self.report = report
        self.calendar = calendar
        self.time = time
    }

    /// Hour and minute in the current time zone, "17:31".
    public static let clock: @Sendable (Date) -> String = { date in
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    public var labels: [(block: UUID, label: String)] { StatsChart.labels(report) }

    /// Nothing was stopped in the span: the charts give way to a line saying so.
    public var empty: String? {
        guard report.blocks.allSatisfy({ $0.stops == 0 }) else { return nil }
        return report.days == 1 ? "No stopped attempts today." : "No stopped attempts in the last \(report.days) days."
    }

    /// One legend entry per block with stops, in its series.
    public var legend: [(label: String, series: Int)] {
        labels.enumerated().filter { report.blocks[$0.offset].stops > 0 }.map { ($0.element.label, $0.offset) }
    }

    public struct BlockLines: Equatable, Sendable {
        public var label: String
        /// "3 stops · 2 sites · 1 app · 12 min of allowance".
        public var summary: String
        /// "Top sites: …", "Top apps: …", "Allowance used up at 13:23", closed browsers.
        public var details: [String]
    }

    /// Each block's numbers, in the report's order.
    public var blocks: [BlockLines] {
        zip(report.blocks, labels).map { b, l in
            var details: [String] = []
            let sites = b.topSites().map { "\($0.name) \($0.count)" }
            if !sites.isEmpty { details.append("Top sites: \(sites.joined(separator: ", "))") }
            let apps = b.topApps().map { "\($0.name) \($0.count)" }
            if !apps.isEmpty { details.append("Top apps: \(apps.joined(separator: ", "))") }
            if report.days == 1, let used = report.daily.first(where: { $0.block == b.block && $0.allowanceUsedUpAt != nil })?.allowanceUsedUpAt {
                details.append("Allowance used up at \(time(used))")
            }
            for d in report.daily where d.block == b.block {
                guard let line = StatsText.browserClosed(d, appName: { $0 }) else { continue }
                if report.days > 1, let day = StatsChart.day(d.day, calendar: calendar) {
                    details.append("\(StatsBars.dayFormat("d MMM", calendar).string(from: day)): \(line)")
                } else {
                    details.append(line)
                }
            }
            return BlockLines(label: l.label, summary: StatsText.summary(b), details: details)
        }
    }

    /// A heading over some groups of stops ("Today's stops", or a day with its count).
    public struct StopSection: Equatable, Sendable {
        public var title: String
        public var groups: [StopGroups.Group]
    }

    /// Today: the runs of the same block, newest first; 7 or 30 days: per day, inside it per block.
    public var stopSections: [StopSection] {
        let closes = report.browserCloses ?? []
        if report.days == 1 {
            return [StopSection(title: "Today's stops", groups: StopGroups.runs(stops: report.recent, closes: closes))]
        }
        return StopGroups.byDay(stops: report.recent, closes: closes, calendar: calendar).map { day in
            let n = day.stops
            return StopSection(title: "\(StatsBars.dayFormat("EEEE d MMMM", calendar).string(from: day.day)) · \(n) stop\(n == 1 ? "" : "s")",
                               groups: day.groups)
        }
    }

    /// A collapsed group: "Focus · 3 · 17:31".
    public func groupLine(_ g: StopGroups.Group) -> String {
        StatsText.group(g, names: Dictionary(labels.map { ($0.block, $0.label) }, uniquingKeysWith: { a, _ in a }), time: time)
    }

    /// The stops of an open group: "17:31  x.example · firefox".
    public func stopLines(_ g: StopGroups.Group) -> [String] {
        g.stops.map { "\(time($0.at))  \(StatsText.stop($0, appName: { $0 }))" }
    }

    /// Said under the stops when the daemon keeps no older ones.
    public var olderNote: String? {
        report.recent.count >= BlockStats.recentLimit ? "Older stops are counted above but no longer listed." : nil
    }

    /// A chart segment's tooltip: its block and stops, the bar's day or hour, then its top sites and apps.
    public func tooltip(_ segment: StatsBars.Segment, bar: StatsBars.Bar) -> String {
        let lines = StatsText.detail(StatsChart.detail(segment.point, in: report, calendar: calendar), appName: { $0 })
        return ([lines[0], bar.name] + lines.dropFirst()).joined(separator: "\n")
    }
}
