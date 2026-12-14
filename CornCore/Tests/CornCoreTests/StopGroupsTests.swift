import Foundation
import Testing
@testable import CornCore

/// The Statistics lists group stops by run, block and day, keep closed browsers apart, and the charts'
/// tooltips name the block, its stops and the sites and apps behind a segment.
@Suite struct StopGroupsTests {
    let t0 = local(2026, 12, 1, 18, 0)
    let adult = UUID()
    let games = UUID()
    let cal = warsaw.calendar

    func site(_ host: String, at date: Date, block: UUID? = nil, browser: String? = "com.example.browser") -> StopEvent {
        StopEvent(at: date, block: block ?? adult, kind: .site, target: host, browser: browser)
    }

    func app(_ id: String, at date: Date) -> StopEvent {
        StopEvent(at: date, block: games, kind: .app, target: id)
    }

    func closed(at date: Date) -> StopEvent {
        StopEvent.browserClosed(bundleID: "com.example.browser", path: "/Applications/Browser.app", block: adult,
                                reason: .unreadable, at: date)
    }

    // MARK: Runs

    @Test func consecutiveStopsOfABlockCollapseIntoOneRunNewestFirst() {
        // Newest first, as a report lists them: adult ×3, games, adult ×2.
        let stops = [site("a.example", at: t0 + 50), site("b.example", at: t0 + 40), site("a.example", at: t0 + 30),
                     app("com.example.game", at: t0 + 20), site("c.example", at: t0 + 10), site("a.example", at: t0)]
        let runs = StopGroups.runs(stops: stops)
        #expect(runs.map(\.key) == [.block(adult), .block(games), .block(adult)])
        #expect(runs.map(\.count) == [3, 1, 2])
        #expect(runs.map(\.newest) == [t0 + 50, t0 + 20, t0 + 10])
        #expect(runs[0].stops.map(\.target) == ["a.example", "b.example", "a.example"])
        #expect(Set(runs.map(\.id)).count == 3)
    }

    @Test func aRunKeepsItsIDWhenANewerStopJoinsIt() {
        let older = [site("a.example", at: t0 + 10), site("b.example", at: t0)]
        let before = StopGroups.runs(stops: older)
        let after = StopGroups.runs(stops: [site("c.example", at: t0 + 20)] + older)
        #expect(after.count == 1)
        #expect(after[0].count == 3)
        #expect(after[0].id == before[0].id)
    }

    @Test func closedBrowsersBreakARunAndFormTheirOwn() {
        let stops = [site("a.example", at: t0 + 30), site("b.example", at: t0)]
        let closes = [closed(at: t0 + 20), closed(at: t0 + 10)]
        let runs = StopGroups.runs(stops: stops, closes: closes)
        #expect(runs.map(\.key) == [.block(adult), .browserClosed, .block(adult)])
        #expect(runs.map(\.count) == [1, 2, 1])
        #expect(runs[1].stops.allSatisfy { $0.kind == .browserClosed })
    }

    // MARK: Per block

    @Test func todayGroupsPerBlockWithTheNewestFirst() {
        let stops = [site("a.example", at: t0 + 50), app("com.example.game", at: t0 + 40), site("b.example", at: t0 + 30),
                     app("com.example.other", at: t0 + 20)]
        let groups = StopGroups.byBlock(stops: stops, closes: [closed(at: t0 + 45)])
        #expect(groups.map(\.key) == [.block(adult), .browserClosed, .block(games)])
        #expect(groups.map(\.count) == [2, 1, 2])
        #expect(groups[0].newest == t0 + 50)
        #expect(groups[0].stops.map(\.target) == ["a.example", "b.example"])
        #expect(groups[2].stops.map(\.target) == ["com.example.game", "com.example.other"])
        // A closed browser is never inside its block's group.
        #expect(groups.filter { $0.key != .browserClosed }.allSatisfy { $0.stops.allSatisfy(\.isAttempt) })
        #expect(StopGroups.byBlock(stops: []).isEmpty)
    }

    // MARK: Per day

    @Test func sevenAndThirtyDaysGroupPerDayThenPerBlock() {
        let yesterday = local(2026, 11, 30, 23, 50)
        let stops = [site("a.example", at: t0 + 60), app("com.example.game", at: t0 + 30), site("b.example", at: t0),
                     site("a.example", at: local(2026, 12, 1, 0, 5)), app("com.example.game", at: yesterday)]
        let days = StopGroups.byDay(stops: stops, closes: [closed(at: yesterday + 60)], calendar: cal)
        #expect(days.map(\.day) == [local(2026, 12, 1, 0, 0), local(2026, 11, 30, 0, 0)])
        #expect(days[0].groups.map(\.key) == [.block(adult), .block(games)])
        #expect(days[0].groups.map(\.count) == [3, 1])
        #expect(days[0].groups[0].stops.map(\.at) == [t0 + 60, t0, local(2026, 12, 1, 0, 5)])
        #expect(days[0].stops == 4)
        #expect(days[1].groups.map(\.key) == [.browserClosed, .block(games)])
        // The closed browser is not a stopped attempt of the day.
        #expect(days[1].stops == 1)
        // The same block on two days is two groups, each with an ID of its own.
        let ids = days.flatMap(\.groups).map(\.id)
        #expect(Set(ids).count == ids.count)
    }

    // MARK: Tooltips

    @Test func aSegmentIsFoundByItsHeightInTheStack() {
        let bottom = StatsChart.Point(block: adult, label: "Adult", day: t0, stops: 3)
        let top = StatsChart.Point(block: games, label: "Games", day: t0, stops: 1)
        #expect(StatsChart.segment([bottom, top], at: 0) == bottom)
        #expect(StatsChart.segment([bottom, top], at: 2.9) == bottom)
        #expect(StatsChart.segment([bottom, top], at: 3) == top)
        #expect(StatsChart.segment([bottom, top], at: 4) == nil)
        #expect(StatsChart.segment([bottom, top], at: -1) == nil)
    }

    @Test func aTooltipNamesTheBlockItsStopsAndTheTopSitesOfTheDayAndHour() {
        var s = BlockStats()
        let config = Configuration(blocks: [Block(id: adult, name: "Adult websites"), Block(id: games, name: "Games")])
        for (i, host) in ["a.example", "a.example", "a.example", "b.example", "b.example", "c.example", "d.example"].enumerated() {
            s.record(site(host, at: t0 + Double(i) * 60), clock: warsaw)
        }
        s.record(site("a.example", at: local(2026, 11, 30, 9, 0)), clock: warsaw)
        s.record(app("com.example.game", at: t0), clock: warsaw)
        s.record(closed(at: t0 + 30), clock: warsaw)
        let r = s.report(days: 7, at: t0 + 3600, configuration: config, clock: warsaw)

        let daily = StatsChart.daily(r, calendar: cal)
        let bar = StatsChart.bar(daily, day: local(2026, 12, 1, 0, 0))
        #expect(bar.map(\.block) == [adult, games])
        let day = StatsChart.detail(bar[0], in: r, calendar: cal)
        #expect(day.label == "Adult websites")
        #expect(day.stops == 7)
        #expect(day.sites == [.init(name: "a.example", count: 3), .init(name: "b.example", count: 2),
                              .init(name: "c.example", count: 1)])
        #expect(day.apps.isEmpty)
        let gameDay = StatsChart.detail(bar[1], in: r, calendar: cal)
        #expect(gameDay.apps == [.init(name: "com.example.game", count: 1)])

        let hourly = StatsChart.hourly(r)
        let evening = StatsChart.bar(hourly, hour: 18)
        let hour = StatsChart.detail(evening[0], in: r, calendar: cal)
        #expect(hour.stops == 7)
        #expect(hour.sites.map(\.name) == ["a.example", "b.example", "c.example"])
        let morning = StatsChart.detail(StatsChart.bar(hourly, hour: 9)[0], in: r, calendar: cal)
        #expect(morning.stops == 1)
        #expect(morning.sites == [.init(name: "a.example", count: 1)])
        #expect(hour.listed == nil && morning.listed == nil && day.listed == nil)
    }

    @Test func anHourTooltipSaysWhenItsSitesComeFromOnlyTheRecentStopsKept() {
        var s = BlockStats()
        let config = Configuration(blocks: [Block(id: adult, name: "Adult websites")])
        // 18:00 on two days: the older day's stops fell out of the recent stops a report keeps.
        for (i, host) in ["old.example", "old.example", "old.example"].enumerated() {
            s.record(site(host, at: local(2026, 11, 29, 18, i)), clock: warsaw)
        }
        s.record(site("new.example", at: t0), clock: warsaw)
        s.record(site("new.example", at: t0 + 60), clock: warsaw)
        var r = s.report(days: 7, at: t0 + 3600, configuration: config, clock: warsaw)
        r.recent = Array(r.recent.prefix(2))

        let point = StatsChart.bar(StatsChart.hourly(r), hour: 18)[0]
        let hour = StatsChart.detail(point, in: r, calendar: cal)
        #expect(hour.stops == 5)
        #expect(hour.sites == [.init(name: "new.example", count: 2)])
        #expect(hour.listed == 2)
        #expect(StatsText.detail(hour, appName: { $0 }).last == "From the 2 most recent of these stops only")

        r.recent = []
        let none = StatsChart.detail(point, in: r, calendar: cal)
        #expect(none.sites.isEmpty && none.listed == 0)
        #expect(StatsText.detail(none, appName: { $0 })
            == ["Adult websites · 5 stops", "No sites or apps: these stops are older than the recent stops kept"])
        // A day's own numbers cover every stop of it.
        let day = StatsChart.detail(StatsChart.daily(r, calendar: cal)[0], in: r, calendar: cal)
        #expect(day.listed == nil && day.sites == [.init(name: "old.example", count: 3)])
    }

    @Test func aTooltipStaysInsideTheChartOnTheSideWithMoreRoom() {
        // 620 pt is the narrowest window: the chart is about 588 pt wide in it.
        for chartWidth in [588.0, 760, 1200] {
            for x in stride(from: -10.0, through: chartWidth + 10, by: 7) {
                let p = StatsChart.placement(x: x, chartWidth: chartWidth)
                let at = min(max(x, 0), chartWidth)
                #expect(p.trailing == (at < chartWidth / 2))
                let (left, right) = p.trailing ? (at + 12, at + 12 + p.width) : (at - 12 - p.width, at - 12)
                #expect(left >= 4 && right <= chartWidth - 4, "x \(x) in \(chartWidth): \(left)...\(right)")
                #expect(p.width <= StatsChart.tooltipWidth)
                #expect(p.width >= min(StatsChart.tooltipWidth, chartWidth / 2 - 16))
            }
        }
        #expect(StatsChart.placement(x: 0, chartWidth: 588).width == StatsChart.tooltipWidth)
    }

    @Test func aDayTooltipFallsBackToRecentStopsFromADaemonThatSendsNoTopSites() {
        var s = BlockStats()
        let config = Configuration(blocks: [Block(id: adult, name: "Adult websites")])
        s.record(site("a.example", at: t0), clock: warsaw)
        s.record(site("b.example", at: t0 + 60), clock: warsaw)
        s.record(site("b.example", at: t0 + 120), clock: warsaw)
        var r = s.report(days: 7, at: t0 + 600, configuration: config, clock: warsaw)
        for i in r.daily.indices {
            r.daily[i].sites = nil
            r.daily[i].apps = nil
        }
        let point = StatsChart.daily(r, calendar: cal)[0]
        #expect(StatsChart.detail(point, in: r, calendar: cal).sites.map(\.name) == ["b.example", "a.example"])
    }

    @Test func aReportCarriesAtMostTheTopSitesOfADay() throws {
        var s = BlockStats()
        let config = Configuration(blocks: [Block(id: adult, name: "Adult websites")])
        for i in 0..<(StatsReport.DayTotals.topLimit + 3) {
            s.record(site("s\(i).example", at: t0 + Double(i) * 60), clock: warsaw)
        }
        let r = s.report(days: 1, at: t0 + 3600, configuration: config, clock: warsaw)
        #expect(r.daily[0].sites?.count == StatsReport.DayTotals.topLimit)
        #expect(try JSONDecoder().decode(StatsReport.self, from: JSONEncoder().encode(r)) == r)
        // A report from a daemon without the field decodes without it.
        var old = r
        old.daily[0].sites = nil
        old.daily[0].apps = nil
        #expect(try JSONDecoder().decode(StatsReport.self, from: JSONEncoder().encode(old)).daily[0].sites == nil)
    }
}

extension StopGroupsTests {
    @Test func groupsStopsAndTooltipsReadAsText() {
        let names = [adult: "Adult websites"]
        let time: (Date) -> String = { _ in "17:31" }
        let appName: (String) -> String = { $0 == "com.example.browser" ? "Browser" : $0 }
        let run = StopGroups.runs(stops: [site("a.example", at: t0 + 20), site("b.example", at: t0 + 10, browser: nil),
                                          site("a.example", at: t0)])[0]
        #expect(StatsText.group(run, names: names, time: time) == "Adult websites · 3 · 17:31")
        let closes = StopGroups.runs(stops: [], closes: [closed(at: t0)])[0]
        #expect(StatsText.group(closes, names: names, time: time) == "Browser closed: couldn't read it · 1 · 17:31")
        let other = StopGroups.runs(stops: [site("a.example", at: t0, block: UUID())])[0]
        #expect(StatsText.group(other, names: names, time: time) == "deleted block · 1 · 17:31")

        #expect(run.stops.map { StatsText.stop($0, appName: appName) } == ["a.example · Browser", "b.example", "a.example · Browser"])
        #expect(StatsText.stop(app("com.example.game", at: t0), appName: appName) == "com.example.game")
        #expect(StatsText.stop(closed(at: t0), appName: appName) == "Browser")

        let d = StatsChart.Detail(block: adult, label: "Adult websites", stops: 7,
                                  sites: [.init(name: "a.example", count: 3), .init(name: "b.example", count: 2)],
                                  apps: [.init(name: "com.example.browser", count: 1)])
        #expect(StatsText.detail(d, appName: appName)
            == ["Adult websites · 7 stops", "Sites: a.example 3, b.example 2", "Apps: Browser 1"])
        let one = StatsChart.Detail(block: adult, label: "Adult websites", stops: 1, sites: [], apps: [])
        #expect(StatsText.detail(one, appName: appName) == ["Adult websites · 1 stop"])
    }
}
