import Foundation
import Testing
@testable import CornCore

@Suite struct StatsTests {
    let t0 = local(2026, 12, 1, 18, 0)  // Tuesday
    let video = UUID()
    let games = UUID()

    func site(_ host: String, at date: Date, block: UUID? = nil) -> StopEvent {
        StopEvent(at: date, block: block ?? video, kind: .site, target: host)
    }

    func app(_ id: String, at date: Date) -> StopEvent {
        StopEvent(at: date, block: games, kind: .app, target: id)
    }

    /// The value of a mutating call, so `#expect` doesn't see the mutation.
    func did(_ value: Bool) -> Bool { value }

    // MARK: Events

    @Test func aSiteStopKeepsOnlyTheDomain() {
        let e = StopEvent.site("https://www.Video.example/watch?v=secret#t=1", block: video, at: t0)
        #expect(e?.target == "video.example")
        #expect(StopEvent.site("file:///Users/someone/page.html", block: video, at: t0) == nil)
        #expect(StopEvent.app(bundleID: nil, path: "/usr/local/bin/game", block: games, at: t0).target == "game")
        #expect(StopEvent.app(bundleID: "com.example.game", path: "/Applications/Game.app", block: games, at: t0).target
            == "com.example.game")
    }

    // MARK: Dedup

    @Test func repeatedHitsOfOneTabCountOnceWithinAFixedWindow() {
        var s = BlockStats()
        func hit(_ host: String, _ dt: TimeInterval, tab: String, block: UUID? = nil) -> Bool {
            var e = site(host, at: t0 + dt, block: block)
            e.tab = tab
            return s.record(e, clock: warsaw)
        }
        #expect(hit("video.example", 0, tab: "1/1/1"))
        // A tab that reloads the page within the window is the same attempt.
        #expect(!hit("video.example", 4, tab: "1/1/1"))
        #expect(!hit("video.example", 9, tab: "1/1/1"))
        // The window doesn't stretch with each hit: past it the same tab makes a new attempt.
        #expect(hit("video.example", 10, tab: "1/1/1"))
        #expect(!hit("video.example", 15, tab: "1/1/1"))
        // Two tabs sent away from the same domain in one scan are two attempts.
        #expect(hit("video.example", 15, tab: "1/1/2"))
        // Another domain or block in the same tab is its own attempt.
        #expect(hit("other.example", 16, tab: "1/1/1"))
        #expect(hit("video.example", 16, tab: "1/1/1", block: games))
        #expect(s.days.map(\.siteStops).reduce(0, +) == 5)
        // The tab's name is never stored.
        #expect(s.recent.allSatisfy { $0.tab == nil })
    }

    @Test func aStopSeenBeforeNeverCountsAgainEvenAfterARestart() throws {
        var s = BlockStats()
        let stop = site("video.example", at: t0)
        #expect(did(s.record(stop, clock: warsaw)))
        // The report was saved but its reply lost: the agent sends the stop again, long after the window.
        var again = stop
        again.at = t0 + 600
        #expect(!did(s.record(again, clock: warsaw)))
        // The daemon restarted from stats.json meanwhile: the ID is still known.
        var loaded = try JSONDecoder().decode(BlockStats.self, from: JSONEncoder().encode(s))
        #expect(!did(loaded.record(again, clock: warsaw)))
        #expect(did(loaded.record(site("video.example", at: t0 + 600), clock: warsaw)))
        #expect(loaded.days[0].siteStops == 2)
    }

    // MARK: Aggregation

    @Test func stopsAddUpPerDayBlockKindHourAndTarget() {
        var s = BlockStats()
        s.record(site("video.example", at: t0), clock: warsaw)
        s.record(site("video.example", at: t0 + 60), clock: warsaw)
        s.record(site("clips.example", at: t0 + 120), clock: warsaw)
        s.record(app("com.example.game", at: local(2026, 12, 1, 9, 30)), clock: warsaw)
        s.record(site("video.example", at: local(2026, 12, 2, 0, 5)), clock: warsaw)
        s.addAllowance(90, block: video, at: t0, clock: warsaw)
        s.addAllowance(30, block: video, at: t0 + 600, clock: warsaw)

        let tuesday = s.days.first { $0.day == "2026-12-01" && $0.block == video }
        #expect(tuesday?.siteStops == 3 && tuesday?.appStops == 0)
        #expect(tuesday?.sites == ["video.example": 2, "clips.example": 1])
        #expect(tuesday?.hours[18] == 3)
        #expect(tuesday?.allowanceSeconds == 120)
        let game = s.days.first { $0.block == games }
        #expect(game?.appStops == 1 && game?.apps == ["com.example.game": 1] && game?.hours[9] == 1)
        // Days are local days of the clock: five past midnight is Wednesday.
        #expect(s.days.contains { $0.day == "2026-12-02" && $0.siteStops == 1 })
        #expect(s.days.map(\.day) == s.days.map(\.day).sorted())
    }

    @Test func aTargetStoppedOftenRanksEvenPastTheNameLimit() {
        var s = BlockStats()
        for i in 0..<(BlockStats.maxTargets + 5) {
            s.record(site("site\(i).example", at: t0 + Double(i)), clock: warsaw)
        }
        // A name first seen once the day's list is full, and then stopped most often.
        for i in 0..<3 { s.record(site("late.example", at: t0 + 2000 + Double(i) * 20), clock: warsaw) }
        let day = s.days[0]
        #expect(day.siteStops == BlockStats.maxTargets + 8)
        #expect(day.sites.count == BlockStats.maxTargets)
        let config = Configuration(blocks: [Block(id: video, name: "Video", web: ["video.example"])])
        let top = s.report(days: 1, at: t0 + 3000, configuration: config, clock: warsaw).blocks[0].topSites(1)
        #expect(top.first?.name == "late.example")
    }

    @Test func recentStopsStayInTimeOrderAndTheOldestGoFirst() {
        var s = BlockStats()
        // The backstop's stop arrives at once, the agent's older one with its next report.
        s.record(app("com.example.game", at: t0 + 2), clock: warsaw)
        s.record(site("video.example", at: t0 + 1), clock: warsaw)
        #expect(s.recent.map(\.at) == [t0 + 1, t0 + 2])
        let config = Configuration(blocks: [Block(id: video, name: "Video"), Block(id: games, name: "Games")])
        #expect(s.report(days: 1, at: t0 + 5, configuration: config, clock: warsaw).recent.map(\.at) == [t0 + 2, t0 + 1])
        // A full ring drops the oldest by time, not the first received.
        for i in 0..<(BlockStats.recentLimit - 2) {
            s.record(site("s\(i).example", at: t0 + 100 + Double(i)), clock: warsaw)
        }
        s.record(site("late.example", at: t0 + 1.5), clock: warsaw)
        #expect(s.recent.count == BlockStats.recentLimit)
        #expect(s.recent.first?.at == t0 + 1.5)
        #expect(s.recent.contains { $0.target == "com.example.game" })
        #expect(!s.recent.contains { $0.target == "video.example" })
    }

    @Test func theRecentRingKeepsTheNewest() {
        var s = BlockStats()
        for i in 0..<(BlockStats.recentLimit + 3) {
            s.record(site("site\(i).example", at: t0 + Double(i)), clock: warsaw)
        }
        #expect(s.recent.count == BlockStats.recentLimit)
        #expect(s.recent.first?.target == "site3.example")
        #expect(s.recent.last?.target == "site\(BlockStats.recentLimit + 2).example")
    }

    // MARK: Pruning

    @Test func pruningKeepsNinetyDaysCountingToday() {
        var s = BlockStats()
        let today = local(2026, 12, 1, 12, 0)
        let oldest = local(2026, 9, 3, 23, 0)  // 89 days before today: still in
        let gone = local(2026, 9, 2, 23, 0)  // 90 days before: out
        s.record(site("old.example", at: gone), clock: warsaw)
        s.record(site("kept.example", at: oldest), clock: warsaw)
        s.record(site("today.example", at: today), clock: warsaw)
        s.addAllowance(60, block: games, at: gone, clock: warsaw)

        #expect(did(s.prune(at: today, clock: warsaw)))
        #expect(s.days.map(\.day) == ["2026-09-03", "2026-12-01"])
        #expect(s.recent.map(\.target) == ["kept.example", "today.example"])
        #expect(!did(s.prune(at: today, clock: warsaw)))
    }

    // MARK: Report

    @Test func theReportCoversTheSpanAndNamesTheBlocks() {
        var s = BlockStats()
        let config = Configuration(blocks: [Block(id: video, name: "Video", web: ["video.example"]),
                                            Block(id: games, name: "Games")])
        let deleted = UUID()
        s.record(site("video.example", at: local(2026, 11, 20, 10, 0)), clock: warsaw)  // outside 7 days
        s.record(site("video.example", at: local(2026, 11, 26, 10, 0)), clock: warsaw)  // first of 7 days
        s.record(site("clips.example", at: t0), clock: warsaw)
        s.record(site("video.example", at: t0 + 60), clock: warsaw)
        s.record(StopEvent(at: t0 + 120, block: deleted, kind: .app, target: "com.example.old"), clock: warsaw)
        s.addAllowance(300, block: video, at: t0, clock: warsaw)

        let week = s.report(days: 7, at: t0 + 600, configuration: config, clock: warsaw)
        #expect(week.days == 7)
        #expect(week.blocks.map(\.name) == ["Video", "Games", "deleted block"])
        #expect(week.blocks[0].siteStops == 3 && week.blocks[0].allowanceSeconds == 300)
        #expect(week.blocks[0].topSites().map(\.name) == ["video.example", "clips.example"])
        #expect(week.blocks[1].stops == 0)
        #expect(week.blocks[2].appStops == 1)
        #expect(week.daily.map(\.day) == ["2026-11-26", "2026-12-01", "2026-12-01"])
        #expect(week.recent.map(\.target) == ["com.example.old", "video.example", "clips.example", "video.example"])

        let today = s.report(days: 1, at: t0 + 600, configuration: config, clock: warsaw)
        #expect(today.blocks[0].siteStops == 2 && today.recent.count == 3)
        #expect(today.blocks[0].hours[18] == 2)
    }

    @Test func theChartsStackBlocksPerDayAndHourInTheReportsOrder() {
        var s = BlockStats()
        let twin = UUID()
        let config = Configuration(blocks: [Block(id: video, name: "Video"), Block(id: games, name: "Games"),
                                            Block(id: twin, name: "Video")])
        s.record(site("video.example", at: local(2026, 11, 26, 10, 0)), clock: warsaw)
        s.record(app("com.example.game", at: t0), clock: warsaw)
        s.record(site("video.example", at: t0 + 60), clock: warsaw)
        s.record(site("clips.example", at: t0 + 120), clock: warsaw)
        s.record(StopEvent(at: t0 + 180, block: twin, kind: .site, target: "video.example"), clock: warsaw)
        s.addAllowance(300, block: games, at: local(2026, 11, 30, 9, 0), clock: warsaw)  // a day with no stops
        let r = s.report(days: 7, at: t0 + 600, configuration: config, clock: warsaw)
        let cal = warsaw.calendar

        // Two blocks named alike keep apart in the legend.
        #expect(StatsChart.labels(r).map(\.label) == ["Video", "Games", "Video (2)"])
        let daily = StatsChart.daily(r, calendar: cal)
        #expect(daily.map(\.label) == ["Video", "Video", "Games", "Video (2)"])
        #expect(daily.map(\.stops) == [1, 2, 1, 1])
        #expect(daily.map(\.day) == [local(2026, 11, 26, 0, 0), local(2026, 12, 1, 0, 0), local(2026, 12, 1, 0, 0),
                                     local(2026, 12, 1, 0, 0)])
        let hourly = StatsChart.hourly(r)
        #expect(hourly.map(\.hour) == [10, 18, 18, 18])
        #expect(hourly.map(\.label) == ["Video", "Video", "Games", "Video (2)"])
        #expect(hourly.map(\.stops) == [1, 2, 1, 1])
        #expect(StatsChart.span(r, calendar: cal) == local(2026, 11, 25, 0, 0)...local(2026, 12, 2, 0, 0))
        #expect(StatsChart.span(s.report(days: 1, at: t0, configuration: config, clock: warsaw), calendar: cal)
            == local(2026, 12, 1, 0, 0)...local(2026, 12, 2, 0, 0))
        #expect(StatsChart.day("2026-13", calendar: cal) == nil)
    }

    @Test func labelsStayUniqueEvenAgainstANumberedName() {
        let ids = (0..<4).map { _ in UUID() }
        let config = Configuration(blocks: [Block(id: ids[0], name: "Focus"), Block(id: ids[1], name: "Focus"),
                                            Block(id: ids[2], name: "Focus (2)"), Block(id: ids[3], name: "Focus")])
        let r = BlockStats().report(days: 7, at: t0, configuration: config, clock: warsaw)
        let labels = StatsChart.labels(r)
        #expect(labels.map(\.label) == ["Focus", "Focus (3)", "Focus (2)", "Focus (4)"])
        #expect(labels.map(\.block) == ids)
    }

    @Test func everyBlockKeepsASeriesAndAColorOfItsOwn() {
        // Eight blocks, all with stops: eight series by ID, none folded together.
        let ids = (0..<8).map { _ in UUID() }
        var s = BlockStats()
        for (i, id) in ids.enumerated() {
            s.record(StopEvent(at: t0 + Double(i), block: id, kind: .site, target: "s\(i).example"), clock: warsaw)
        }
        let config = Configuration(blocks: ids.enumerated().map { Block(id: $1, name: "Block \($0)") })
        let r = s.report(days: 1, at: t0 + 60, configuration: config, clock: warsaw)
        #expect(Set(StatsChart.daily(r, calendar: warsaw.calendar).map(\.block)) == Set(ids))
        #expect(Set(StatsChart.hourly(r).map(\.block)) == Set(ids))
        // Colors: the palette first, then generated hues, all different, far apart and stable by place.
        let colors = (0..<40).map { StatsChart.color(at: $0, paletteCount: 6) }
        #expect(Array(colors.prefix(6)) == (0..<6).map { StatsChart.SeriesColor.palette($0) })
        #expect(Set(colors).count == 40)
        let generated = colors.dropFirst(6).compactMap { c -> (Double, Double)? in
            if case let .generated(h, b) = c { return (h, b) } else { return nil }
        }
        #expect(generated.count == 34)
        for (i, a) in generated.enumerated() {
            for b in generated[(i + 1)...] where a.1 == b.1 {
                let d = abs(a.0 - b.0)
                #expect(min(d, 1 - d) > 0.01, "hues \(a.0) and \(b.0) at one brightness are too close")
            }
        }
        #expect(StatsChart.color(at: 7, paletteCount: 6) == colors[7])
    }

    @Test func theTextNamesCountsTopSitesAndRecentStops() {
        var s = BlockStats()
        let config = Configuration(blocks: [Block(id: video, name: "Video", web: ["video.example"])])
        s.record(site("video.example", at: t0), clock: warsaw)
        s.addAllowance(150, block: video, at: t0, clock: warsaw)
        let text = StatsText.lines(s.report(days: 7, at: t0, configuration: config, clock: warsaw)).joined(separator: "\n")
        #expect(text.contains("statistics for the last 7 days"))
        #expect(text.contains("Video: 1 stop (1 site, 0 apps) · allowance used 2 min"))
        #expect(text.contains("top sites: video.example 1"))
        #expect(text.contains("by hour: 18:00 1"))
        #expect(text.contains("2026-12-01  Video: 1 stop"))
        #expect(text.contains("Video  site video.example"))
    }

    // MARK: Daemon

    func controller() -> DaemonController {
        let config = Configuration(blocks: [
            Block(id: video, name: "Video", mode: .scheduled, web: ["video.example"],
                  segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60, breakRule: .allowance(minutes: 5, reset: .segment))]),
            Block(id: games, name: "Games", apps: [.bundle(id: "com.example.game", path: "/Applications/Game.app")]),
        ])
        return DaemonController(state: DaemonState(configuration: config), engine: LockEngine(clock: warsaw), lastUsageReport: t0)
    }

    var period: AllowancePeriod { AllowancePeriod(blockID: video, reset: .segment, start: local(2026, 12, 1, 17, 0)) }

    @Test func theDaemonCountsReportedStopsAndAllowanceUse() {
        var c = controller()
        let stops = [site("video.example", at: t0 + 3), app("com.example.game", at: t0 + 4),
                     StopEvent(at: t0 + 4, block: UUID(), kind: .site, target: "unknown.example"),
                     site("late.example", at: t0 + 60)]  // stamped ahead of the daemon: counts at its time
        guard case .snapshot = c.handle(.reportUsage(UsageReport(seconds: [period: 5], at: t0 + 5, stops: stops)), at: t0 + 5)
        else { Issue.record("a report is answered with a snapshot"); return }
        #expect(c.statsUnsaved)
        #expect(c.stats.recent.map(\.target) == ["video.example", "com.example.game", "late.example"])
        #expect(c.stats.recent.last?.at == t0 + 5)
        #expect(c.stats.days.first { $0.block == video }?.allowanceSeconds == 5)
        c.statsSaved()
        #expect(!c.statsUnsaved)

        // The backstop's own stop of the same app within the window is the same attempt.
        #expect(!did(c.recordStop(app("com.example.game", at: t0 + 6))))
        #expect(did(c.recordStop(app("com.example.game", at: t0 + 30))))

        guard case let .stats(report) = c.handle(.stats(days: 1), at: t0 + 40) else {
            Issue.record("stats are answered with a report"); return
        }
        #expect(report.blocks.map(\.stops) == [2, 2])
    }

    @Test func aReportThatCantBeSavedCountsNothingSoItsRetryCountsOnce() {
        var c = controller()
        var rng = SystemRandomNumberGenerator()
        let report = UsageReport(seconds: [period: 5], at: t0 + 5, stops: [site("video.example", at: t0 + 3)])
        struct DiskFull: Error {}
        let (failed, _) = c.handle(.reportUsage(report), at: t0 + 5, rng: &rng) { _ in throw DiskFull() }
        guard case .failed = failed else { Issue.record("a failed save fails the report"); return }
        #expect(c.stats == BlockStats() && !c.statsUnsaved)

        let (ok, changed) = c.handle(.reportUsage(UsageReport(seconds: [period: 5], at: t0 + 7, stops: report.stops)),
                                     at: t0 + 7, rng: &rng) { _ in }
        guard case .snapshot = ok, changed else { Issue.record("the retry is recorded"); return }
        #expect(c.stats.recent.count == 1)
        #expect(c.stats.days.first { $0.block == video }?.allowanceSeconds == 5)
    }

    @Test func aReportFromTheFutureCountsNoStops() {
        var c = controller()
        let report = UsageReport(seconds: [:], at: t0 + 60, stops: [site("video.example", at: t0 + 3)])
        guard case .failed = c.handle(.reportUsage(report), at: t0 + 5) else { Issue.record("refused"); return }
        #expect(c.stats.recent.isEmpty && !c.statsUnsaved)
    }

    @Test func pruningMarksTheStatsUnsaved() {
        var c = controller()
        c.recordStop(site("video.example", at: t0))
        c.statsSaved()
        #expect(!did(c.pruneStats(at: t0 + 3600)))
        #expect(did(c.pruneStats(at: t0 + 91 * 24 * 3600)))
        #expect(c.statsUnsaved && c.stats.days.isEmpty)
    }

    // MARK: Agent

    @Test func theAgentSendsItsStopsAndKeepsThemWhenTheReportFails() throws {
        var account = UsageAccount()
        account.noteStop(site("a.example", at: t0))
        _ = account.takeReport()
        #expect(account.stopsInFlight.map(\.target) == ["a.example"] && account.stops.isEmpty)
        account.noteStop(site("b.example", at: t0 + 1))
        account.reportFailed()
        #expect(account.stops.map(\.target) == ["a.example", "b.example"] && account.stopsInFlight.isEmpty)
        _ = account.takeReport()
        account.acknowledge(DaemonState())
        #expect(account.stops.isEmpty && account.stopsInFlight.isEmpty)
        #expect(!account.hasUnreported)

        for i in 0..<(UsageAccount.maxPendingStops + 2) { account.noteStop(site("s\(i).example", at: t0)) }
        #expect(account.stops.count == UsageAccount.maxPendingStops && account.stops.first?.target == "s2.example")
    }

    @Test func aStopNotedDuringTheUpdateFlushKeepsTheAgentRunning() {
        var account = UsageAccount()
        _ = account.takeReport()
        // A tab is sent away while the last report is on its way.
        account.noteStop(site("video.example", at: t0))
        account.acknowledge(DaemonState())
        #expect(account.hasUnreported)
        #expect(AgentUpdateExit.next(recorded: true, unreported: account.hasUnreported, attempt: 1) != .exit)
        _ = account.takeReport()
        #expect(account.hasUnreported)  // on its way
        account.acknowledge(DaemonState())
        #expect(AgentUpdateExit.next(recorded: true, unreported: account.hasUnreported, attempt: 2) == .exit)
    }

    // MARK: Scans

    var redirector: Redirector {
        let config = Configuration(blocks: [Block(id: video, name: "Video", web: ["video.example"])])
        let page = BlockPage(base: URL(string: "http://127.0.0.1:9/blocked.html")!)
        return Redirector(pages: [page], policy: EffectivePolicy(configuration: config, at: t0), settle: {})
    }

    @Test func aScanKeepsTheTabsSentAwayBeforeALaterTabFails() {
        let r = redirector
        let first = FakeTab(url: "https://video.example/a", accepts: { _ in true })
        let second = FakeTab(url: "https://video.example/b", accepts: { _ in true }, throwsOn: { _ in true },
                             error: TabFailure.timedOut("no answer"))
        var sweep = TabSweep()
        #expect(throws: TabFailure.self) {
            try r.sweep([(first, "1/1/1"), (second, "1/1/2")], first: 0, now: { t0 + 7 }, into: &sweep)
        }
        #expect(sweep.redirected.map(\.original) == ["https://video.example/a"])
        #expect(sweep.notes.map(\.description) == [#"video.example/a by rule "video.example" of "Video", tab 1/1/1"#])
        #expect(sweep.stops.map(\.target) == ["video.example"] && sweep.stops.first?.tab == "1/1/1")
        // The agent reports them as stops in the browser it scanned.
        #expect(sweep.stops(in: "com.example.fox").map(\.browser) == ["com.example.fox"])
        #expect(sweep.stops(in: nil).map(\.browser) == [nil] && sweep.stops(in: "").map(\.browser) == [nil])

        // A refusal ends the sweep the same way.
        let refusing = FakeTab(url: "https://video.example/c", accepts: { _ in false })
        var refused = TabSweep()
        try? r.sweep([(FakeTab(url: "https://video.example/a", accepts: { _ in true }), "1/1/1"), (refusing, "1/1/3")],
                     first: 0, now: { t0 }, into: &refused)
        #expect(refused.refused == "https://video.example/c" && refused.stops.count == 1)
    }

    @Test func aScanStampsTheBlockThatEnforcedItAndWhen() throws {
        // The scan runs on the policy it was handed, even if the block has ended by the time it reports.
        var times = [t0 + 3, t0 + 4].makeIterator()
        var sweep = TabSweep()
        try redirector.sweep([(FakeTab(url: "https://video.example/a", accepts: { _ in true }), "1/1/1"),
                              (FakeTab(url: "https://other.example/", accepts: { _ in true }), "1/1/2"),
                              (FakeTab(url: "https://video.example/b", accepts: { _ in true }), "1/1/3")],
                             first: 0, now: { times.next()! }, into: &sweep)
        #expect(sweep.stops.map(\.block) == [video, video])
        #expect(sweep.stops.map(\.at) == [t0 + 3, t0 + 4])
        #expect(sweep.stops.map(\.tab) == ["1/1/1", "1/1/3"])
    }

    // MARK: Wire and store

    @Test func reportsWithoutStopsStillDecode() throws {
        let old = try DaemonWire.encode(DaemonRequest.reportUsage(UsageReport(seconds: [:], at: t0)))
        #expect(!String(decoding: old, as: UTF8.self).contains("stops"))
        guard case let .reportUsage(r) = try DaemonWire.decode(DaemonRequest.self, from: old) else {
            Issue.record("decodes"); return
        }
        #expect(r.stops == nil)
        var c = controller()
        _ = c.handle(.reportUsage(r), at: t0 + 1)
        #expect(c.stats.recent.isEmpty)
    }

    @Test func theStoreKeepsStatsApartFromTheState() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-stats-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir)
        #expect(try store.loadStats() == BlockStats())
        var s = BlockStats()
        s.record(site("video.example", at: t0), clock: warsaw)
        s.addAllowance(42, block: video, at: t0, clock: warsaw)
        try store.saveStats(s)
        #expect(try store.loadStats() == s)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("state.json").path))
        let text = try String(contentsOf: dir.appendingPathComponent("stats.json"), encoding: .utf8)
        #expect(!text.contains("http"))
        try store.removeStats()
        #expect(try store.loadStats() == BlockStats())
        try store.removeStats()  // none left: nothing to do
    }
}
