import Foundation
import Testing
@testable import CornCore

/// A machine with a real time, a wall clock the user can set and a monotonic clock that restarts at boot.
struct Machine {
    /// Real (true) time.
    var real: Date
    /// What the user did to the wall clock: wall = real + skew.
    var skew: TimeInterval = 0
    var bootedAt: Date
    var boot = "boot-1"

    init(_ start: Date) {
        real = start
        bootedAt = start.addingTimeInterval(-3600)
    }

    var reading: TrustedClock.Reading {
        TrustedClock.Reading(wall: real.addingTimeInterval(skew), monotonic: real.timeIntervalSince(bootedAt), boot: boot)
    }

    mutating func pass(_ seconds: TimeInterval) { real.addTimeInterval(seconds) }

    mutating func reboot(after seconds: TimeInterval, _ name: String) {
        pass(seconds)
        bootedAt = real
        boot = name
    }
}

@Suite struct TrustedClockTests {
    let t0 = local(2026, 12, 1, 16, 0)  // Tuesday
    let engine = LockEngine(clock: warsaw, unlockedDuration: 15 * 60)

    /// The largest amount trusted time may run ahead of real time after `elapsed` seconds.
    func slack(_ elapsed: TimeInterval) -> TimeInterval { TrustedClock.slewRate * elapsed + 0.001 }

    /// Takes a reading and hands its observed time to the controller's lock engine, as the daemon does.
    func now(_ clock: inout TrustedClock, _ m: Machine, _ c: inout DaemonController) -> Date {
        let date = clock.observe(m.reading)
        c.engine.observed = clock.observed
        return date
    }

    func delayed() -> DaemonController {
        DaemonController(state: DaemonState(configuration: Configuration(blocks: [
            Block(name: "Social", web: ["social.example"], lock: .delay(minutes: 30)),
        ])), engine: engine, lastUsageReport: t0)
    }

    /// Whether loosening Social is refused at the machine's current moment.
    func refused(_ clock: inout TrustedClock, _ m: Machine, _ c: inout DaemonController) -> Bool {
        let at = now(&clock, m, &c)
        var probe = c
        if case .refused = probe.handle(.setEnabled(block: "Social", enabled: false), at: at) { return true }
        return false
    }

    /// Tuesday 9:00–17:00.
    var work: Block {
        Block(name: "Work", mode: .scheduled, web: ["video.example"],
              segments: [Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60)])
    }

    // MARK: Forward jumps

    @Test func forwardJumpDuringABlockSegmentKeepsTheBlockOn() {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        let c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [work])), engine: engine,
                                 lastUsageReport: t0)
        #expect(c.status(at: clock.observe(m.reading)).blocks[0].activity == .blocking)

        m.pass(60)
        m.skew = 2 * 3600  // 16:01 real, 18:01 on the wall: the segment is over by the wall clock
        let now = clock.observe(m.reading)
        #expect(abs(now.timeIntervalSince(m.real)) < 0.001)
        #expect(c.status(at: now).blocks[0].activity == .blocking)
        #expect(clock.isTampered)
        #expect(clock.tamper?.offset ?? 0 > 7199)

        // Still on one second before the real end, off once it really ends.
        m.pass(60 * 60 - 61)
        #expect(c.status(at: clock.observe(m.reading)).blocks[0].activity == .blocking)
        m.pass(2)
        #expect(c.status(at: clock.observe(m.reading)).blocks[0].activity == .inactive)
    }

    @Test func forwardJumpDuringTheDelayLockKeepsItWaiting() {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = delayed()
        guard case .done = c.handle(.unlock(block: "Social", text: nil), at: now(&clock, m, &c)) else {
            Issue.record("unlock request"); return
        }
        m.pass(60)
        m.skew = 3600
        m.pass(30 * 60 - 61)
        #expect(refused(&clock, m, &c), "the delay still runs one second before it ends in real time")
        m.pass(2)
        #expect(!refused(&clock, m, &c))
    }

    /// The machine is switched off right after the request and switched on with the clock 2 h ahead, which
    /// can't be told from 2 h of downtime: the delay still needs 30 minutes the daemon saw pass.
    @Test func anUnobservedForwardRebootDoesNotShortenTheDelay() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = delayed()
        _ = c.handle(.unlock(block: "Social", text: nil), at: now(&clock, m, &c))
        m.pass(5)
        _ = now(&clock, m, &c)
        let saved = try #require(try reload(clock))

        m.reboot(after: 60, "boot-2")
        m.skew = 2 * 3600
        clock = TrustedClock(m.reading, saved: saved)
        #expect(!clock.isTampered)  // looks like downtime
        #expect(clock.observed == saved.observed)
        m.pass(30 * 60 - 6)
        #expect(refused(&clock, m, &c))
        m.pass(2)
        #expect(!refused(&clock, m, &c))
    }

    /// A clock kept just under the threshold ahead slews trusted time forward, but a delay counts observed
    /// time too, so it doesn't end even a fraction of a second early.
    @Test func slewingDoesNotShortenTheDelay() {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = delayed()
        _ = c.handle(.unlock(block: "Social", text: nil), at: now(&clock, m, &c))
        m.skew = 59
        for _ in 0..<29 {
            m.pass(60)
            _ = now(&clock, m, &c)
        }
        m.pass(59.8)  // 0.2 s before the real end; slewed trusted time is already past it
        #expect(refused(&clock, m, &c))
        #expect(clock.trusted >= t0.addingTimeInterval(30 * 60))
        m.pass(0.3)
        #expect(!refused(&clock, m, &c))
    }

    /// A clock just under the threshold behind slows trusted time, but the unlock window still ends when
    /// its observed time runs out.
    @Test func anUnlockWindowEndsAtTheEarlierDeadline() {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = delayed()
        _ = c.handle(.unlock(block: "Social", text: nil), at: now(&clock, m, &c))
        m.pass(30 * 60)
        c.tick(at: now(&clock, m, &c))
        #expect(!refused(&clock, m, &c))  // unlocked for 15 minutes from here
        m.skew = -59
        for _ in 0..<14 {
            m.pass(60)
            _ = now(&clock, m, &c)
        }
        m.pass(60.1)  // 0.1 s after the real end; slewed trusted time is still before it
        #expect(refused(&clock, m, &c))
        #expect(clock.trusted < t0.addingTimeInterval(45 * 60))
    }

    @Test func forwardJumpDuringTheResolverCooldownDoesNotEndIt() {
        let cooldown = ResolverCooldown.standard
        let adult = Filter(name: "Adult", extraDomains: ["one.example"])
        var off = adult
        off.enabled = false
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = ResolverCooldown()
        func update(_ filters: [Filter]) {
            let date = clock.observe(m.reading)
            c.update(desired: filters, at: date, observed: clock.observed, cooldown: cooldown)
        }
        update([adult])
        update([off])
        #expect(c.enforced == [adult])

        m.pass(10)
        m.skew = cooldown + 3600
        update([off])
        #expect(c.enforced == [adult])
        m.pass(cooldown - 11)
        update([off])
        #expect(c.enforced == [adult])
        m.pass(2)
        update([off])
        #expect(c.enforced == [off])
    }

    @Test func anUnobservedForwardRebootDoesNotShortenTheResolverCooldown() throws {
        let cooldown = ResolverCooldown.standard
        let adult = Filter(name: "Adult", extraDomains: ["one.example"])
        var off = adult
        off.enabled = false
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = ResolverCooldown()
        c.update(desired: [adult], at: clock.observe(m.reading), observed: clock.observed, cooldown: cooldown)
        c.update(desired: [off], at: clock.observe(m.reading), observed: clock.observed, cooldown: cooldown)
        let saved = try #require(try reload(clock))

        m.reboot(after: 60, "boot-2")
        m.skew = cooldown + 3600
        clock = TrustedClock(m.reading, saved: saved)
        c.update(desired: [off], at: clock.trusted, observed: clock.observed, cooldown: cooldown)
        #expect(c.enforced == [adult])
        m.pass(cooldown - 1)
        c.update(desired: [off], at: clock.observe(m.reading), observed: clock.observed, cooldown: cooldown)
        #expect(c.enforced == [adult])
        m.pass(2)
        c.update(desired: [off], at: clock.observe(m.reading), observed: clock.observed, cooldown: cooldown)
        #expect(c.enforced == [off])
    }

    /// Small steps forward, each under the threshold, gain no more than the slew allows.
    @Test func repeatedSmallJumpsGainAlmostNothing() {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        for _ in 0..<60 {
            m.pass(5)
            m.skew += 50
            clock.observe(m.reading)
        }
        #expect(clock.trusted.timeIntervalSince(m.real) <= slack(300))
        #expect(clock.isTampered)
    }

    // MARK: Backward jumps

    @Test func backwardJumpDoesNotReopenAnAllowance() {
        let video = Block(name: "Video", mode: .scheduled, web: ["video.example"],
                          segments: [Segment(day: 1, startMinute: 0, endMinute: 24 * 60, breakRule: .allowance(minutes: 5, reset: .day)),
                                     Segment(day: 0, startMinute: 0, endMinute: 24 * 60, breakRule: .allowance(minutes: 5, reset: .day))])
        let today = AllowancePeriod(blockID: video.id, reset: .day, start: local(2026, 12, 1, 0, 0))
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [video]), usage: [today: 300]),
                                 engine: engine, lastUsageReport: t0)
        #expect(c.status(at: clock.observe(m.reading)).blocks[0].activity == .allowanceUsedUp)

        m.pass(30)
        m.skew = -24 * 3600  // Monday by the wall clock, whose allowance is untouched
        let now = clock.observe(m.reading)
        #expect(clock.isTampered && (clock.tamper?.offset ?? 0) < -86000)
        #expect(c.status(at: now).blocks[0].activity == .allowanceUsedUp)
        // A report made by the agent with Monday's period goes nowhere: Monday isn't running.
        let monday = AllowancePeriod(blockID: video.id, reset: .day, start: local(2026, 11, 30, 0, 0))
        _ = c.handle(.reportUsage(UsageReport(seconds: [monday: 20], at: m.reading.wall)), at: now)
        #expect(c.state.usage[monday] == nil)
        #expect(c.status(at: now).blocks[0].activity == .allowanceUsedUp)
    }

    /// While flagged, trusted time keeps real pace: a clock set back doesn't slow it down.
    @Test func backwardJumpDoesNotSlowTrustedTime() {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        m.pass(1)
        m.skew = -3600
        for _ in 0..<120 {
            m.pass(60)
            let now = clock.observe(m.reading)
            #expect(abs(now.timeIntervalSince(m.real)) < 0.001)
        }
        #expect(clock.isTampered)
        // Setting the clock right again trusts it again.
        m.skew = 0
        m.pass(1)
        clock.observe(m.reading)
        #expect(!clock.isTampered)
    }

    // MARK: Reboots and restarts

    func reload(_ clock: TrustedClock) throws -> TrustedClock? {
        let store = Store(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.saveClock(clock)
        return store.loadClock()
    }

    @Test func aForwardJumpSurvivesAReboot() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        m.pass(60)
        m.skew = 2 * 3600
        clock.observe(m.reading)
        let saved = try #require(try reload(clock))
        #expect(saved == clock)

        m.reboot(after: 120, "boot-2")
        let after = TrustedClock(m.reading, saved: saved)
        #expect(after.trusted <= m.real)
        #expect(abs(after.trusted.timeIntervalSince(m.real)) < 1)
        #expect(after.observed == saved.observed)  // the 2 minutes off don't count
        #expect(after.isTampered)
        let c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [work])), engine: engine,
                                 lastUsageReport: t0)
        #expect(c.status(at: after.trusted).blocks[0].activity == .blocking)
    }

    @Test func aClockSetBackBeforeARebootStopsAtTheLastTrustedTime() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        m.pass(60)
        clock.observe(m.reading)
        let saved = try #require(try reload(clock))

        // Set back while the machine was off: trusted time starts where it was saved, not earlier.
        m.reboot(after: 30, "boot-2")
        m.skew = -2 * 86400
        let after = TrustedClock(m.reading, saved: saved)
        #expect(after.trusted == saved.trusted)
        #expect(after.isTampered)
    }

    @Test func aDaemonRestartInTheSameBootKeepsCounting() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        m.pass(10)
        m.skew = 3600
        clock.observe(m.reading)
        let saved = try #require(try reload(clock))
        m.pass(600)
        let after = TrustedClock(m.reading, saved: saved)
        #expect(abs(after.trusted.timeIntervalSince(m.real)) < 0.001)
        #expect(after.tamperedSince == saved.tamperedSince)
    }

    @Test func anHonestRebootTrustsTheClock() {
        var m = Machine(t0)
        let clock = TrustedClock(m.reading)
        m.reboot(after: 8 * 3600, "boot-2")
        let after = TrustedClock(m.reading, saved: clock)
        #expect(after.trusted == m.reading.wall)
        #expect(!after.isTampered)
    }

    // MARK: Not tampering

    @Test func sleepAndNTPCorrectionsAreNotFlagged() {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        // A night asleep: the monotonic clock keeps running, so nothing moves.
        m.pass(9 * 3600)
        #expect(clock.observe(m.reading) == m.reading.wall)
        #expect(!clock.isTampered)
        // NTP steps of a couple of seconds both ways.
        m.pass(60)
        m.skew = 2.5
        clock.observe(m.reading)
        #expect(!clock.isTampered)
        #expect(clock.trusted <= m.reading.wall && clock.trusted >= m.real)
        m.pass(60)
        m.skew = -1.5
        clock.observe(m.reading)
        #expect(!clock.isTampered)
        // A slowly drifting clock is followed: trusted time stays within the drift.
        m.skew = 0
        for _ in 0..<(24 * 60) {
            m.pass(60)
            m.skew += 60 * 0.00005  // 50 ppm fast
            clock.observe(m.reading)
        }
        #expect(abs(clock.offset) < 1)
        #expect(!clock.isTampered)
    }

    /// A report from ahead of the daemon's time is refused whole: the agent keeps the use and resends it.
    @Test func aReportFromTheFutureIsRefusedNotAcknowledged() {
        let video = Block(name: "Video", mode: .scheduled, web: ["video.example"],
                          segments: [Segment(day: 1, startMinute: 0, endMinute: 24 * 60, breakRule: .allowance(minutes: 5, reset: .day))])
        let today = AllowancePeriod(blockID: video.id, reset: .day, start: local(2026, 12, 1, 0, 0))
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [video])), engine: engine,
                                 lastUsageReport: t0)
        guard case .failed = c.handle(.reportUsage(UsageReport(seconds: [today: 20], at: t0 + 33)), at: t0 + 30) else {
            Issue.record("a report from the future must fail"); return
        }
        #expect(c.state.usage[today] == nil)
        #expect(c.lastUsageReport == t0)
        // Sent again with the daemon's time: recorded, capped from the last recorded report.
        guard case .snapshot = c.handle(.reportUsage(UsageReport(seconds: [today: 20], at: t0 + 31)), at: t0 + 31) else {
            Issue.record("the resent report is recorded"); return
        }
        #expect(c.state.usage[today] == 20)
    }

    @Test func tamperSummaryReadsWell() {
        #expect(ClockTamper(offset: 7200, since: t0).summary.hasPrefix("the system clock is 2 h 0 min ahead of"))
        #expect(ClockTamper(offset: -90, since: t0).summary.hasPrefix("the system clock is 90 s behind"))
        #expect(ClockTamper(offset: -3 * 86400, since: t0).summary.hasPrefix("the system clock is 3 days behind"))
    }
}

@Suite struct TimeAnchorTests {
    @Test func followsTheDaemonByTheMonotonicClock() {
        let daemon = local(2026, 12, 1, 16, 0)
        let anchor = TimeAnchor(time: daemon, monotonic: 1000)
        #expect(anchor.now(monotonic: 1600) == daemon.addingTimeInterval(600))
        #expect(anchor.now(monotonic: 10) == daemon)
    }

    /// Read again every 30 s of monotonic time, so right after a wake (sleep counts) and after a reboot.
    @Test func goesStaleByElapsedTimeAndAfterSleep() {
        let anchor = TimeAnchor(time: local(2026, 12, 1, 16, 0), monotonic: 1000)
        #expect(!anchor.isStale(monotonic: 1029))
        #expect(anchor.isStale(monotonic: 1030))
        #expect(anchor.isStale(monotonic: 1000 + 8 * 3600))
        #expect(anchor.isStale(monotonic: 5))
    }
}
