import Foundation
import Testing
@testable import CornCore

@Suite struct AllowanceTests {
    let t0 = local(2026, 12, 1, 18, 0)  // Tuesday
    let engine = LockEngine(clock: warsaw, unlockedDuration: 15 * 60)

    /// Tuesday 17:00–23:00 with 5 minutes per segment.
    func evening(lock: Lock = .none, reset: AllowanceReset = .segment) -> Block {
        Block(name: "Video", mode: .scheduled, web: ["video.example"],
              segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60, breakRule: .allowance(minutes: 5, reset: reset))],
              lock: lock)
    }

    func controller(_ blocks: [Block], usage: UsageLedger = [:], reported: Date? = nil) -> DaemonController {
        DaemonController(state: DaemonState(configuration: Configuration(blocks: blocks), usage: usage), engine: engine,
                         lastUsageReport: reported ?? t0)
    }

    func report(_ seconds: [AllowancePeriod: TimeInterval], at date: Date) -> DaemonRequest {
        .reportUsage(UsageReport(seconds: seconds, at: date))
    }

    /// The period of an `evening()` block on Tuesday 1 December.
    func tonight(_ b: Block) -> AllowancePeriod {
        AllowancePeriod(blockID: b.id, reset: .segment, start: local(2026, 12, 1, 17, 0))
    }

    // MARK: Ledger arithmetic and caps

    @Test func reportsAddUpToTheWallClockSinceTheLastOne() {
        let video = evening()
        let other = Block(name: "Plain", web: ["plain.example"])
        var c = controller([video, other])
        let period = AllowancePeriod(blockID: video.id, reset: .segment, start: local(2026, 12, 1, 17, 0))

        guard case .snapshot = c.handle(report([tonight(video): 5, AllowancePeriod(blockID: other.id, reset: .day, start: local(2026, 12, 1, 0, 0)): 5], at: t0 + 5), at: t0 + 5) else {
            Issue.record("a report is answered with a snapshot"); return
        }
        #expect(c.state.usage == [period: 5])  // a block without an allowance takes nothing
        // Claims more than the 3 s since the last report: capped.
        _ = c.handle(report([tonight(video): 30], at: t0 + 8), at: t0 + 8)
        #expect(c.state.usage[period] == 8)
        // Negative, non-finite and future reports change nothing.
        _ = c.handle(report([tonight(video): -20], at: t0 + 13), at: t0 + 13)
        _ = c.handle(report([tonight(video): .infinity], at: t0 + 18), at: t0 + 18)
        _ = c.handle(report([tonight(video): 5], at: t0 + 3600), at: t0 + 23)
        _ = c.handle(report([tonight(video): .nan], at: t0 + 28), at: t0 + 28)
        #expect(c.state.usage[period] == 8)
        #expect(c.lastUsageReport == t0 + 28)
        // A clock that went back caps the next report to nothing.
        _ = c.handle(report([tonight(video): 5], at: t0 + 20), at: t0 + 20)
        #expect(c.state.usage[period] == 8)
    }

    @Test func useCountedBeforeAnUpdateRestartIsCredited() {
        let video = evening()
        var old = controller([video])
        _ = old.handle(report([tonight(video): 5], at: t0 + 5), at: t0 + 5)
        // The agent counts 4 more seconds; the daemon exits for an update at t0 + 9 and is back at t0 + 10.
        let exit = old.updateExitHeartbeat(at: t0 + 9)
        #expect(exit.updateExit == t0 + 9 && exit.meteredUntil == t0 + 5)
        let beat = Heartbeat.started(at: t0 + 10, saved: exit)
        var new = DaemonController(state: old.state, engine: engine, lastUsageReport: t0 + 10, heartbeat: beat)
        // The agent's report a second later carries all 4 seconds: all of them count, not just the 1 s since the start.
        _ = new.handle(report([tonight(video): 4], at: t0 + 11), at: t0 + 11)
        #expect(new.state.usage[tonight(video)] == 9)
        // Without the update handoff (a crash, or past the grace) the cap starts at the new start, as before.
        let crashed = Heartbeat.started(at: t0 + 10, saved: old.heartbeat(at: t0 + 9))
        #expect(crashed.meteredUntil == nil)
        var plain = DaemonController(state: old.state, engine: engine, lastUsageReport: t0 + 10, heartbeat: crashed)
        _ = plain.handle(report([tonight(video): 4], at: t0 + 11), at: t0 + 11)
        #expect(plain.state.usage[tonight(video)] == 6)
        let late = Heartbeat.started(at: t0 + 9 + Heartbeat.updateRestartGrace + 1, saved: exit)
        #expect(late.meteredUntil == nil)
        // A watermark from the future is never handed on.
        let ahead = Heartbeat(at: t0 + 9, updateExit: t0 + 9, meteredUntil: t0 + 60)
        #expect(Heartbeat.started(at: t0 + 10, saved: ahead).meteredUntil == nil)
    }

    @Test func aLongDrainBeforeAnUpdateExitIsNoOutageAndKeepsTheWatermark() throws {
        let video = evening()
        var old = controller([video])
        _ = old.handle(report([tonight(video): 5], at: t0 + 5), at: t0 + 5)
        // The binary is replaced at t0 + 9 and draining the guard takes 10 minutes (a pass installing the
        // resolver); launchd starts the new binary a second after the exit.
        var clock = t0 + 9
        var saved: Heartbeat?
        let outcome = UpdateHandoff.prepare(blocked: nil, drain: { clock += 600 }, now: { clock }, saves: [
            ("the heartbeat", { saved = old.updateExitHeartbeat(at: $0) }),
        ])
        #expect(outcome == .exit)
        let exit = try #require(saved)
        #expect(exit.updateExit == t0 + 609 && exit.meteredUntil == t0 + 5)
        let beat = Heartbeat.started(at: t0 + 610, saved: exit)
        #expect(beat.outages.isEmpty)
        #expect(beat.meteredUntil == t0 + 5)
        // The agent's report after the restart carries the 4 seconds it counted since its last one: all count.
        var new = DaemonController(state: old.state, engine: engine, lastUsageReport: t0 + 610, heartbeat: beat)
        _ = new.handle(report([tonight(video): 4], at: t0 + 611), at: t0 + 611)
        #expect(new.state.usage[tonight(video)] == 9)
        // Stamped before the drain, the same restart would be an outage that drops the watermark.
        let stale = Heartbeat.started(at: t0 + 610, saved: old.updateExitHeartbeat(at: t0 + 9))
        #expect(stale.outages == [DaemonOutage(from: t0 + 9, to: t0 + 610)] && stale.meteredUntil == nil)
    }

    @Test func theAgentKnowsWhenCountedUseIsUnreported() {
        let video = evening()
        let c = controller([video])
        var account = UsageAccount()
        account.update(c.state)
        #expect(!account.hasUnreported)
        let policy = c.policy(at: t0)
        let app = AppIdentity(bundleID: "com.example.browser", path: "/Applications/Browser.app")
        _ = account.tick(elapsed: 1, idle: 0, app: app, url: "https://video.example/", tabUnreadable: false, policy: policy)
        #expect(account.hasUnreported)
        _ = account.takeReport()
        #expect(account.hasUnreported)  // on its way, not recorded yet
        account.acknowledge(c.state)
        #expect(!account.hasUnreported)
        // Counted while a report was on its way: still unreported after the acknowledgement.
        _ = account.tick(elapsed: 1, idle: 0, app: app, url: "https://video.example/", tabUnreadable: false, policy: policy)
        _ = account.takeReport()
        _ = account.tick(elapsed: 1, idle: 0, app: app, url: "https://video.example/", tabUnreadable: false, policy: policy)
        account.acknowledge(c.state)
        #expect(account.hasUnreported)
    }

    @Test func ledgerStopsAtTheAllowanceAndTheBlockBlocks() {
        let video = evening()
        let period = AllowancePeriod(blockID: video.id, reset: .segment, start: local(2026, 12, 1, 17, 0))
        #expect(controller([video], usage: [period: 299.5]).status(at: t0).blocks[0].activity == .allowanceUsedUp)
        var c = controller([video], usage: [period: 295])
        _ = c.handle(report([tonight(video): 10], at: t0 + 10), at: t0 + 10)
        #expect(c.state.usage[period] == 300)
        #expect(c.status(at: t0 + 10).blocks[0].activity == .allowanceUsedUp)
        #expect(c.policy(at: t0 + 10).isBlocked(url: "https://video.example/"))
        // Used up: further reports add nothing.
        _ = c.handle(report([tonight(video): 10], at: t0 + 20), at: t0 + 20)
        #expect(c.state.usage[period] == 300)
    }

    @Test func persistsOnlyWhenTheLedgerChanges() {
        let video = evening()
        var c = controller([video])
        var rng = SystemRandomNumberGenerator()
        var saves = 0
        let heartbeat = c.handle(report([:], at: t0 + 5), at: t0 + 5, rng: &rng) { _ in saves += 1 }
        #expect(!heartbeat.changed && saves == 0)
        let used = c.handle(report([tonight(video): 5], at: t0 + 10), at: t0 + 10, rng: &rng) { _ in saves += 1 }
        #expect(used.changed && saves == 1)
    }

    // MARK: Period boundaries

    @Test func periodsResetAtTheirBoundaries() throws {
        func remaining(_ b: Block, usage: UsageLedger, at date: Date) -> TimeInterval? {
            let p = EffectivePolicy(configuration: Configuration(blocks: [b]), at: date, usage: usage, clock: warsaw)
            if case let .metering(_, r) = p.active.first?.state { return r }
            return nil
        }
        // Segment: each occurrence starts afresh.
        let seg = evening()
        let thisWeek = try #require(seg.allowancePeriod(at: t0, clock: warsaw)).period
        #expect(remaining(seg, usage: [thisWeek: 300], at: t0) == nil)
        #expect(remaining(seg, usage: [thisWeek: 300], at: local(2026, 12, 8, 18, 0)) == 300)

        // Day: two segments of one day share it; the next day starts afresh.
        let twice = Block(name: "D", mode: .scheduled, web: ["d.example"],
                          segments: [Segment(day: 1, startMinute: 9 * 60, endMinute: 10 * 60, breakRule: .allowance(minutes: 5, reset: .day)),
                                     Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60 + 30, breakRule: .allowance(minutes: 5, reset: .day)),
                                     Segment(day: 2, startMinute: 9 * 60, endMinute: 10 * 60, breakRule: .allowance(minutes: 5, reset: .day))])
        let morning = try #require(twice.allowancePeriod(at: local(2026, 12, 1, 9, 30), clock: warsaw)).period
        #expect(remaining(twice, usage: [morning: 120], at: t0) == 180)
        #expect(remaining(twice, usage: [morning: 120], at: local(2026, 12, 2, 9, 30)) == 300)

        // Week: Monday 00:00 resets it.
        let weekly = Block(name: "W", web: ["w.example"], continuousBreak: .allowance(minutes: 5, reset: .week))
        let week = try #require(weekly.allowancePeriod(at: t0, clock: warsaw)).period
        #expect(remaining(weekly, usage: [week: 240], at: local(2026, 12, 6, 23, 59)) == 60)
        #expect(remaining(weekly, usage: [week: 240], at: local(2026, 12, 7, 0, 0)) == 300)

        // A segment across midnight: per segment it keeps counting, per day it resets at midnight.
        let nightID = UUID()
        func night(_ reset: AllowanceReset) -> Block {  // Tue 23:00 → Wed 01:00
            Block(id: nightID, name: "N", mode: .scheduled, web: ["n.example"],
                  segments: [Segment(start: 1440 + 23 * 60, end: 2 * 1440 + 60, breakRule: .allowance(minutes: 5, reset: reset))])
        }
        let before = local(2026, 12, 1, 23, 30), after = local(2026, 12, 2, 0, 30)
        let segPeriod = try #require(night(.segment).allowancePeriod(at: before, clock: warsaw)).period
        #expect(night(.segment).allowancePeriod(at: after, clock: warsaw)?.period == segPeriod)
        #expect(remaining(night(.segment), usage: [segPeriod: 300], at: after) == nil)
        let dayPeriod = try #require(night(.day).allowancePeriod(at: before, clock: warsaw)).period
        #expect(remaining(night(.day), usage: [dayPeriod: 300], at: before) == nil)
        #expect(remaining(night(.day), usage: [dayPeriod: 300], at: after) == 300)
    }

    /// Seconds used before a period boundary and reported after it are charged to the period they were used
    /// in: at midnight (day reset), at the edge between two segments (segment reset) and at Monday 00:00
    /// (week reset). The agent's own policy agrees before and after the daemon has them.
    @Test func reportsCrossingABoundaryChargeThePeriodTheTimeWasUsedIn() throws {
        let segments = Block(name: "Seg", mode: .scheduled, web: ["x.example"],
                             segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 20 * 60, breakRule: .allowance(minutes: 5, reset: .segment)),
                                        Segment(day: 1, startMinute: 20 * 60, endMinute: 23 * 60, breakRule: .allowance(minutes: 5, reset: .segment))])
        let cases: [(Block, Date)] = [
            (Block(name: "Day", web: ["x.example"], continuousBreak: .allowance(minutes: 5, reset: .day)), local(2026, 12, 2, 0, 0)),
            (segments, local(2026, 12, 1, 20, 0)),
            (Block(name: "Week", web: ["x.example"], continuousBreak: .allowance(minutes: 5, reset: .week)), local(2026, 12, 7, 0, 0)),
        ]
        for (block, boundary) in cases {
            let old = try #require(block.allowancePeriod(at: boundary - 1, clock: warsaw)).period
            let new = try #require(block.allowancePeriod(at: boundary, clock: warsaw)).period
            #expect(old != new, "\(block.name)")
            var daemon = controller([block], usage: [old: 100], reported: boundary - 3)
            var account = UsageAccount()
            account.update(daemon.state)
            for t in [boundary - 2, boundary - 1, boundary + 1] {
                let policy = try #require(account.policy(at: t, clock: warsaw))
                _ = account.tick(elapsed: 1, idle: 0, app: nil, url: "https://x.example/", tabUnreadable: false, policy: policy)
            }
            // Before the report: the new period shows only its own second as used.
            #expect(account.policy(at: boundary + 1, clock: warsaw)?.active.first?.state == .metering(period: new, remaining: 299), "\(block.name)")
            let seconds = account.takeReport()
            _ = daemon.handle(report(seconds, at: boundary + 2), at: boundary + 2)
            #expect(daemon.state.usage == [old: 102, new: 1], "\(block.name)")
            // The statistics charge the use to the day it happened on, not the day of the report.
            var expected: [String: TimeInterval] = [:]
            expected[BlockStats.day(boundary - 1, clock: warsaw), default: 0] += 2
            expected[BlockStats.day(boundary, clock: warsaw), default: 0] += 1
            let charged = Dictionary(daemon.stats.days.map { ($0.day, $0.allowanceSeconds) }, uniquingKeysWith: +)
            #expect(charged == expected, "\(block.name)")
            account.acknowledge(daemon.state)
            #expect(account.policy(at: boundary + 2, clock: warsaw)?.active.first?.state == .metering(period: new, remaining: 299), "\(block.name)")
        }
    }

    /// Adjacent segments share a day period: five minutes before 18:00, ten after. A report that crosses
    /// 18:00 with the shared period at five minutes used keeps the seconds counted under the ten-minute limit.
    @Test func aLaterHigherLimitInASharedPeriodTakesReportsAcrossTheBoundary() throws {
        let block = Block(name: "Shared", mode: .scheduled, web: ["x.example"],
                          segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60, breakRule: .allowance(minutes: 5, reset: .day)),
                                     Segment(day: 1, startMinute: 18 * 60, endMinute: 23 * 60, breakRule: .allowance(minutes: 10, reset: .day))])
        let day = try #require(block.allowancePeriod(at: t0 - 2, clock: warsaw)).period
        #expect(block.allowancePeriod(at: t0 + 2, clock: warsaw)?.period == day)
        var c = controller([block], usage: [day: 300], reported: t0 - 2)
        _ = c.handle(report([day: 2], at: t0 + 2), at: t0 + 2)
        #expect(c.state.usage == [day: 302])
        // The earlier limit still caps what the block can take while only it was in force.
        var early = controller([block], usage: [day: 300], reported: t0 - 10)
        _ = early.handle(report([day: 2], at: t0 - 5), at: t0 - 5)
        #expect(early.state.usage == [day: 300])
    }

    /// A report can't charge a period beyond its allowance (the excess isn't moved to the next one), a period
    /// the block wasn't in since the previous report, or another block's period; all a block's periods
    /// together take at most the wall-clock time since the previous report.
    @Test func reportsChargeOnlyPeriodsInTheirWindow() throws {
        let daily = Block(name: "Day", web: ["x.example"], continuousBreak: .allowance(minutes: 5, reset: .day))
        let midnight = local(2026, 12, 2, 0, 0)
        let old = try #require(daily.allowancePeriod(at: midnight - 1, clock: warsaw)).period
        let new = try #require(daily.allowancePeriod(at: midnight, clock: warsaw)).period
        let lastWeek = AllowancePeriod(blockID: daily.id, reset: .day, start: local(2026, 11, 24, 0, 0))
        let stranger = AllowancePeriod(blockID: UUID(), reset: .day, start: midnight)

        var c = controller([daily], usage: [old: 299], reported: midnight - 2)
        _ = c.handle(report([old: 2, new: 1, lastWeek: 1, stranger: 1], at: midnight + 3), at: midnight + 3)
        #expect(c.state.usage == [old: 300, new: 1])
        // The old period is over: once the window has moved past it, it takes nothing more.
        _ = c.handle(report([old: 1, new: 1], at: midnight + 8), at: midnight + 8)
        #expect(c.state.usage == [old: 300, new: 2])
        // Two periods of one block share the cap of 5 s since the previous report.
        var d = controller([daily], reported: midnight - 2)
        _ = d.handle(report([old: 4, new: 4], at: midnight + 3), at: midnight + 3)
        #expect(d.state.usage == [old: 4, new: 1])
    }

    @Test func oldPeriodsArePruned() {
        let video = evening()
        let other = AllowancePeriod(blockID: UUID(), reset: .day, start: local(2026, 12, 1, 0, 0))
        let old = AllowancePeriod(blockID: video.id, reset: .segment, start: local(2026, 11, 17, 17, 0))
        let recent = AllowancePeriod(blockID: video.id, reset: .segment, start: local(2026, 11, 24, 17, 0))
        var c = controller([video], usage: [other: 10, old: 20, recent: 30])
        let pruned = c.pruneUsage(at: t0)
        // A block not (or no longer) in the configuration keeps its recent use.
        #expect(pruned && c.state.usage == [other: 10, recent: 30])
        let again = c.pruneUsage(at: t0)
        #expect(!again)
    }

    // MARK: Fail closed

    @Test func silentAgentUsesUpEveryAllowance() {
        let video = evening()
        var c = controller([video], reported: t0)
        #expect(c.status(at: t0 + 60).blocks[0].activity == .metering(remaining: 300))
        let silent = c.status(at: t0 + 61)
        #expect(silent.blocks[0].activity == .allowanceUsedUp && silent.usageReportsMissing)
        #expect(c.policy(at: t0 + 61).isBlocked(url: "https://video.example/"))
        // Reports resume: the allowance is back, and the silence isn't credited as use beyond what was reported.
        _ = c.handle(report([tonight(video): 4], at: t0 + 90), at: t0 + 90)
        #expect(c.status(at: t0 + 90).blocks[0].activity == .metering(remaining: 296))
        // A daemon that never heard from the agent fails closed as well.
        let never = DaemonController(state: DaemonState(configuration: Configuration(blocks: [video])), engine: engine)
        #expect(never.status(at: t0).blocks[0].activity == .allowanceUsedUp)
        // Blocks without an allowance are unaffected.
        let plain = controller([Block(name: "P", web: ["p.example"])], reported: nil)
        #expect(plain.status(at: t0 + 3600).blocks[0].activity == .blocking)
    }

    // MARK: Locks

    @Test func allowanceEditsAreClassified() {
        let old = evening(reset: .segment)
        func tightening(_ change: (inout Block) -> Void) -> Bool {
            var n = old
            change(&n)
            return ChangeClassifier.isTightening(from: old, to: n)
        }
        func rule(_ minutes: Int, _ reset: AllowanceReset) -> Break { .allowance(minutes: minutes, reset: reset) }
        #expect(tightening { $0.segments[0].breakRule = rule(3, .segment) })
        #expect(!tightening { $0.segments[0].breakRule = rule(6, .segment) })
        // The day (and week) period of a segment inside one day starts no later: stricter.
        #expect(tightening { $0.segments[0].breakRule = rule(5, .day) })
        #expect(tightening { $0.segments[0].breakRule = rule(5, .week) })
        // Splitting the segment starts a fresh period at 18:00: looser.
        let split = tightening { (b: inout Block) in
            b.segments = [Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60, breakRule: rule(5, .segment)),
                          Segment(day: 1, startMinute: 18 * 60, endMinute: 23 * 60, breakRule: rule(5, .segment))]
        }
        #expect(!split)
        // Starting the segment earlier keeps every period start no later: stricter.
        let earlier = tightening { (b: inout Block) in b.segments[0].start -= 60 }
        #expect(earlier)

        // Per day is looser than per segment for a segment across midnight, and per week across Monday 00:00.
        let night = Block(name: "N", mode: .scheduled, segments: [Segment(start: 1440 + 23 * 60, end: 2 * 1440 + 60, breakRule: rule(5, .segment))])
        var perDay = night
        perDay.segments[0].breakRule = rule(5, .day)
        #expect(!ChangeClassifier.isTightening(from: night, to: perDay))
        let sunday = Block(name: "S", mode: .scheduled, segments: [Segment(start: 6 * 1440 + 23 * 60, end: 60, breakRule: rule(5, .segment))])
        var perWeek = sunday
        perWeek.segments[0].breakRule = rule(5, .week)
        #expect(!ChangeClassifier.isTightening(from: sunday, to: perWeek))

        // Day → week is stricter, week → day looser; continuous per segment is per day.
        let daily = Block(name: "C", continuousBreak: rule(5, .day))
        var weekly = daily
        weekly.continuousBreak = rule(5, .week)
        #expect(ChangeClassifier.isTightening(from: daily, to: weekly))
        #expect(!ChangeClassifier.isTightening(from: weekly, to: daily))
        var perSegment = daily
        perSegment.continuousBreak = rule(5, .segment)
        #expect(ChangeClassifier.isTightening(from: daily, to: perSegment) && ChangeClassifier.isTightening(from: perSegment, to: daily))
    }

    /// Splitting a used-up per-segment allowance must not hand out a fresh one: refused while locked, and
    /// when unlocked the consumption carries over to the new segment's period.
    @Test func splittingASegmentKeepsConsumption() throws {
        let at = local(2026, 12, 1, 18, 30)
        let locked = evening(lock: .delay(minutes: 60))
        let period = try #require(locked.allowancePeriod(at: at, clock: warsaw)).period
        var split = locked
        split.segments = [Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60, breakRule: .allowance(minutes: 5, reset: .segment)),
                          Segment(day: 1, startMinute: 18 * 60, endMinute: 23 * 60, breakRule: .allowance(minutes: 5, reset: .segment))]

        var c = controller([locked], usage: [period: 300], reported: at)
        #expect(c.status(at: at).blocks[0].activity == .allowanceUsedUp)
        guard case .refused = c.handle(.saveBlock(split), at: at) else { Issue.record("a split resets consumption: loosening"); return }
        guard case .refused = c.handle(.importConfiguration(Configuration(blocks: [split])), at: at) else { Issue.record("import too"); return }

        // Unlocked, the split is saved, and the use carries over to the period that starts at 18:00.
        var unlocked = locked
        unlocked.lock = .none
        var openSplit = split
        openSplit.lock = .none
        var open = controller([unlocked], usage: [period: 300], reported: at)
        #expect(open.handle(.saveBlock(openSplit), at: at) == .done("saved Video"))
        #expect(open.status(at: at).blocks[0].activity == .allowanceUsedUp)
        #expect(open.state.usage[AllowancePeriod(blockID: locked.id, reset: .segment, start: local(2026, 12, 1, 18, 0))] == 300)

        // Switching the reset kind carries the use over too.
        var perDay = unlocked
        perDay.segments[0].breakRule = .allowance(minutes: 5, reset: .day)
        var c2 = controller([unlocked], usage: [period: 120], reported: at)
        #expect(c2.handle(.saveBlock(perDay), at: at) == .done("saved Video"))
        #expect(c2.status(at: at).blocks[0].activity == .metering(remaining: 180))
        // An edit that keeps the period leaves the ledger alone.
        var renamed = unlocked
        renamed.name = "Clips"
        var c3 = controller([unlocked], usage: [period: 120], reported: at)
        #expect(c3.handle(.saveBlock(renamed), at: at) == .done("saved Clips"))
        #expect(c3.state.usage == [period: 120])
    }

    /// A reset edit the classifier allows (per day → per week for the evening, while no segment is active)
    /// must not replenish an allowance used up in the morning, even though the morning segment keeps the
    /// daily key the use is stored under.
    @Test func resetEditKeepsUseStoredUnderAKeyAnotherSegmentKeeps() throws {
        let perDay = Break.allowance(minutes: 5, reset: .day)
        let locked = Block(name: "Video", mode: .scheduled, web: ["video.example"],
                           segments: [Segment(day: 1, startMinute: 9 * 60, endMinute: 10 * 60, breakRule: perDay),
                                      Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60, breakRule: perDay)],
                           lock: .delay(minutes: 60))
        let morning = local(2026, 12, 1, 9, 30), noon = local(2026, 12, 1, 12, 0), evening = local(2026, 12, 1, 18, 0)
        let day = try #require(locked.allowancePeriod(at: morning, clock: warsaw)).period
        var weekly = locked
        weekly.segments[1].breakRule = .allowance(minutes: 5, reset: .week)
        #expect(ChangeClassifier.isTightening(from: locked, to: weekly))

        var c = controller([locked], usage: [day: 300], reported: noon)
        #expect(c.handle(.saveBlock(weekly), at: noon) == .done("saved Video"))
        _ = c.handle(report([:], at: evening), at: evening)
        #expect(c.status(at: evening).blocks[0].activity == .allowanceUsedUp)
        #expect(c.policy(at: evening).isBlocked(url: "https://video.example/"))
    }

    /// The same edit when another segment already uses the weekly key: the evening starts counting a period
    /// that exists (no new key), and it must still start at the use the morning left.
    @Test func resetEditCarriesUseIntoAKeyAnotherSegmentAlreadyUses() throws {
        let perDay = Break.allowance(minutes: 5, reset: .day)
        let locked = Block(name: "Video", mode: .scheduled, web: ["video.example"],
                           segments: [Segment(day: 1, startMinute: 9 * 60, endMinute: 10 * 60, breakRule: perDay),
                                      Segment(day: 1, startMinute: 13 * 60, endMinute: 14 * 60, breakRule: .allowance(minutes: 5, reset: .week)),
                                      Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60, breakRule: perDay)],
                           lock: .delay(minutes: 60))
        let morning = local(2026, 12, 1, 9, 30), noon = local(2026, 12, 1, 12, 0), evening = local(2026, 12, 1, 18, 0)
        let day = try #require(locked.allowancePeriod(at: morning, clock: warsaw)).period
        var weekly = locked
        weekly.segments[2].breakRule = .allowance(minutes: 5, reset: .week)
        #expect(ChangeClassifier.isTightening(from: locked, to: weekly))

        var c = controller([locked], usage: [day: 300], reported: noon)
        #expect(c.handle(.saveBlock(weekly), at: noon) == .done("saved Video"))
        #expect(c.state.usage[AllowancePeriod(blockID: locked.id, reset: .week, start: warsaw.startOfWeek(noon))] == 300)
        _ = c.handle(report([:], at: evening), at: evening)
        #expect(c.status(at: evening).blocks[0].activity == .allowanceUsedUp)
        #expect(c.policy(at: evening).isBlocked(url: "https://video.example/"))

        // An edit that leaves every minute on the period it counted before moves nothing (here: fewer minutes).
        var fewer = locked
        fewer.segments[1].breakRule = .allowance(minutes: 3, reset: .week)
        var c2 = controller([locked], usage: [day: 300], reported: noon)
        #expect(c2.handle(.saveBlock(fewer), at: noon) == .done("saved Video"))
        #expect(c2.state.usage == [day: 300])
    }

    /// A report whose save fails is rolled back with the cap's watermark, so the agent's retry (the same
    /// seconds plus new ones) is capped from the last saved report and nothing is lost.
    @Test func failedSaveKeepsTheCapWatermark() {
        let video = evening()
        let period = AllowancePeriod(blockID: video.id, reset: .segment, start: local(2026, 12, 1, 17, 0))
        var c = controller([video], reported: t0)
        var rng = SystemRandomNumberGenerator()
        struct DiskFull: Error {}
        let failed = c.handle(report([tonight(video): 5], at: t0 + 5), at: t0 + 5, rng: &rng) { _ in throw DiskFull() }
        guard case .failed = failed.reply else { Issue.record("a failed save is reported to the agent"); return }
        #expect(c.state.usage.isEmpty && c.lastUsageReport == t0 + 5)  // the agent still counts as alive
        let retried = c.handle(report([tonight(video): 10], at: t0 + 10), at: t0 + 10, rng: &rng) { _ in }
        #expect(retried.changed)
        #expect(c.state.usage[period] == 10)
    }

    /// The agent's use changes hands (meter → report in flight → the daemon's ledger) without the policy
    /// ever showing more allowance left than the step before, also with ticks between taking and
    /// acknowledging a report.
    @Test func acknowledgingAReportNeverRestoresAllowance() throws {
        let video = Block(name: "Video", web: ["video.example"], continuousBreak: .allowance(minutes: 5, reset: .day))
        var daemon = controller([video], reported: t0)
        var account = UsageAccount()
        account.update(daemon.state)
        var last = TimeInterval.infinity
        func remaining(_ at: Date) throws -> TimeInterval {
            let policy = try #require(account.policy(at: at, clock: warsaw))
            guard case let .metering(_, left) = policy.active[0].state else { return 0 }
            return left
        }
        func step(_ at: Date, _ why: Comment) throws {
            let now = try remaining(at)
            #expect(now <= last, why)
            last = now
        }
        func tick(_ at: Date) throws {
            let policy = try #require(account.policy(at: at, clock: warsaw))
            _ = account.tick(elapsed: 1, idle: 0, app: nil, url: "https://video.example/", tabUnreadable: false, policy: policy)
            try step(at, "tick")
        }
        try step(t0, "start")
        for s in 1...3 { try tick(t0 + TimeInterval(s)) }
        #expect(try remaining(t0 + 3) == 297)
        let seconds = account.takeReport()
        try step(t0 + 3, "report taken")
        try tick(t0 + 4)  // a tick while the report is on its way
        _ = daemon.handle(report(seconds, at: t0 + 4), at: t0 + 4)
        account.acknowledge(daemon.state)
        try step(t0 + 4, "acknowledged")
        #expect(try remaining(t0 + 4) == 296)

        // A failed report keeps its seconds in the meter.
        try tick(t0 + 5)
        _ = account.takeReport()
        account.reportFailed()
        try step(t0 + 5, "report failed")
        #expect(try remaining(t0 + 5) == 295)
    }

    // MARK: Agent meter

    /// A frontmost browser whose tab can't be read counts against every web allowance (fail closed), so
    /// denying the agent access to the browser can't keep an allowance from running out.
    @Test func unreadableBrowserTabCountsAgainstEveryWebAllowance() {
        let news = Block(name: "News", web: ["news.example/feed"], continuousBreak: .allowance(minutes: 10, reset: .day))
        let video = Block(name: "Video", web: ["video.example"], continuousBreak: .allowance(minutes: 10, reset: .day))
        let calc = Block(name: "Calc", apps: [.bundle(id: "com.example.calc", path: "")], continuousBreak: .allowance(minutes: 10, reset: .day))
        let hard = Block(name: "Hard", web: ["hard.example"])
        let policy = EffectivePolicy(configuration: Configuration(blocks: [news, video, calc, hard]), at: t0, clock: warsaw)
        let browser = AppIdentity(bundleID: "com.example.browser", path: "/Applications/Browser.app")
        var meter = UsageMeter()
        #expect(meter.tick(elapsed: 1, idle: 0, app: browser, url: nil, tabUnreadable: true, policy: policy) == [news.id, video.id])
        // A tab read as showing nothing (or an unrelated page) counts nothing.
        #expect(meter.tick(elapsed: 1, idle: 0, app: browser, url: nil, policy: policy).isEmpty)
        #expect(meter.tick(elapsed: 1, idle: 0, app: browser, url: "https://other.example/", policy: policy).isEmpty)
        // Idle still counts nothing.
        #expect(meter.tick(elapsed: 1, idle: 200, app: browser, url: nil, tabUnreadable: true, policy: policy).isEmpty)
        #expect(meter.pending == [today(news): 1, today(video): 1])
    }

    /// The day period of a continuous block with a day allowance on Tuesday 1 December.
    func today(_ b: Block) -> AllowancePeriod {
        AllowancePeriod(blockID: b.id, reset: .day, start: local(2026, 12, 1, 0, 0))
    }

    @Test func meterCountsWhatIsInFrontWhileTheUserIsActive() {
        let news = Block(name: "News", web: ["news.example"], continuousBreak: .allowance(minutes: 10, reset: .day))
        let browser = Block(name: "Browser", apps: [.bundle(id: "com.example.browser", path: "")], continuousBreak: .allowance(minutes: 10, reset: .day))
        let calc = Block(name: "Calc", apps: [.bundle(id: "com.example.calc", path: "")], continuousBreak: .allowance(minutes: 10, reset: .day))
        let hard = Block(name: "Hard", web: ["news.example"])
        let policy = EffectivePolicy(configuration: Configuration(blocks: [news, browser, calc, hard]), at: t0, clock: warsaw)
        let browserApp = AppIdentity(bundleID: "com.example.browser", path: "/Applications/Browser.app")
        var meter = UsageMeter()

        // One second counts for every metering block that catches the app or the tab; a blocking one never counts.
        #expect(meter.tick(elapsed: 1, idle: 3, app: browserApp, url: "https://news.example/a", policy: policy) == [news.id, browser.id])
        #expect(meter.tick(elapsed: 1, idle: 179, app: browserApp, url: "https://other.example/", policy: policy) == [browser.id])
        // Idle: nothing counts. A long gap (sleep) counts as one capped tick.
        #expect(meter.tick(elapsed: 1, idle: 180, app: browserApp, url: "https://news.example/a", policy: policy).isEmpty)
        meter.tick(elapsed: 600, idle: 0, app: AppIdentity(bundleID: "com.example.calc", path: "/Applications/Calc.app"), url: nil, policy: policy)
        #expect(meter.pending == [today(news): 1, today(browser): 2, today(calc): Metering.maxTick])

        let taken = meter.take()
        #expect(meter.pending.isEmpty)
        meter.restore(taken)
        meter.restore([today(news): 1])
        #expect(meter.pending[today(news)] == 2)

        // Pending seconds count in the agent's own policy before the daemon has them.
        let ledger = UsageLedger().adding([today(news): 600])
        let after = EffectivePolicy(configuration: Configuration(blocks: [news, hard]), at: t0, usage: ledger, clock: warsaw)
        #expect(after.isBlocked(url: "https://news.example/a") && ledger.count == 1)
    }
}
