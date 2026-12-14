import AppKit
import Charts
import CornCore
import SwiftUI

/// How often blocks stopped an attempt, when, and how much allowance went, for Today, 7 or 30 days: per
/// block numbers and top sites and apps, a per-day chart stacked by block, an hour-of-day chart and the
/// recent stops, newest first. Asked from the daemon (`stats`) every few seconds while shown.
struct StatisticsView: View {
    let model: DaemonModel
    @State private var period = Period.week
    @State private var report: StatsReport?
    /// Why the numbers can't be shown, `nil` while the daemon answers.
    @State private var problem: String?
    /// The daemon keeps no statistics (it predates them).
    @State private var missing = false
    /// The version of the daemon that gave `problem`: after the daemon switches to an update, its predecessor's
    /// problem is not shown while the new one is asked.
    @State private var problemFrom: ComponentVersion?

    /// What a load depends on: the period, and the daemon (a switch to an update loads again at once).
    private struct LoadKey: Equatable {
        var period: Period
        var daemon: ComponentVersion?
    }

    enum Period: Int, CaseIterable {
        case today = 1
        case week = 7
        case month = 30

        var title: String {
            switch self {
            case .today: "Today"
            case .week: "7 days"
            case .month: "30 days"
            }
        }
    }

    /// Recent stops listed; `cornctl stats --json` lists them all.
    static let recentRows = 100

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Period", selection: $period) {
                    ForEach(Period.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("stats.period")
                Spacer()
            }
            .padding(8)
            Divider()
            if missing, let line = model.updateLine {
                // A daemon from before statistics, still finishing the update: the same calm line, no error.
                Label(line, systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("stats.updating")
            } else if let problem, problemFrom == model.status?.daemonVersion {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("stats.problem")
            } else if let report, report.days == period.rawValue {
                StatisticsContent(report: report)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: LoadKey(period: period, daemon: model.status?.daemonVersion)) {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func load() async {
        let daemon = model.status?.daemonVersion
        defer { problemFrom = daemon }
        switch await model.send(.stats(days: period.rawValue), quiet: true) {
        case let .stats(r):
            report = r
            problem = nil
            missing = false
        // A daemon from before statistics can't decode the request.
        case let .failed(why) where why.hasPrefix("bad request"):
            missing = true
            problem = "This corn-controld keeps no statistics; update corn-control."
        case let .failed(why), let .refused(why):
            missing = false
            problem = "Statistics can't be loaded: \(why)"
        default:
            missing = false
            problem = "Statistics can't be loaded: unexpected reply"
        }
    }
}

/// One report: the charts, the blocks' numbers and the recent stops.
private struct StatisticsContent: View {
    let report: StatsReport
    /// The groups shown with every stop, by `StopGroups.Group.id`.
    @State private var expanded: Set<String> = []
    /// The bar segments under the pointer, for the tooltips.
    @State private var hoveredDay: Hover?
    @State private var hoveredHour: Hover?

    /// The segment under the pointer, where the pointer is across the chart, and the chart's width.
    struct Hover: Equatable {
        var point: StatsChart.Point
        var x: CGFloat
        var width: CGFloat
    }

    /// Series colors in a fixed order by block; blocks past them get generated hues (`StatsChart.color`).
    static let palette: [Color] = [.blue, .orange, .purple, .green, .pink, .indigo, .teal, .yellow, .red, .mint,
                                   .cyan, .brown]
    /// The hour-of-day axis: 24 categories, so every hour has its slot.
    static let hours = (0..<24).map { String(format: "%02d:00", $0) }

    var body: some View {
        let labels = StatsChart.labels(report)
        let names = Dictionary(labels.map { ($0.block, $0.label) }, uniquingKeysWith: { a, _ in a })
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if report.blocks.allSatisfy({ $0.stops == 0 }) {
                    Text(report.days == 1 ? "No stopped attempts today." : "No stopped attempts in the last \(report.days) days.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("stats.empty")
                } else {
                    charts(labels)
                }
                blocks(labels)
                recent(names)
                grouped(names)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Charts

    /// One series per block with stops, keyed by its ID, in the color of its place among all blocks (so
    /// it keeps it across periods), named by its unique label in the legend.
    func series(_ labels: [(block: UUID, label: String)]) -> [(id: String, label: String, color: Color)] {
        let stopped = Set(report.blocks.filter { $0.stops > 0 }.map(\.block))
        return labels.enumerated().filter { stopped.contains($0.element.block) }.map { i, l in
            (l.block.uuidString, l.label, Self.color(at: i))
        }
    }

    static func color(at index: Int) -> Color {
        switch StatsChart.color(at: index, paletteCount: palette.count) {
        case let .palette(i): palette[i]
        case let .generated(hue, brightness): Color(hue: hue, saturation: 0.7, brightness: brightness)
        }
    }

    /// The legend of the series, wrapping onto more lines when it needs to.
    func legend(_ series: [(id: String, label: String, color: Color)]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)], alignment: .leading, spacing: 4) {
            ForEach(series, id: \.id) { s in
                HStack(spacing: 4) {
                    Circle().fill(s.color).frame(width: 8, height: 8)
                    Text(s.label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("stats.legend.\(s.label)")
            }
        }
    }

    @ViewBuilder
    func charts(_ labels: [(block: UUID, label: String)]) -> some View {
        let blocks = series(labels)
        let domain = blocks.map(\.id), range = blocks.map(\.color)
        let daily = StatsChart.daily(report, calendar: .current)
        let span = StatsChart.span(report, calendar: .current)
        VStack(alignment: .leading, spacing: 6) {
            Text("Stopped attempts per day").font(.headline)
            legend(blocks)
            Chart {
                ForEach(daily, id: \.self) { p in
                    BarMark(x: .value("Day", p.day ?? span.lowerBound, unit: .day), y: .value("Stops", p.stops))
                        .foregroundStyle(by: .value("Block", p.block.uuidString))
                        .cornerRadius(2)
                }
            }
            .chartForegroundStyleScale(domain: domain, range: range)
            .chartXScale(domain: span)
            .chartOverlay { proxy in
                hover(proxy, into: $hoveredDay) { x, y in
                    guard let date: Date = proxy.value(atX: x), let v: Double = proxy.value(atY: y) else { return nil }
                    return StatsChart.segment(StatsChart.bar(daily, day: Calendar.current.startOfDay(for: date)), at: v)
                }
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .day, count: report.days > 7 ? 5 : 1)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.day().month(.abbreviated), centered: true)
                }
            }
            .chartYAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
            .chartLegend(.hidden)
            .frame(height: 170)
            .accessibilityIdentifier("stats.dailyChart")
            .overlay(alignment: .topLeading) {
                if let h = hoveredDay, let day = h.point.day {
                    tooltip(h, when: day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))
                }
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("By hour of the day").font(.headline)
            let hourly = StatsChart.hourly(report)
            Chart {
                ForEach(hourly, id: \.self) { p in
                    BarMark(x: .value("Hour", Self.hours[p.hour ?? 0]), y: .value("Stops", p.stops))
                        .foregroundStyle(by: .value("Block", p.block.uuidString))
                        .cornerRadius(2)
                }
            }
            .chartForegroundStyleScale(domain: domain, range: range)
            .chartXScale(domain: Self.hours)
            .chartOverlay { proxy in
                hover(proxy, into: $hoveredHour) { x, y in
                    guard let label: String = proxy.value(atX: x), let hour = Self.hours.firstIndex(of: label),
                          let v: Double = proxy.value(atY: y) else { return nil }
                    return StatsChart.segment(StatsChart.bar(hourly, hour: hour), at: v)
                }
            }
            .chartXAxis {
                AxisMarks(values: Self.hours.enumerated().filter { $0.offset % 3 == 0 }.map(\.element)) {
                    AxisGridLine()
                    AxisValueLabel()
                }
            }
            .chartYAxis { AxisMarks(values: .automatic(desiredCount: 3)) }
            .chartLegend(.hidden)
            .frame(height: 120)
            .accessibilityIdentifier("stats.hourChart")
            .overlay(alignment: .topLeading) {
                if let h = hoveredHour, let hour = h.point.hour {
                    tooltip(h, when: "\(Self.hours[hour])–\(String(format: "%02d:59", hour))")
                }
            }
        }
    }

    /// A clear layer over a chart's plot that keeps `hover` at the segment under the pointer (`find` gets the
    /// pointer's place in the plot), `nil` once the pointer leaves.
    func hover(_ proxy: ChartProxy, into hover: Binding<Hover?>,
               find: @escaping (CGFloat, CGFloat) -> StatsChart.Point?) -> some View {
        GeometryReader { geometry in
            Rectangle().fill(.clear).contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case let .active(location):
                        guard let frame = proxy.plotFrame else { return }
                        let origin = geometry[frame].origin
                        hover.wrappedValue = find(location.x - origin.x, location.y - origin.y).map {
                            Hover(point: $0, x: location.x, width: geometry.size.width)
                        }
                    case .ended:
                        hover.wrappedValue = nil
                    }
                }
        }
    }

    /// The hovered segment's block, stops and top sites and apps, `when` names its day or hour; beside the
    /// pointer, on the side of the chart with more room.
    func tooltip(_ hover: Hover, when: String) -> some View {
        let lines = StatsText.detail(StatsChart.detail(hover.point, in: report, calendar: .current), appName: { Self.appName($0) })
        let right = hover.x < hover.width / 2
        return VStack(alignment: .leading, spacing: 2) {
            Text(lines[0]).fontWeight(.semibold)
            Text(when).foregroundStyle(.secondary)
            ForEach(lines.dropFirst(), id: \.self) { Text($0) }
        }
        .font(.caption)
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([lines[0], when] + lines.dropFirst()).joined(separator: "  "))
        .accessibilityIdentifier("stats.tooltip")
        .fixedSize()
        .padding(right ? .leading : .trailing, right ? hover.x + 12 : hover.width - hover.x + 12)
        .frame(width: hover.width, alignment: right ? .leading : .trailing)
        .allowsHitTesting(false)
    }

    // MARK: Blocks

    func blocks(_ labels: [(block: UUID, label: String)]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Blocks").font(.headline)
            if report.blocks.isEmpty { Text("No blocks.").foregroundStyle(.secondary) }
            ForEach(Array(zip(report.blocks, labels)), id: \.0.block) { b, l in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(l.label).fontWeight(.semibold)
                        Spacer()
                        Text(Self.summary(b))
                            .monospacedDigit()
                            .accessibilityIdentifier("stats.block.\(l.label)")
                    }
                    let sites = b.topSites().map { "\($0.name) \($0.count)" }
                    if !sites.isEmpty {
                        Text("Top sites: \(sites.joined(separator: ", "))")
                            .font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("stats.sites.\(l.label)")
                    }
                    let apps = b.topApps().map { "\(Self.appName($0.name)) \($0.count)" }
                    if !apps.isEmpty {
                        Text("Top apps: \(apps.joined(separator: ", "))")
                            .font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("stats.apps.\(l.label)")
                    }
                    if let used = usedUp(b.block) {
                        Text("Allowance used up at \(Self.time(used, today: true))")
                            .font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("stats.usedUp.\(l.label)")
                    }
                    ForEach(closedBrowsers(b.block), id: \.self) { line in
                        Text(line)
                            .font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("stats.browserClosed.\(l.label)")
                    }
                }
                Divider()
            }
        }
    }

    /// Today: when the block's allowance was used up, if it was.
    func usedUp(_ block: UUID) -> Date? {
        guard report.days == 1 else { return nil }
        return report.daily.first { $0.block == block && $0.allowanceUsedUpAt != nil }?.allowanceUsedUpAt
    }

    /// One line per day the block had browsers closed because they couldn't be read (not stops); the day
    /// leads when the span has more than one.
    func closedBrowsers(_ block: UUID) -> [String] {
        report.daily.filter { $0.block == block }.compactMap { d in
            guard let line = StatsText.browserClosed(d, appName: { Self.appName($0) }) else { return nil }
            guard report.days > 1, let day = StatsChart.day(d.day, calendar: .current) else { return line }
            return "\(day.formatted(.dateTime.day().month(.abbreviated))): \(line)"
        }
    }

    /// "3 stops · 2 sites · 1 app · 12 min of allowance".
    static func summary(_ b: StatsReport.BlockTotals) -> String {
        func n(_ count: Int, _ word: String) -> String { "\(count) \(word)\(count == 1 ? "" : "s")" }
        var parts = [n(b.stops, "stop"), n(b.siteStops, "site"), n(b.appStops, "app")]
        if b.allowanceSeconds > 0 { parts.append("\(Int(b.allowanceSeconds / 60)) min of allowance") }
        return parts.joined(separator: " · ")
    }

    /// The app's name for a bundle ID it was stopped as, else the ID (or executable name) itself.
    static func appName(_ target: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target) else { return target }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    // MARK: Recent stops

    /// The newest stops, consecutive stops of the same block (or closed browsers) in one row each.
    func recent(_ names: [UUID: String]) -> some View {
        let stops = Array(report.recent.prefix(StatisticsView.recentRows))
        // Closed browsers from the time those stops cover (all of them when the list isn't cut).
        let since = report.recent.count > stops.count ? stops.last?.at ?? .distantPast : .distantPast
        let runs = StopGroups.runs(stops: stops, closes: (report.browserCloses ?? []).filter { $0.at >= since })
        return VStack(alignment: .leading, spacing: 6) {
            Text("Recent stops").font(.headline)
            if runs.isEmpty {
                Text("None.").foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(runs.enumerated()), id: \.element.id) { i, g in
                    group(g, names: names, today: report.days == 1, id: "stats.recent.\(i)")
                }
            }
            if report.recent.count > StatisticsView.recentRows {
                Text("… \(report.recent.count - StatisticsView.recentRows) more (`cornctl stats --json` lists them all)")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    /// Every stop of the span: Today per block, 7 or 30 days per day and inside it per block.
    @ViewBuilder
    func grouped(_ names: [UUID: String]) -> some View {
        let closes = report.browserCloses ?? []
        VStack(alignment: .leading, spacing: 6) {
            if report.days == 1 {
                Text("Today by block").font(.headline)
                let groups = StopGroups.byBlock(stops: report.recent, closes: closes)
                if groups.isEmpty { Text("None.").foregroundStyle(.secondary) }
                ForEach(Array(groups.enumerated()), id: \.element.id) { i, g in
                    group(g, names: names, today: true, id: "stats.grouped.\(i)")
                }
            } else {
                Text("By day").font(.headline)
                let days = StopGroups.byDay(stops: report.recent, closes: closes, calendar: .current)
                if days.isEmpty { Text("None.").foregroundStyle(.secondary) }
                ForEach(Array(days.enumerated()), id: \.element.id) { d, day in
                    let n = day.stops
                    Text("\(day.day.formatted(.dateTime.weekday(.wide).day().month(.wide))) · \(n) stop\(n == 1 ? "" : "s")")
                        .font(.subheadline).fontWeight(.semibold)
                        .padding(.top, d == 0 ? 0 : 6)
                        .accessibilityIdentifier("stats.day.\(d)")
                    ForEach(Array(day.groups.enumerated()), id: \.element.id) { i, g in
                        group(g, names: names, today: true, id: "stats.grouped.\(d).\(i)")
                    }
                }
            }
            if report.recent.count >= BlockStats.recentLimit {
                Text("Older stops are counted above but no longer listed.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    /// A group's row, "Adult websites · 3 · 17:31", that shows its stops (site or app, browser, time) when
    /// clicked; `today` gives times without the date.
    func group(_ g: StopGroups.Group, names: [UUID: String], today: Bool, id: String) -> some View {
        let open = expanded.contains(g.id)
        let row = StatsText.group(g, names: names, time: { Self.time($0, today: today) })
        return VStack(alignment: .leading, spacing: 3) {
            Button {
                if open { expanded.remove(g.id) } else { expanded.insert(g.id) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Image(systemName: g.key == .browserClosed ? "xmark.app" : "hand.raised")
                        .foregroundStyle(.secondary)
                    Text(row).monospacedDigit()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(row)
            .accessibilityValue(open ? "expanded" : "collapsed")
            .accessibilityIdentifier(id)
            if open {
                ForEach(Array(g.stops.enumerated()), id: \.offset) { j, e in
                    let line = [Self.time(e.at, today: today), StatsText.stop(e, appName: { Self.appName($0) })]
                    HStack(spacing: 12) {
                        Text(line[0]).monospacedDigit().foregroundStyle(.secondary)
                            .frame(minWidth: today ? 60 : 170, alignment: .leading)
                        Label(line[1], systemImage: e.kind == .site ? "globe" : "app")
                    }
                    .padding(.leading, 26)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(line.joined(separator: "  "))
                    .accessibilityIdentifier("\(id).stop.\(j)")
                }
            }
        }
    }

    static func time(_ date: Date, today: Bool) -> String {
        today ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .shortened)
    }
}
