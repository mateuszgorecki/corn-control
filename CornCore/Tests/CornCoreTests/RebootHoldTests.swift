import Foundation
import Testing
@testable import CornCore

/// The clock set forward while the machine is off can't be told from downtime: until network time confirms
/// it, what was in force at shutdown stays in force (`RebootHold`).
@Suite struct RebootHoldTests {
    let t0 = local(2026, 12, 1, 16, 0)  // Tuesday
    let engine = LockEngine(clock: warsaw, unlockedDuration: 15 * 60)

    /// Tuesday 9:00–17:00.
    let work = Block(name: "Work", mode: .scheduled, web: ["video.example"],
                     segments: [Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60)])

    func controller(_ blocks: [Block], usage: UsageLedger = [:], at date: Date) -> DaemonController {
        DaemonController(state: DaemonState(configuration: Configuration(blocks: blocks), usage: usage), engine: engine,
                         lastUsageReport: date)
    }

    /// Takes a reading and hands its observed time and holds to the controller, as the daemon does.
    func now(_ clock: inout TrustedClock, _ m: Machine, _ c: inout DaemonController) -> Date {
        let date = clock.observe(m.reading)
        c.engine.observed = clock.observed
        c.engine.clock.holds = clock.holds
        return date
    }

    /// Saves the clock, switches the machine off for `off` seconds, moves the wall clock `forward` meanwhile
    /// and starts again from the saved clock.
    func reboot(_ clock: TrustedClock, _ m: inout Machine, after off: TimeInterval, forward: TimeInterval = 0) throws -> TrustedClock {
        let saved = try #require(try reload(clock))
        m.reboot(after: off, "boot-\(UUID().uuidString)")
        m.skew += forward
        return TrustedClock(m.reading, saved: saved)
    }

    func reload(_ clock: TrustedClock) throws -> TrustedClock? {
        let store = Store(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.saveClock(clock)
        return store.loadClock()
    }

    func activity(_ c: DaemonController, _ name: String, at date: Date) -> BlockStatus.Activity? {
        c.status(at: date).blocks.first { $0.name == name }?.activity
    }

    // MARK: A forward jump across a reboot

    @Test func aForwardJumpAcrossARebootKeepsTheSegmentOn() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([work], at: t0)
        #expect(activity(c, "Work", at: now(&clock, m, &c)) == .blocking)

        // Off for a minute, on again with the clock 2 h ahead: 18:01 by the clock, past the segment's end.
        clock = try reboot(clock, &m, after: 60, forward: 2 * 3600)
        let booted = now(&clock, m, &c)
        #expect(booted.timeIntervalSince(m.real) > 7199)
        #expect(!clock.isTampered)  // looks like downtime
        #expect(clock.holds.count == 1)
        #expect(activity(c, "Work", at: booted) == .blocking)

        // The agent decides with the holds from the snapshot too.
        var account = UsageAccount()
        _ = account.update(c.redactedState)
        #expect(account.policy(at: booted, clock: warsaw)?.active.map(\.block.name) == ["Work"])
        #expect(account.clock(warsaw).holds == clock.holds)

        // Without network time the segment keeps its remaining hour, counted from the last saved reading.
        m.pass(59 * 60 + 59)
        #expect(activity(c, "Work", at: now(&clock, m, &c)) == .blocking)
        m.pass(2)
        #expect(activity(c, "Work", at: now(&clock, m, &c)) == .inactive)
    }

    @Test func networkTimeTakesTrustedTimeBackAfterAForwardJump() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([work], at: t0)
        clock = try reboot(clock, &m, after: 60, forward: 2 * 3600)
        _ = now(&clock, m, &c)

        m.pass(5)
        let back = clock.confirm(network: m.real, at: m.reading)
        #expect(abs(back - 2 * 3600) < 1)
        #expect(abs(clock.trusted.timeIntervalSince(m.real)) < 1)
        #expect(clock.holds.isEmpty)
        #expect(clock.isTampered)  // the clock is 2 h ahead of trusted time now
        #expect(clock.tamper?.offset ?? 0 > 7199)

        // Real time from here: the segment ends at the real 17:00.
        m.pass(t0.addingTimeInterval(3600 - 2).timeIntervalSince(m.real))
        #expect(activity(c, "Work", at: now(&clock, m, &c)) == .blocking)
        m.pass(3)
        #expect(activity(c, "Work", at: now(&clock, m, &c)) == .inactive)
    }

    /// The jump is made before an offline boot, and network time answers only after a second reboot: trusted
    /// time goes back across both downtimes, so the segment still ends at the real 17:00.
    @Test func networkTimeAfterAnOfflineBootUndoesTheEarlierJump() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([work], at: t0)
        clock = try reboot(clock, &m, after: 60, forward: 2 * 3600)  // offline
        m.pass(120)
        _ = now(&clock, m, &c)
        clock = try reboot(clock, &m, after: 60)  // online
        #expect(clock.holds.count == 2)
        m.pass(5)
        let back = clock.confirm(network: m.real, at: m.reading)
        #expect(abs(back - 2 * 3600) < 1)
        #expect(abs(clock.trusted.timeIntervalSince(m.real)) < 1)
        #expect(clock.holds.isEmpty)
        #expect(activity(c, "Work", at: now(&clock, m, &c)) == .blocking)
        m.pass(t0.addingTimeInterval(3600 - 2).timeIntervalSince(m.real))
        #expect(activity(c, "Work", at: now(&clock, m, &c)) == .blocking)
        m.pass(3)
        #expect(activity(c, "Work", at: now(&clock, m, &c)) == .inactive)
    }

    /// Many quick offline reboots after the jump keep the hold that started before it.
    @Test func manyOfflineRebootsKeepTheSegmentHeld() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([work], at: t0)
        clock = try reboot(clock, &m, after: 30, forward: 2 * 3600)
        for _ in 0..<20 {
            m.pass(10)
            _ = now(&clock, m, &c)
            clock = try reboot(clock, &m, after: 20)
        }
        #expect(clock.holds.count == 21)
        #expect(clock.holds.first?.since == t0)
        // Real 16:10:30; held time is 16:00:10 (10 s seen per boot), so Work is still on.
        #expect(activity(c, "Work", at: now(&clock, m, &c)) == .blocking)
        m.pass(3600 - 220)
        #expect(activity(c, "Work", at: now(&clock, m, &c)) == .blocking)
    }

    /// The hold that keeps a segment need not be the oldest: an honest offline reboot before the segment
    /// starts leaves an older hold that keeps nothing. Hundreds of offline reboots after the jump drop
    /// neither; only their expiry does.
    @Test func manyRebootsNeverDropTheHoldThatKeepsASegment() throws {
        let evening = Block(name: "Evening", mode: .scheduled, web: ["games.example"],
                            segments: [Segment(day: 1, startMinute: 16 * 60 + 5, endMinute: 20 * 60)])
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([evening], at: t0)
        clock = try reboot(clock, &m, after: 30)  // honest, offline: a hold from before Evening starts
        m.pass(10 * 60)
        #expect(activity(c, "Evening", at: now(&clock, m, &c)) == .blocking)
        clock = try reboot(clock, &m, after: 30, forward: 4 * 3600)  // the jump: only this hold keeps Evening
        for i in 0..<300 {
            m.pass(5)
            clock.observe(m.reading)
            m.reboot(after: 3, "quick-\(i)")
        }
        let at = now(&clock, m, &c)
        #expect(clock.holds.count == 302)
        // Real 16:51; held time of the jump's hold is about 16:35, so Evening is still on.
        #expect(activity(c, "Evening", at: at) == .blocking)
        #expect(clock.holds.first?.since == t0)
    }

    @Test func confirmationNeverGoesBelowTheLastSavedTime() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        clock = try reboot(clock, &m, after: 60, forward: 3600)
        m.pass(600)
        clock.observe(m.reading)
        // A source a day behind can't take trusted time before the shutdown plus the 10 minutes seen since.
        clock.confirm(network: m.real.addingTimeInterval(-86400), at: m.reading)
        #expect(abs(clock.trusted.timeIntervalSince(t0.addingTimeInterval(600))) < 0.001)
        #expect(clock.holds.isEmpty)
    }

    @Test func aForwardJumpAcrossARebootKeepsAnAllowancePeriod() throws {
        let video = Block(name: "Video", web: ["video.example"], continuousBreak: .allowance(minutes: 5, reset: .day))
        let tuesday = AllowancePeriod(blockID: video.id, reset: .day, start: local(2026, 12, 1, 0, 0))
        let start = local(2026, 12, 1, 23, 0)
        var m = Machine(start)
        var clock = TrustedClock(m.reading)
        var c = controller([video], usage: [tuesday: 300], at: start)
        #expect(activity(c, "Video", at: now(&clock, m, &c)) == .allowanceUsedUp)

        // On again a minute later with the clock at Wednesday 8:01, a new day with a fresh allowance.
        clock = try reboot(clock, &m, after: 60, forward: 9 * 3600)
        let booted = now(&clock, m, &c)
        c.clockMovedBack(to: booted)  // keeps the agent counted as alive in this test
        _ = c.handle(.reportUsage(UsageReport(seconds: [:], at: booted)), at: booted)
        #expect(activity(c, "Video", at: booted) == .allowanceUsedUp)

        // The period resets once the hour left of Tuesday has passed (counted from the shutdown).
        m.pass(3600 - 5)
        let late = now(&clock, m, &c)
        _ = c.handle(.reportUsage(UsageReport(seconds: [:], at: late)), at: late)
        #expect(activity(c, "Video", at: late) == .allowanceUsedUp)
        m.pass(10)
        let fresh = now(&clock, m, &c)
        _ = c.handle(.reportUsage(UsageReport(seconds: [:], at: fresh)), at: fresh)
        #expect(activity(c, "Video", at: fresh) == .metering(remaining: 300))
    }

    /// A block whose held period has time left but whose period by the clock is used up blocks: with a hold,
    /// the period with least left counts.
    @Test func theHeldAndTheNewPeriodTheOneWithLeastLeftCounts() throws {
        let video = Block(name: "Video", mode: .scheduled, web: ["video.example"], segments: [
            Segment(day: 1, startMinute: 15 * 60, endMinute: 17 * 60, breakRule: .allowance(minutes: 10, reset: .segment)),
            Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60, breakRule: .allowance(minutes: 5, reset: .day)),
        ])
        let tuesday = AllowancePeriod(blockID: video.id, reset: .day, start: local(2026, 12, 1, 0, 0))
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([video], usage: [tuesday: 300], at: t0)
        clock = try reboot(clock, &m, after: 60, forward: 2 * 3600)
        let booted = now(&clock, m, &c)
        let policy = EffectivePolicy(configuration: c.state.configuration, at: booted, usage: c.state.usage, clock: c.clock)
        #expect(policy.active.first?.state == .blocking)
        #expect(video.allowancePeriods(at: booted, clock: c.clock).count == 2)
    }

    @Test func aForwardJumpAcrossARebootKeepsALockWindowShut() throws {
        let social = Block(name: "Social", web: ["social.example"],
                           lockWindow: LockWindow(kind: .lockedDuring, startMinute: 9 * 60, endMinute: 17 * 60))
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([social], at: t0)
        func refused() -> Bool {
            let at = now(&clock, m, &c)
            var probe = c
            if case .refused = probe.handle(.setEnabled(block: "Social", enabled: false), at: at) { return true }
            return false
        }
        #expect(refused())
        clock = try reboot(clock, &m, after: 60, forward: 2 * 3600)
        #expect(refused())
        m.pass(59 * 60 + 59)
        #expect(refused())
        m.pass(61)
        #expect(!refused())
    }

    // MARK: Uninstalling

    /// A locked segment held across a forward reboot still stands in the way of an uninstall.
    @Test func aHeldLockedSegmentRefusesTheUninstall() throws {
        let locked = Block(name: "Work", mode: .scheduled, web: ["video.example"], segments: work.segments,
                           lock: .delay(minutes: 60))
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([locked], at: t0)
        clock = try reboot(clock, &m, after: 60, forward: 2 * 3600)
        let booted = now(&clock, m, &c)
        let why = "Work is active and locked; uninstall once it ends or after unlocking"
        #expect(c.status(at: booted).uninstall == .refused(why))
        #expect(c.handle(.requestUninstall, at: booted) == .refused(why))
        #expect(c.state.uninstall == nil)
        m.pass(3600 + 1)
        let after = now(&clock, m, &c)
        #expect(c.status(at: after).uninstall == .available)
    }

    /// The uninstall's wait for the filters' cooldown isn't shortened by a forward jump across a reboot.
    @Test func aForwardRebootDoesNotShortenTheUninstallCooldown() throws {
        let cooldown = ResolverCooldown.standard
        let filters = [Filter(name: "Adult", sources: [], extraDomains: ["x.example"])]
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = DaemonController(state: DaemonState(configuration: Configuration(filters: filters)), engine: engine,
                                 lastUsageReport: t0)
        var resolver = ResolverCooldown()
        func update() {
            let at = now(&clock, m, &c)
            resolver.update(desired: Uninstall.resolverFilters(c.state.configuration.filters, phase: c.state.uninstall),
                            at: at, observed: clock.observed, cooldown: cooldown)
        }
        update()
        guard case .done = c.handle(.requestUninstall, at: now(&clock, m, &c)) else { Issue.record("uninstall"); return }
        update()
        m.pass(60)
        update()
        clock = try reboot(clock, &m, after: 60, forward: cooldown + 3600)
        update()
        #expect(!Uninstall.resolverGone(resolver, systemDown: true))
        m.pass(cooldown - 61)
        update()
        #expect(!Uninstall.resolverGone(resolver, systemDown: true))
        m.pass(2)
        update()
        #expect(Uninstall.resolverGone(resolver, systemDown: true))
        let end = now(&clock, m, &c)
        #expect(c.finishUninstall(at: end) { _ in } == nil)
        #expect(c.state.isTombstone)
    }

    /// Holds reach the agent in the snapshot (next to the uninstall field) but never go into the saved state.
    @Test func holdsTravelInTheSnapshotOnly() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([work], at: t0)
        clock = try reboot(clock, &m, after: 60, forward: 3600)
        _ = now(&clock, m, &c)
        let snapshot = try JSONDecoder().decode(DaemonState.self, from: JSONEncoder().encode(c.redactedState))
        #expect(snapshot.holds == clock.holds)
        #expect(c.state.holds == nil)
        let store = Store(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(c.state)
        #expect(try store.load().holds == nil)
    }

    // MARK: Honest reboots

    /// An overnight reboot with network time behaves as before: the downtime counts and nothing is held.
    @Test func anHonestOvernightRebootConfirmedByNetworkTimeBehavesAsToday() throws {
        let morning = Block(name: "Morning", mode: .scheduled, web: ["news.example"],
                            segments: [Segment(day: 2, startMinute: 7 * 60, endMinute: 12 * 60)])
        let video = Block(name: "Video", web: ["video.example"], continuousBreak: .allowance(minutes: 5, reset: .day))
        let tuesday = AllowancePeriod(blockID: video.id, reset: .day, start: local(2026, 12, 1, 0, 0))
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([work, morning, video], usage: [tuesday: 300], at: t0)
        clock = try reboot(clock, &m, after: 16 * 3600)  // Wednesday 8:00
        var booted = now(&clock, m, &c)
        #expect(booted == m.reading.wall)
        #expect(activity(c, "Morning", at: booted) == .blocking)  // a segment that started meanwhile is on at once

        m.pass(3)
        #expect(clock.confirm(network: m.real, at: m.reading) == 0)
        #expect(clock.holds.isEmpty && !clock.isTampered)
        booted = now(&clock, m, &c)
        c.clockMovedBack(to: booted)
        _ = c.handle(.reportUsage(UsageReport(seconds: [:], at: booted)), at: booted)
        #expect(activity(c, "Work", at: booted) == .inactive)
        #expect(activity(c, "Morning", at: booted) == .blocking)
        #expect(activity(c, "Video", at: booted) == .metering(remaining: 300))
    }

    /// Offline, an overnight reboot keeps only what was in force at shutdown, for the time it had left; what
    /// would have run during the night doesn't run, and what starts by the clock starts.
    @Test func anOfflineOvernightRebootKeepsOnlyWhatWasInForce() throws {
        let night = Block(name: "Night", mode: .scheduled, web: ["games.example"],
                          segments: [Segment(day: 1, startMinute: 20 * 60, endMinute: 22 * 60)])
        let morning = Block(name: "Morning", mode: .scheduled, web: ["news.example"],
                            segments: [Segment(day: 2, startMinute: 7 * 60, endMinute: 12 * 60)])
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([work, night, morning], at: t0)
        clock = try reboot(clock, &m, after: 16 * 3600)  // Wednesday 8:00, no network
        let booted = now(&clock, m, &c)
        #expect(activity(c, "Work", at: booted) == .blocking)
        #expect(activity(c, "Morning", at: booted) == .blocking)
        #expect(activity(c, "Night", at: booted) == .inactive)

        m.pass(3600 + 1)
        #expect(activity(c, "Work", at: now(&clock, m, &c)) == .inactive)
        m.pass(4 * 3600)  // the held time passes Tuesday 20:00–22:00
        #expect(activity(c, "Night", at: now(&clock, m, &c)) == .inactive)
    }

    @Test func aRestartInTheSameBootHoldsNothing() throws {
        var m = Machine(t0)
        let clock = TrustedClock(m.reading)
        m.pass(600)
        let after = TrustedClock(m.reading, saved: try #require(try reload(clock)))
        #expect(after.holds.isEmpty)
    }

    // MARK: Bookkeeping

    @Test func holdsAddUpAcrossRebootsAndExpire() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        clock = try reboot(clock, &m, after: 3600)
        m.pass(600)
        clock.observe(m.reading)
        clock = try reboot(clock, &m, after: 1800)
        #expect(clock.holds.map(\.skipped) == [5400, 1800])
        #expect(clock.holds.map(\.since) == [t0, t0.addingTimeInterval(4200)])

        // Each is gone once its held time is a week and a day past its shutdown: the first one held 10 minutes
        // longer, so it goes first.
        m.pass(RebootHold.lifetime - 600)
        clock.observe(m.reading)
        #expect(clock.holds.count == 2)
        m.pass(1)
        clock.observe(m.reading)
        #expect(clock.holds.map(\.since) == [t0.addingTimeInterval(4200)])
        m.pass(600)
        clock.observe(m.reading)
        #expect(clock.holds.isEmpty)
    }

    /// A clock saved before holds existed still loads.
    @Test func aClockSavedWithoutHoldsLoads() throws {
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        clock = try reboot(clock, &m, after: 60)
        let encoder = JSONEncoder()
        var json = try #require(try JSONSerialization.jsonObject(with: encoder.encode(clock)) as? [String: Any])
        #expect(json["holds"] != nil)
        json["holds"] = nil
        let old = try JSONDecoder().decode(TrustedClock.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.holds.isEmpty)
        #expect(old.trusted == clock.trusted)
    }

    /// After trusted time goes back, the agent's next report counts from there instead of being capped to nothing.
    @Test func goingBackKeepsMeteringTheAgent() throws {
        let video = Block(name: "Video", web: ["video.example"], continuousBreak: .allowance(minutes: 5, reset: .day))
        var m = Machine(t0)
        var clock = TrustedClock(m.reading)
        var c = controller([video], at: t0)
        clock = try reboot(clock, &m, after: 60, forward: 2 * 3600)
        let ahead = now(&clock, m, &c)
        _ = c.handle(.reportUsage(UsageReport(seconds: [:], at: ahead)), at: ahead)

        m.pass(1)
        clock.confirm(network: m.real, at: m.reading)
        c.clockMovedBack(to: now(&clock, m, &c))
        m.pass(5)
        let at = now(&clock, m, &c)
        let period = try #require(video.allowancePeriod(at: at, clock: c.clock)).period
        _ = c.handle(.reportUsage(UsageReport(seconds: [period: 5], at: at)), at: at)
        #expect(c.state.usage[period] == 5)
        #expect(!c.usageReportsMissing(at: at))
    }
}

@Suite struct NetworkTimeTests {
    @Test func readsTheDateHeaderAndAge() {
        let date = Date(timeIntervalSince1970: 1_796_137_200)  // Tue, 01 Dec 2026 15:00:00 GMT
        #expect(NetworkTime.date(header: "Tue, 01 Dec 2026 15:00:00 GMT") == date.addingTimeInterval(0.5))
        #expect(NetworkTime.date(header: "Tue, 01 Dec 2026 15:00:00 GMT", age: "30") == date.addingTimeInterval(30.5))
        #expect(NetworkTime.date(header: "Tue, 01 Dec 2026 15:00:00 GMT", age: "-5") == date.addingTimeInterval(0.5))
        #expect(NetworkTime.date(header: "yesterday") == nil)
        #expect(NetworkTime.date(header: nil) == nil)
    }

    @Test func retriesSoonThenEveryTwoMinutes() {
        #expect(NetworkTime.retryDelay(after: 1) == 10)
        #expect(NetworkTime.retryDelay(after: 2) == 20)
        #expect(NetworkTime.retryDelay(after: 10) == 120)
    }
}
