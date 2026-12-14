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
            Chart(daily, id: \.self) { p in
                BarMark(x: .value("Day", p.day ?? span.lowerBound, unit: .day), y: .value("Stops", p.stops))
                    .foregroundStyle(by: .value("Block", p.block.uuidString))
                    .cornerRadius(2)
            }
            .chartForegroundStyleScale(domain: domain, range: range)
            .chartXScale(domain: span)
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
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("By hour of the day").font(.headline)
            Chart(StatsChart.hourly(report), id: \.self) { p in
                BarMark(x: .value("Hour", Self.hours[p.hour ?? 0]), y: .value("Stops", p.stops))
                    .foregroundStyle(by: .value("Block", p.block.uuidString))
                    .cornerRadius(2)
            }
            .chartForegroundStyleScale(domain: domain, range: range)
            .chartXScale(domain: Self.hours)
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
        }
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

    func recent(_ names: [UUID: String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Recent stops").font(.headline)
            if report.recent.isEmpty {
                Text("None.").foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(report.recent.prefix(StatisticsView.recentRows).enumerated()), id: \.offset) { i, e in
                    let row = [Self.time(e.at, today: report.days == 1), names[e.block] ?? "deleted block",
                               e.kind == .site ? Self.site(e) : Self.appName(e.target)]
                    HStack(spacing: 12) {
                        Text(row[0]).monospacedDigit().foregroundStyle(.secondary)
                            .frame(minWidth: report.days == 1 ? 70 : 170, alignment: .leading)
                        Text(row[1]).frame(minWidth: 110, alignment: .leading)
                        Label(row[2], systemImage: e.kind == .site ? "globe" : "app")
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(row.joined(separator: "  "))
                    .accessibilityIdentifier("stats.recent.\(i)")
                }
            }
            if report.recent.count > StatisticsView.recentRows {
                Text("… \(report.recent.count - StatisticsView.recentRows) more (`cornctl stats --json` lists them all)")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    /// "x.com · Safari" when the stop names its browser, else the domain.
    static func site(_ e: StopEvent) -> String {
        e.browser.map { "\(e.target) · \(appName($0))" } ?? e.target
    }

    static func time(_ date: Date, today: Bool) -> String {
        today ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .shortened)
    }
}
