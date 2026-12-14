import Foundation
import Testing
@testable import CornCore

/// Statistics say why a stop happened and where: a browser closed because it couldn't be read is not an
/// attempt, a site stop names its browser, and the moment an allowance ran out is kept.
@Suite struct StopReasonTests {
    let t0 = local(2026, 12, 1, 18, 0)  // Tuesday
    let video = UUID()
    let games = UUID()
    let fox = "com.example.fox"

    /// A path rule (needs to see URLs) with a 5-minute allowance in the evening, and an app block.
    var configuration: Configuration {
        Configuration(blocks: [
            Block(id: video, name: "Video", mode: .scheduled, web: ["video.example/shorts"],
                  segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60, breakRule: .allowance(minutes: 5, reset: .segment))]),
            Block(id: games, name: "Games", apps: [.bundle(id: "com.example.game", path: "/Applications/Game.app")]),
        ])
    }

    func controller(stats: BlockStats = BlockStats()) -> DaemonController {
        DaemonController(state: DaemonState(configuration: configuration), engine: LockEngine(clock: warsaw),
                         lastUsageReport: t0, stats: stats)
    }

    var period: AllowancePeriod { AllowancePeriod(blockID: video, reset: .segment, start: local(2026, 12, 1, 17, 0)) }

    func report(_ c: inout DaemonController, at date: Date, seconds: TimeInterval = 0, stops: [StopEvent]? = nil) {
        guard case .snapshot = c.handle(.reportUsage(UsageReport(seconds: seconds > 0 ? [period: seconds] : [:], at: date,
                                                                 stops: stops)), at: date)
        else { Issue.record("a report is answered with a snapshot"); return }
    }

    func stats(_ c: inout DaemonController, at date: Date, days: Int = 1) -> StatsReport? {
        guard case let .stats(r) = c.handle(.stats(days: days), at: date) else { Issue.record("stats"); return nil }
        return r
    }

    // MARK: Closed browsers

    @Test func anUnreadableBrowserTheAgentClosesIsABrowserCloseNotAStop() throws {
        // The allowance is used up, so the path rule blocks and needs to see URLs.
        let policy = EffectivePolicy(configuration: configuration, at: t0, usage: [period: 300], clock: warsaw)
        let browser = RunningProcess(pid: 42, name: "Fox", identity: AppIdentity(bundleID: fox, path: "/Applications/Fox.app"),
                                     browser: .unavailable("no tab URL in its scripting dictionary"))
        let game = RunningProcess(pid: 43, name: "Game",
                                  identity: AppIdentity(bundleID: "com.example.game", path: "/Applications/Game.app"),
                                  browser: nil)
        let orders = ClosePlanner.orders(for: [browser, game], policy: policy)
        let stops = orders.compactMap { o in
            [browser, game].first { $0.pid == o.pid }.flatMap { o.stop(identity: $0.identity, policy: policy, at: t0 + 1) }
        }
        #expect(stops.map(\.kind) == [.browserClosed, .app])
        #expect(stops.first?.target == fox && stops.first?.reason == .unreadable && stops.first?.block == video)

        // On the wire closed browsers travel apart from the stops, so a daemon that doesn't know them reads the rest.
        let wire = UsageReport(seconds: [:], at: t0 + 2, stops: stops)
        #expect(wire.stops?.map(\.kind) == [.app] && wire.browserCloses?.map(\.kind) == [.browserClosed])
        let json = String(decoding: try DaemonWire.encode(DaemonRequest.reportUsage(wire)), as: UTF8.self)
        #expect(!json.contains("\"stops\":[{\"block\":\"\(video.uuidString)\""))

        var c = controller()
        report(&c, at: t0 + 2, stops: stops)
        let r = try #require(stats(&c, at: t0 + 3))
        let v = try #require(r.blocks.first { $0.block == video })
        #expect(v.stops == 0 && v.apps.isEmpty && v.hours.allSatisfy { $0 == 0 })
        #expect(r.blocks.first { $0.block == games }?.stops == 1)
        #expect(r.recent.map(\.kind) == [.app])
        #expect(r.browserCloses?.map(\.target) == [fox])
        let day = try #require(r.daily.first { $0.block == video })
        #expect(day.siteStops + day.appStops == 0 && day.browserCloses == 1 && day.closedBrowsers == [fox: 1])
        #expect(StatsChart.daily(r, calendar: warsaw.calendar).allSatisfy { $0.block != video })
        #expect(StatsChart.hourly(r).allSatisfy { $0.block != video })
        let text = StatsText.lines(r).joined(separator: "\n")
        #expect(text.contains("Video: 0 stops (0 sites, 0 apps)"))
        #expect(text.contains("Video: Browser closed: couldn't read it · 1 (\(fox) 1)"))
        #expect(!text.contains("app \(fox)"))
    }

    @Test func aBrowserTheBackstopClosesWhileTheAgentIsSilentIsABrowserClose() throws {
        let c0 = controller()
        let silent = t0 + Metering.silenceLimit + 1
        let policy = c0.policy(at: silent)
        let browsers = try #require(BrowserBackstop(agentSilent: true, policy: policy, reportedIDs: []))
        let backstop = ProcessBackstop(protected: ProtectedProcesses(ownPID: 400, ownPaths: []))
        let ids = ["/Applications/Fox.app": fox, "/Applications/Game.app": "com.example.game"]
        let browser = ProcessEntry(pid: 10, uid: 501, path: "/Applications/Fox.app/Contents/MacOS/fox")
        let game = ProcessEntry(pid: 11, uid: 501, path: "/Applications/Game.app/Contents/MacOS/game")
        let other = ProcessEntry(pid: 12, uid: 501, path: "/Applications/Notes.app/Contents/MacOS/Notes")
        func stop(_ p: ProcessEntry) -> StopEvent? {
            backstop.stop(for: p, policy: policy, browsers: browsers, bundleID: { ids[$0] },
                          engine: { $0 == "/Applications/Fox.app" ? .gecko : nil }, at: silent)
        }
        let closed = try #require(stop(browser))
        #expect(closed.kind == .browserClosed && closed.reason == .agentSilent && closed.target == fox && closed.block == video)
        #expect(stop(game)?.kind == .app && stop(game)?.block == games)
        #expect(stop(other) == nil)
        // Without the browser backstop in force a browser is not caught at all.
        #expect(backstop.stop(for: browser, policy: policy, bundleID: { ids[$0] }, at: silent) == nil)

        var c = c0
        let counted = (c.recordStop(closed), c.recordStop(try #require(stop(game))))
        #expect(counted == (true, true))
        let r = try #require(stats(&c, at: silent + 1))
        #expect(r.blocks.first { $0.block == video }?.stops == 0)
        #expect(r.blocks.first { $0.block == games }?.stops == 1)
        #expect(r.daily.first { $0.block == video }?.browserCloses == 1)
        #expect(r.browserCloses?.first?.reason == .agentSilent)
    }

    @Test func closedBrowsersSurviveARestartApartFromTheStops() throws {
        var s = BlockStats()
        s.record(.browserClosed(bundleID: fox, path: "/Applications/Fox.app", block: video, reason: .unreadable, at: t0), clock: warsaw)
        s.record(StopEvent(at: t0 + 1, block: games, kind: .app, target: "com.example.game"), clock: warsaw)
        // A repeat of the same close within the window is the same one.
        let repeated = s.record(.browserClosed(bundleID: fox, path: "", block: video, reason: .unreadable, at: t0 + 2), clock: warsaw)
        #expect(!repeated)
        let data = try JSONEncoder().encode(s)
        let back = try JSONDecoder().decode(BlockStats.self, from: data)
        #expect(back == s && back.closes.count == 1 && back.recent.count == 1)

        // A daemon that doesn't know closed browsers still reads its stops: they're not in `recent`.
        struct OldStop: Decodable { enum Kind: String, Decodable { case site, app }; var kind: Kind }
        struct OldStats: Decodable { var recent: [OldStop] }
        #expect(try JSONDecoder().decode(OldStats.self, from: data).recent.map(\.kind) == [.app])
    }

    // MARK: Compatibility

    @Test func oldAndNewReportsAndStatsStillDecode() throws {
        var c = controller()
        report(&c, at: t0 + 1, stops: [.browserClosed(bundleID: fox, path: "", block: video, reason: .unreadable, at: t0),
                                       StopEvent.site("https://video.example/shorts/1", block: video, at: t0, browser: fox)!])
        let r = try #require(stats(&c, at: t0 + 2))
        let data = try DaemonWire.encode(r)

        // An app that knows neither closed browsers nor browsers of site stops reads the report.
        struct OldStop: Decodable { enum Kind: String, Decodable { case site, app }; var kind: Kind; var target: String }
        struct OldDay: Decodable { var day: String; var siteStops: Int; var appStops: Int; var allowanceSeconds: Double }
        struct OldReport: Decodable { var recent: [OldStop]; var daily: [OldDay] }
        let old = try DaemonWire.decode(OldReport.self, from: data)
        #expect(old.recent.map(\.target) == ["video.example"] && old.daily.first?.siteStops == 1)

        // A report of an old daemon (no closes, no browser) reads; an unknown kind is left out, not fatal.
        var json = try #require(String(data: data, encoding: .utf8))
        json = json.replacingOccurrences(of: "\"kind\":\"site\"", with: "\"kind\":\"somethingNew\"")
        let newer = try DaemonWire.decode(StatsReport.self, from: Data(json.utf8))
        #expect(newer.recent.isEmpty && newer.browserCloses?.count == 1)
        let oldDay = #"{"day":"2026-12-01","block":"\#(video.uuidString)","siteStops":1,"appStops":0,"allowanceSeconds":0,"hours":[],"sites":{},"apps":{}}"#
        let day = try JSONDecoder().decode(DayStats.self, from: Data(oldDay.utf8))
        #expect(day.browserCloses == nil && day.allowanceUsedUpAt == nil)
        let oldStats = #"{"days":[\#(oldDay)],"recent":[{"at":0,"block":"\#(video.uuidString)","kind":"site","target":"video.example"}],"seen":[]}"#
        let stats = try JSONDecoder().decode(BlockStats.self, from: Data(oldStats.utf8))
        #expect(stats.recent.first?.browser == nil && stats.closes.isEmpty)
    }

    // MARK: Site stops and their browser

    @Test func aSiteStopCarriesItsBrowser() throws {
        let stop = try #require(StopEvent.site("https://www.video.example/shorts/abc?x=1", block: video, at: t0, tab: "1/1/1", browser: fox))
        #expect(stop.target == "video.example" && stop.browser == fox)
        #expect(StopEvent.site("https://video.example/", block: video, at: t0, browser: "")?.browser == nil)

        var c = controller()
        report(&c, at: t0 + 1, stops: [stop])
        let r = try #require(stats(&c, at: t0 + 2))
        #expect(r.recent.first?.browser == fox && r.recent.first?.tab == nil)
        #expect(StatsText.lines(r).joined(separator: "\n").contains("Video  site video.example · \(fox)"))
        // Only the bundle ID and domain are kept.
        let text = String(decoding: try JSONEncoder().encode(c.stats), as: UTF8.self)
        #expect(!text.contains("abc") && !text.contains("http"))
    }

    // MARK: Allowance used up

    @Test func theMomentAnAllowanceRanOutIsRecordedOnceADayAndSurvivesARestart() throws {
        var c = controller()
        report(&c, at: t0 + 120, seconds: 120)
        #expect(c.stats.days.first { $0.block == video }?.allowanceUsedUpAt == nil)
        report(&c, at: t0 + 300, seconds: 200)  // 300 s of 5 min: used up now
        #expect(c.stats.days.first { $0.block == video }?.allowanceUsedUpAt == t0 + 300)
        report(&c, at: t0 + 310, seconds: 10)  // nothing more counts
        #expect(c.stats.days.first { $0.block == video }?.allowanceUsedUpAt == t0 + 300)

        // A restart keeps it, and it is noted once a day per block.
        let saved = try JSONDecoder().decode(BlockStats.self, from: JSONEncoder().encode(c.stats))
        var restarted = controller(stats: saved)
        #expect(restarted.stats.days.first { $0.block == video }?.allowanceUsedUpAt == t0 + 300)
        var s = restarted.stats
        let sameDay = s.allowanceUsedUp(block: video, at: t0 + 3600, clock: warsaw)
        let nextDay = s.allowanceUsedUp(block: video, at: t0 + 24 * 3600, clock: warsaw)
        #expect(!sameDay && nextDay)

        let r = try #require(stats(&restarted, at: t0 + 400))
        #expect(r.daily.first { $0.block == video }?.allowanceUsedUpAt == t0 + 300)
        #expect(r.daily.first { $0.block == games }?.allowanceUsedUpAt == nil)
        let text = StatsText.lines(r).joined(separator: "\n")
        #expect(text.contains("Video: 0 stops · allowance used 5 min, \(StatsText.allowanceUsedUp(t0 + 300))"))
    }

    /// Less than a second left blocks (`EffectivePolicy`), so it is also when the allowance ran out: the meter
    /// adds nothing once it blocks, so a stricter test would never note it.
    @Test func anAllowanceWithLessThanASecondLeftIsUsedUp() throws {
        var c = controller()
        report(&c, at: t0 + 120, seconds: 120)
        report(&c, at: t0 + 299, seconds: 178.9)  // 298.9 s: 1.1 s left, still metering
        #expect(c.stats.days.first { $0.block == video }?.allowanceUsedUpAt == nil)
        report(&c, at: t0 + 300, seconds: 0.6)  // 299.5 s: blocking
        #expect(c.status(at: t0 + 300).blocks.first { $0.id == video }?.activity == .allowanceUsedUp)
        #expect(c.stats.days.first { $0.block == video }?.allowanceUsedUpAt == t0 + 300)
    }

    /// A report across midnight that fills yesterday's daily allowance notes it on yesterday, so today's own
    /// moment is still noted when it comes.
    @Test func anAllowanceFilledByAReportAcrossMidnightIsNotedOnItsOwnDay() throws {
        let daily = Block(name: "Day", web: ["x.example"], continuousBreak: .allowance(minutes: 5, reset: .day))
        let midnight = local(2026, 12, 2, 0, 0)
        let old = try #require(daily.allowancePeriod(at: midnight - 1, clock: warsaw)).period
        let new = try #require(daily.allowancePeriod(at: midnight, clock: warsaw)).period
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [daily]), usage: [old: 299]),
                                 engine: LockEngine(clock: warsaw), lastUsageReport: midnight - 2)
        _ = c.handle(.reportUsage(UsageReport(seconds: [old: 2, new: 1], at: midnight + 3)), at: midnight + 3)
        #expect(c.state.usage == [old: 300, new: 1])
        func usedUp(_ date: Date) -> Date? {
            c.stats.days.first { $0.block == daily.id && $0.day == BlockStats.day(date, clock: warsaw) }?.allowanceUsedUpAt
        }
        #expect(usedUp(midnight - 1).map { BlockStats.day($0, clock: warsaw) } == BlockStats.day(midnight - 1, clock: warsaw))
        #expect(usedUp(midnight) == nil)
        // Today's allowance running out later is noted at its own time.
        let evening = local(2026, 12, 2, 20, 0)
        _ = c.handle(.reportUsage(UsageReport(seconds: [new: 299], at: evening)), at: evening)
        #expect(usedUp(midnight) == evening)
    }

    @Test func allowanceUseBelowTheLimitIsNotUsedUp() {
        var c = controller()
        report(&c, at: t0 + 299, seconds: 299)
        #expect(c.stats.days.first { $0.block == video }?.allowanceSeconds == 299)
        #expect(c.stats.days.allSatisfy { $0.allowanceUsedUpAt == nil })
    }
}
