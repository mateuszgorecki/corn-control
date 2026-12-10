import Foundation
import Testing
@testable import CornCore

/// When a block's state next changes (`Block.nextChange`) and how the app words it (`StatusText`).
@Suite struct NextChangeTests {
    func scheduled(_ segments: [Segment]) -> Block {
        Block(name: "B", mode: .scheduled, web: ["video.example"], segments: segments)
    }

    let day = Break.allowance(minutes: 30, reset: .day)
    let perSegment = Break.allowance(minutes: 30, reset: .segment)

    // MARK: Next change

    func change(_ at: Date, _ then: SchedulePhase) -> UpcomingChange { .change(ScheduleChange(at: at, then: then)) }

    @Test func blockingEndsWhereTheAllowanceStarts() {
        let b = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60),
                           Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60, breakRule: day)])
        #expect(b.nextChange(at: local(2026, 12, 1, 14, 50), clock: warsaw) == change(local(2026, 12, 1, 17, 0), .allowance(minutes: 30)))
        #expect(b.nextChange(at: local(2026, 12, 1, 17, 20), clock: warsaw) == change(local(2026, 12, 1, 18, 0), .inactive))
    }

    @Test func adjacentAndOverlappingSegmentsMerge() {
        let b = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 12 * 60),
                           Segment(day: 1, startMinute: 12 * 60, endMinute: 17 * 60),
                           Segment(day: 1, startMinute: 16 * 60, endMinute: 19 * 60)])
        #expect(b.nextChange(at: local(2026, 12, 1, 10, 0), clock: warsaw) == change(local(2026, 12, 1, 19, 0), .inactive))
    }

    @Test func segmentsWrapSundayMidnight() {
        let night = scheduled([Segment(start: 6 * 1440 + 22 * 60, end: 2 * 60)])  // Sun 22:00 → Mon 02:00
        #expect(night.nextChange(at: local(2026, 12, 6, 23, 0), clock: warsaw) == change(local(2026, 12, 7, 2, 0), .inactive))
        #expect(night.nextChange(at: local(2026, 12, 7, 1, 0), clock: warsaw) == change(local(2026, 12, 7, 2, 0), .inactive))
        #expect(night.nextChange(at: local(2026, 12, 5, 12, 0), clock: warsaw) == change(local(2026, 12, 6, 22, 0), .blocking))
        // Sunday evening and Monday morning as two segments are one run across the week boundary.
        let split = scheduled([Segment(day: 6, startMinute: 22 * 60, endMinute: 1440), Segment(day: 0, startMinute: 0, endMinute: 6 * 60)])
        #expect(split.nextChange(at: local(2026, 12, 6, 23, 0), clock: warsaw) == change(local(2026, 12, 7, 6, 0), .inactive))
    }

    @Test func outOfScheduleWaitsForTheNextStart() {
        let b = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60),
                           Segment(day: 3, startMinute: 15 * 60, endMinute: 16 * 60, breakRule: day)])
        #expect(b.nextChange(at: local(2026, 12, 1, 8, 0), clock: warsaw) == change(local(2026, 12, 1, 9, 0), .blocking))
        #expect(b.nextChange(at: local(2026, 12, 2, 8, 0), clock: warsaw) == change(local(2026, 12, 3, 15, 0), .allowance(minutes: 30)))
        #expect(b.nextChange(at: local(2026, 12, 4, 8, 0), clock: warsaw)  // Friday: next Tuesday
            == change(local(2026, 12, 8, 9, 0), .blocking))
    }

    /// `seconds` of use already counted in the day period of `b` starting at `dayStart`.
    func used(_ b: Block, _ seconds: TimeInterval, day dayStart: Date, reset: AllowanceReset = .day) -> UsageLedger {
        [AllowancePeriod(blockID: b.id, reset: reset, start: dayStart): seconds]
    }

    @Test func aUsedUpAllowanceComesBackAtTheResetOrEndsWithItsSegment() {
        let b = scheduled([Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60, breakRule: day),
                           Segment(start: 1 * 1440 + 20 * 60, end: 2 * 1440 + 2 * 60, breakRule: day)])  // Tue 20:00 → Wed 02:00
        let usage = used(b, 30 * 60, day: local(2026, 12, 1, 0, 0))
        // The segment ends before midnight: until then.
        #expect(b.nextChange(at: local(2026, 12, 1, 17, 30), usage: usage, clock: warsaw) == change(local(2026, 12, 1, 18, 0), .inactive))
        // Midnight comes first: a new day's allowance.
        #expect(b.nextChange(at: local(2026, 12, 1, 21, 0), usage: usage, clock: warsaw)
            == change(local(2026, 12, 2, 0, 0), .allowance(minutes: 30)))
        // Counting: the allowance runs to the end of the segment, across the reset.
        #expect(b.nextChange(at: local(2026, 12, 1, 21, 0), clock: warsaw) == change(local(2026, 12, 2, 2, 0), .inactive))
        // While the agent is silent every allowance counts as used up: no comeback at midnight.
        #expect(b.nextChange(at: local(2026, 12, 1, 21, 0), allowancesSuspended: true, clock: warsaw)
            == change(local(2026, 12, 2, 2, 0), .inactive))
    }

    @Test func aSharedPeriodUsedUpStaysUsedUpAcrossAllowanceSegments() {
        // 30 min/day 09:00–17:00 and 20 min/day 17:00–18:00 count in one day period: 30 min used is both used up.
        let b = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60, breakRule: day),
                           Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60, breakRule: .allowance(minutes: 20, reset: .day))])
        let usage = used(b, 30 * 60, day: local(2026, 12, 1, 0, 0))
        #expect(b.nextChange(at: local(2026, 12, 1, 16, 0), usage: usage, clock: warsaw) == change(local(2026, 12, 1, 18, 0), .inactive))
    }

    @Test func theComingAllowanceSaysWhatIsLeftOfItsPeriod() {
        // Blocking until 17:00, then 30 min/day; 10 min of today's were used in the morning.
        let b = scheduled([Segment(day: 1, startMinute: 8 * 60, endMinute: 9 * 60, breakRule: day),
                           Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60),
                           Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60, breakRule: day)])
        let usage = used(b, 10 * 60, day: local(2026, 12, 1, 0, 0))
        #expect(b.nextChange(at: local(2026, 12, 1, 14, 50), usage: usage, clock: warsaw)
            == change(local(2026, 12, 1, 17, 0), .allowance(minutes: 20)))
        // All of it used: the block stays blocked through the allowance segment.
        let all = used(b, 30 * 60, day: local(2026, 12, 1, 0, 0))
        #expect(b.nextChange(at: local(2026, 12, 1, 14, 50), usage: all, clock: warsaw) == change(local(2026, 12, 1, 18, 0), .inactive))
    }

    @Test func aSegmentResetAllowanceComesBackWithTheNextSegment() {
        let b = scheduled([Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60, breakRule: perSegment),
                           Segment(day: 1, startMinute: 18 * 60, endMinute: 19 * 60, breakRule: perSegment)])
        let usage = used(b, 30 * 60, day: local(2026, 12, 1, 17, 0), reset: .segment)
        #expect(b.nextChange(at: local(2026, 12, 1, 17, 30), usage: usage, clock: warsaw)
            == change(local(2026, 12, 1, 18, 0), .allowance(minutes: 30)))
        // Counting: allowance time runs on through both segments.
        #expect(b.nextChange(at: local(2026, 12, 1, 17, 30), clock: warsaw) == change(local(2026, 12, 1, 19, 0), .inactive))
    }

    @Test func continuousBlocksAndWholeWeekSchedulesNeverChange() {
        #expect(Block(name: "Always").nextChange(at: local(2026, 12, 1, 12, 0), clock: warsaw) == .never)
        let weekly = Block(name: "Weekly", continuousBreak: .allowance(minutes: 30, reset: .week))
        #expect(weekly.nextChange(at: local(2026, 12, 1, 12, 0), clock: warsaw) == .never)
        #expect(weekly.nextChange(at: local(2026, 12, 1, 12, 0), usage: used(weekly, 1800, day: local(2026, 11, 30, 0, 0), reset: .week),
                                  clock: warsaw) == change(local(2026, 12, 7, 0, 0), .allowance(minutes: 30)))
        let perDay = Block(name: "Daily", continuousBreak: perSegment)
        #expect(perDay.nextChange(at: local(2026, 12, 1, 12, 0), usage: used(perDay, 1800, day: local(2026, 12, 1, 0, 0), reset: .segment),
                                  clock: warsaw) == change(local(2026, 12, 2, 0, 0), .allowance(minutes: 30)))
        let week = scheduled((0..<7).map { Segment(day: $0, startMinute: 0, endMinute: 1440) })
        #expect(week.nextChange(at: local(2026, 12, 1, 12, 0), clock: warsaw) == .never)
        var off = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60)])
        off.enabled = false
        #expect(off.nextChange(at: local(2026, 12, 1, 8, 0), clock: warsaw) == .never)
    }

    @Test func daylightSavingDaysCountWallClockTime() {
        // 29 March 2026: 02:00 → 03:00 in Warsaw. Sunday 01:00–05:00 ends at 05:00, 2.5 h after 01:30.
        let spring = scheduled([Segment(day: 6, startMinute: 60, endMinute: 5 * 60)])
        let at = local(2026, 3, 29, 1, 30)
        #expect(spring.nextChange(at: at, clock: warsaw) == change(local(2026, 3, 29, 5, 0), .inactive))
        // 25 October 2026: 03:00 → 02:00. A Sunday-long block ends at Monday 00:00: 12 h after noon,
        // 24 h after 01:00 (23 h by the clock).
        let autumn = scheduled([Segment(day: 6, startMinute: 0, endMinute: 1440)])
        let noon = local(2026, 10, 25, 12, 0), one = local(2026, 10, 25, 1, 0)
        #expect(autumn.nextChange(at: noon, clock: warsaw) == change(noon.addingTimeInterval(12 * 3600), .inactive))
        #expect(autumn.nextChange(at: one, clock: warsaw) == change(one.addingTimeInterval(24 * 3600), .inactive))
    }

    @Test func theRepeatedAutumnHourEndsAtItsOwnOccurrence() {
        // Sunday 02:00–02:30 on 25 October 2026, asked in the second 02:15: it ends at the second 02:30.
        let b = scheduled([Segment(day: 6, startMinute: 2 * 60, endMinute: 2 * 60 + 30)])
        let first = local(2026, 10, 25, 2, 15)
        let second = first.addingTimeInterval(3600)
        #expect(warsaw.minuteOfWeek(second) == warsaw.minuteOfWeek(first))
        #expect(b.nextChange(at: second, clock: warsaw) == change(second.addingTimeInterval(15 * 60), .inactive))
    }

    @Test func aSegmentInTheSkippedSpringHourNeverStarts() {
        // Sunday 02:10–02:20 doesn't exist on 29 March 2026: the next start is a week later.
        let b = scheduled([Segment(day: 6, startMinute: 2 * 60 + 10, endMinute: 2 * 60 + 20)])
        #expect(b.nextChange(at: local(2026, 3, 29, 1, 30), clock: warsaw) == change(local(2026, 4, 5, 2, 10), .blocking))
    }

    @Test func aHeldSegmentEndsAsMuchLaterAsItsHoldLags() {
        let b = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60)])
        var clock = warsaw
        clock.holds = [RebootHold(since: local(2026, 12, 1, 16, 0), skipped: 2 * 3600)]
        // 18:30 by the clock, 16:30 held: the segment holds until 17:00 held, 19:00 by the clock.
        #expect(b.nextChange(at: local(2026, 12, 1, 18, 30), clock: clock) == change(local(2026, 12, 1, 19, 0), .inactive))
        // Inside the segment by the clock too: the hold still keeps it on until 17:30.
        clock.holds = [RebootHold(since: local(2026, 12, 1, 16, 0), skipped: 30 * 60)]
        #expect(b.nextChange(at: local(2026, 12, 1, 16, 45), clock: clock) == change(local(2026, 12, 1, 17, 30), .inactive))
    }

    @Test func aHoldKeepsOnlyItsOwnSegmentOccurrence() {
        // 09:00–17:00 and 17:00–18:00; held since 16:00 by 2 h. At 18:30 the hold keeps the first segment
        // until 17:00 held (19:00), not the adjacent one.
        let b = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60),
                           Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60)])
        var clock = warsaw
        clock.holds = [RebootHold(since: local(2026, 12, 1, 16, 0), skipped: 2 * 3600)]
        #expect(b.nextChange(at: local(2026, 12, 1, 18, 30), clock: clock) == change(local(2026, 12, 1, 19, 0), .inactive))
    }

    @Test func statusDecodesWithoutTheNextChange() throws {
        let old = BlockStatus(id: UUID(), name: "B", activity: .blocking, lock: .none)
        let data = try DaemonWire.encode(old)
        #expect(!String(decoding: data, as: UTF8.self).contains("next"))
        #expect(try DaemonWire.decode(BlockStatus.self, from: data) == old)
        for next in [change(local(2026, 12, 1, 17, 0), .allowance(minutes: 30)), .never] {
            var new = old
            new.next = next
            #expect(try DaemonWire.decode(BlockStatus.self, from: DaemonWire.encode(new)) == new)
        }
    }

    @Test func countdownsFollowTheMonotonicClockNotTheWallClock() {
        let anchor = DaemonTimeAnchor(at: local(2026, 12, 1, 14, 50), monotonic: 1000)
        #expect(anchor.now(monotonic: 1000 + 600) == local(2026, 12, 1, 15, 0))
        #expect(anchor.now(monotonic: 900) == local(2026, 12, 1, 14, 50))  // never before the status
        let a = DaemonTimeAnchor.monotonicNow(), b = DaemonTimeAnchor.monotonicNow()
        #expect(b >= a)
    }

    // MARK: Texts

    let cal = warsaw.calendar
    let now = local(2026, 12, 1, 14, 50)  // Tuesday

    func text(_ activity: BlockStatus.Activity, _ next: UpcomingChange?) -> [String] {
        StatusText.activity(BlockStatus(id: UUID(), name: "B", activity: activity, lock: .none, next: next), now: now, calendar: cal)
    }

    @Test func activityTexts() {
        #expect(text(.blocking, change(local(2026, 12, 1, 17, 0), .allowance(minutes: 30)))
            == ["blocking until 17:00 · 2 h 10 min left", "from 17:00: 30 min allowance"])
        #expect(text(.blocking, change(local(2026, 12, 1, 17, 0), .inactive)) == ["blocking until 17:00 · 2 h 10 min left"])
        #expect(text(.blocking, .never) == ["blocking (no end)"])
        #expect(text(.metering(remaining: 22 * 60 + 5), change(local(2026, 12, 1, 18, 0), .inactive)) == ["23 min left · until 18:00"])
        #expect(text(.metering(remaining: 600), .never) == ["10 min left"])
        #expect(text(.allowanceUsedUp, change(local(2026, 12, 2, 0, 0), .allowance(minutes: 30)))
            == ["allowance used up · back at 00:00 (in 9 h 10 min) · 30 min allowance"])
        #expect(text(.allowanceUsedUp, change(local(2026, 12, 1, 18, 0), .inactive)) == ["allowance used up · until 18:00 (in 3 h 10 min)"])
        #expect(text(.inactive, change(local(2026, 12, 1, 16, 50), .blocking)) == ["starts at 16:50 · in 2 h"])
        #expect(text(.inactive, change(local(2026, 12, 7, 8, 0), .allowance(minutes: 30)))
            == ["starts at Mon 08:00 · in 5 d 17 h · 30 min allowance"])
        #expect(text(.inactive, .never) == ["not active now"])
        #expect(text(.disabled, .never) == ["off"])
    }

    @Test func aDaemonThatDoesNotSayGetsThePlainState() {
        #expect(text(.blocking, nil) == ["blocking"])
        #expect(text(.metering(remaining: 600), nil) == ["10 min left"])
        #expect(text(.allowanceUsedUp, nil) == ["allowance used up"])
        #expect(text(.inactive, nil) == ["not active now"])
    }

    @Test func lockTextsCountDown() {
        #expect(StatusText.lock(.waiting(until: local(2026, 12, 1, 15, 2)), now: now, calendar: cal) == "unlocks at 15:02 (in 12 min)")
        #expect(StatusText.lock(.unlocked(until: local(2026, 12, 1, 15, 5)), now: now, calendar: cal) == "unlocked until 15:05 (15 min left)")
        #expect(StatusText.lock(.unlocked(until: nil), now: now, calendar: cal) == "unlockable now (lock window)")
        #expect(StatusText.lock(.unlocked(until: nil, untilLockedAgain: true), now: now, calendar: cal) == "unlocked · lock again any time")
        #expect(StatusText.lock(.locked, now: now, calendar: cal) == "locked")
    }

    @Test func durationsAndClockTimes() {
        #expect(StatusText.duration(0) == "0 min")
        #expect(StatusText.duration(-30) == "0 min")
        #expect(StatusText.duration(1) == "1 min")
        #expect(StatusText.duration(3600) == "1 h")
        #expect(StatusText.duration(3601) == "1 h 1 min")
        #expect(StatusText.duration(26 * 3600 + 120) == "1 d 2 h")
        #expect(StatusText.duration(48 * 3600) == "2 d")
        #expect(StatusText.clock(local(2026, 12, 1, 9, 5), now: now, calendar: cal) == "09:05")
        #expect(StatusText.clock(local(2026, 12, 2, 0, 0), now: now, calendar: cal) == "00:00")
        #expect(StatusText.clock(local(2026, 12, 2, 0, 30), now: now, calendar: cal) == "Wed 00:30")
        #expect(StatusText.clock(local(2026, 12, 6, 8, 0), now: now, calendar: cal) == "Sun 08:00")
    }
}
