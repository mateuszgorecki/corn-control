import CornCore
@testable import CornWindow
import Foundation
import Testing

/// A synthetic report: two blocks, stops today and two days ago, one deleted block's numbers.
enum StatsFixture {
    static let focus = UUID(uuidString: "5A000000-0000-4000-8000-000000000001")!
    static let games = UUID(uuidString: "5A000000-0000-4000-8000-000000000002")!

    static func report(days: Int) -> StatsReport {
        let clock = WeekClock(calendar: Fixture.utc)
        let now = Fixture.t0
        let today = Fixture.utc.startOfDay(for: now)
        var s = BlockStats()
        let config = Configuration(blocks: [Block(id: focus, name: "Focus"), Block(id: games, name: "Games")])
        for (offset, minutes, block, kind, target) in [
            (0.0, 60.0, focus, StopEvent.Kind.site, "news.test"), (0, 65, focus, .site, "news.test"), (0, 70, focus, .site, "video.test"),
            (0, 125, games, .app, "/usr/bin/game"), (-2 * 86400, 600, focus, .site, "news.test"),
        ] {
            _ = s.record(StopEvent(at: today + offset + minutes * 60, block: block, kind: kind, target: target, browser: kind == .site ? "firefox" : nil),
                         clock: clock)
        }
        return s.report(days: days, at: now, configuration: config, clock: clock)
    }
}

@Suite struct StatsPageTests {
    let time: @Sendable (Date) -> String = { d in
        let c = Fixture.utc.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour!, c.minute!)
    }

    @Test func theSessionShowsOnlyTheSpanChosenAndSaysWhyThereIsNone() {
        var s = StatsSession()
        #expect(s.request == .stats(days: 7) && s.shown == nil)
        s.answered(.reply(.stats(StatsFixture.report(days: 7))), days: 7)
        #expect(s.shown?.days == 7)
        s.period = .today
        #expect(s.request == .stats(days: 1) && s.shown == nil)
        s.answered(.reply(.failed("bad request: unknown case")), days: 1)
        #expect(s.problem == "This corn-controld keeps no statistics; update corn-control." && s.shown == nil)
        s.answered(.unreachable("gone"), days: 1)
        #expect(s.problem == "Statistics can't be loaded: gone")
        s.answered(.reply(.stats(StatsFixture.report(days: 1))), days: 1)
        #expect(s.problem == nil && s.shown?.days == 1)
        #expect(StatsPeriod.allCases.map(\.title) == ["Today", "7 days", "30 days"])
    }

    @Test func theDailyChartHasABarForEveryDayWithItsValuesAsText() {
        let r = StatsFixture.report(days: 7)
        let bars = StatsBars.daily(r, calendar: Fixture.utc)
        #expect(bars.bars.count == 7)
        #expect(bars.bars.map(\.total) == [0, 0, 0, 0, 1, 0, 4])
        #expect(bars.bars[6].name == "Fri 15 Jan" && bars.bars[6].axis == "15 Jan")
        #expect(bars.lines == ["Wed 13 Jan: 1 stop (Focus 1)", "Fri 15 Jan: 4 stops (Focus 3, Games 1)"])
        #expect(bars.bars[0].text == "Sat 9 Jan: no stops")
        #expect(bars.top == 4 && bars.ticks == [0, 1, 2, 3, 4])
        // The segments stack bottom first, each in its block's series.
        #expect(bars.bars[6].segments.map(\.series) == [0, 1])
        #expect(bars.segment(bar: 6, value: 3.5)?.point.label == "Games")
        #expect(bars.segment(bar: 6, value: 0.5)?.point.label == "Focus")
        #expect(bars.segment(bar: 6, value: 4.5) == nil && bars.segment(bar: 0, value: 0) == nil && bars.segment(bar: 99, value: 0) == nil)
        // 30 days: every fifth day is labelled.
        let month = StatsBars.daily(StatsFixture.report(days: 30), calendar: Fixture.utc)
        #expect(month.bars.count == 30 && month.bars.filter { !$0.axis.isEmpty }.count == 6)
    }

    @Test func theHourlyChartHas24Bars() {
        let bars = StatsBars.hourly(StatsFixture.report(days: 1))
        #expect(bars.bars.count == 24 && bars.bars[1].total == 3 && bars.bars[2].total == 1)
        #expect(bars.bars[1].name == "01:00–01:59" && bars.bars[3].axis == "03" && bars.bars[1].axis == "")
        #expect(bars.lines == ["01:00–01:59: 3 stops (Focus 3)", "02:00–02:59: 1 stop (Games 1)"])
        #expect(StatsBars.step(0) == 1 && StatsBars.step(4) == 1 && StatsBars.step(5) == 2 && StatsBars.step(9) == 5 && StatsBars.step(170) == 50)
    }

    @Test func theContentNamesBlocksStopsAndTooltips() {
        let r = StatsFixture.report(days: 1)
        let content = StatsContent(r, calendar: Fixture.utc, time: time)
        #expect(content.empty == nil)
        #expect(content.legend.map(\.label) == ["Focus", "Games"] && content.legend.map(\.series) == [0, 1])
        #expect(content.blocks.map(\.summary) == ["3 stops · 3 sites · 0 apps", "1 stop · 0 sites · 1 app"])
        #expect(content.blocks[0].details == ["Top sites: news.test 2, video.test 1"])
        #expect(content.blocks[1].details == ["Top apps: /usr/bin/game 1"])
        let sections = content.stopSections
        #expect(sections.map(\.title) == ["Today's stops"])
        #expect(sections[0].groups.map { content.groupLine($0) } == ["Games · 1 · 02:05", "Focus · 3 · 01:10"])
        #expect(content.stopLines(sections[0].groups[1]) == ["01:10  video.test · firefox", "01:05  news.test · firefox", "01:00  news.test · firefox"])
        let bars = StatsBars.hourly(r)
        let seg = bars.segment(bar: 1, value: 1)!
        #expect(content.tooltip(seg, bar: bars.bars[1]) == "Focus · 3 stops\n01:00–01:59\nSites: news.test 2, video.test 1")
        let week = StatsContent(StatsFixture.report(days: 7), calendar: Fixture.utc, time: time)
        #expect(week.stopSections.map(\.title) == ["Friday 15 January · 4 stops", "Wednesday 13 January · 1 stop"])
        #expect(week.olderNote == nil)
    }

    @Test func anEmptySpanSaysSo() {
        let empty = StatsReport(at: Fixture.t0, days: 30, blocks: [StatsReport.BlockTotals(block: UUID(), name: "Idle")], daily: [], recent: [])
        #expect(StatsContent(empty).empty == "No stopped attempts in the last 30 days.")
        #expect(StatsContent(empty).legend.isEmpty)
    }

    @Test func seriesDifferInColourAndPattern() {
        #expect(StatsSeries.pattern(0) != StatsSeries.pattern(1))
        #expect(StatsSeries.pattern(0) == StatsSeries.pattern(StatsSeries.Pattern.allCases.count))
        let a = StatsSeries.color(12), b = StatsSeries.color(13)
        #expect(a.red != b.red || a.green != b.green || a.blue != b.blue)
        #expect([a.red, a.green, a.blue, b.red, b.green, b.blue].allSatisfy { (0 ... 1).contains($0) })
    }
}
