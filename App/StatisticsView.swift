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
            if let problem {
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
        .task(id: period) {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func load() async {
        switch await model.send(.stats(days: period.rawValue), quiet: true) {
        case let .stats(r):
            report = r
            problem = nil
        // A daemon from before statistics can't decode the request.
        case let .failed(why) where why.hasPrefix("bad request"):
            problem = "This corn-controld keeps no statistics; update corn-control."
        case let .failed(why), let .refused(why):
            problem = "Statistics can't be loaded: \(why)"
        default:
            problem = "Statistics can't be loaded: unexpected reply"
        }
    }
}

/// One report: the charts, the blocks' numbers and the recent stops.
private struct StatisticsContent: View {
    let report: StatsReport

    /// Series colors in a fixed order by block; blocks past them share "Other blocks" (gray).
    static let palette: [Color] = [.blue, .orange, .purple, .green, .pink, .indigo]
    static let other = "Other blocks"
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

    /// The legend: the blocks with stops, each in the color of its place among all blocks (so it keeps it
    /// across periods); blocks past the palette share "Other blocks" (gray).
    func scale(_ labels: [(block: UUID, label: String)]) -> (domain: [String], range: [Color]) {
        let stopped = Set(report.blocks.filter { $0.stops > 0 }.map(\.block))
        var domain: [String] = [], range: [Color] = []
        for (i, l) in labels.enumerated() where stopped.contains(l.block) {
            let name = i < Self.palette.count ? l.label : Self.other
            guard !domain.contains(name) else { continue }
            domain.append(name)
            range.append(i < Self.palette.count ? Self.palette[i] : .gray)
        }
        return (domain, range)
    }

    func series(_ label: String, in domain: [String]) -> String { domain.contains(label) ? label : Self.other }

    @ViewBuilder
    func charts(_ labels: [(block: UUID, label: String)]) -> some View {
        let (domain, range) = scale(labels)
        let daily = StatsChart.daily(report, calendar: .current)
        let span = StatsChart.span(report, calendar: .current)
        VStack(alignment: .leading, spacing: 6) {
            Text("Stopped attempts per day").font(.headline)
            Chart(daily, id: \.self) { p in
                BarMark(x: .value("Day", p.day ?? span.lowerBound, unit: .day), y: .value("Stops", p.stops))
                    .foregroundStyle(by: .value("Block", series(p.label, in: domain)))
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
            .chartLegend(position: .top, alignment: .leading)
            .frame(height: 170)
            .accessibilityIdentifier("stats.dailyChart")
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("By hour of the day").font(.headline)
            Chart(StatsChart.hourly(report), id: \.self) { p in
                BarMark(x: .value("Hour", Self.hours[p.hour ?? 0]), y: .value("Stops", p.stops))
                    .foregroundStyle(by: .value("Block", series(p.label, in: domain)))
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
                }
                Divider()
            }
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
                               e.kind == .site ? e.target : Self.appName(e.target)]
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

    static func time(_ date: Date, today: Bool) -> String {
        today ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .shortened)
    }
}
