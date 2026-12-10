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

    @Test func blockingEndsWhereTheAllowanceStarts() {
        let b = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60),
                           Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60, breakRule: day)])
        #expect(b.nextChange(at: local(2026, 12, 1, 14, 50), clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 1, 17, 0), then: .allowance(minutes: 30)))
        #expect(b.nextChange(at: local(2026, 12, 1, 17, 20), clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 1, 18, 0), then: .inactive))
    }

    @Test func adjacentAndOverlappingSegmentsMerge() {
        let b = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 12 * 60),
                           Segment(day: 1, startMinute: 12 * 60, endMinute: 17 * 60),
                           Segment(day: 1, startMinute: 16 * 60, endMinute: 19 * 60)])
        #expect(b.nextChange(at: local(2026, 12, 1, 10, 0), clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 1, 19, 0), then: .inactive))
    }

    @Test func segmentsWrapSundayMidnight() {
        let night = scheduled([Segment(start: 6 * 1440 + 22 * 60, end: 2 * 60)])  // Sun 22:00 → Mon 02:00
        #expect(night.nextChange(at: local(2026, 12, 6, 23, 0), clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 7, 2, 0), then: .inactive))
        #expect(night.nextChange(at: local(2026, 12, 7, 1, 0), clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 7, 2, 0), then: .inactive))
        #expect(night.nextChange(at: local(2026, 12, 5, 12, 0), clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 6, 22, 0), then: .blocking))
        // Sunday evening and Monday morning as two segments are one run across the week boundary.
        let split = scheduled([Segment(day: 6, startMinute: 22 * 60, endMinute: 1440), Segment(day: 0, startMinute: 0, endMinute: 6 * 60)])
        #expect(split.nextChange(at: local(2026, 12, 6, 23, 0), clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 7, 6, 0), then: .inactive))
    }

    @Test func outOfScheduleWaitsForTheNextStart() {
        let b = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60),
                           Segment(day: 3, startMinute: 15 * 60, endMinute: 16 * 60, breakRule: day)])
        #expect(b.nextChange(at: local(2026, 12, 1, 8, 0), clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 1, 9, 0), then: .blocking))
        #expect(b.nextChange(at: local(2026, 12, 2, 8, 0), clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 3, 15, 0), then: .allowance(minutes: 30)))
        #expect(b.nextChange(at: local(2026, 12, 4, 8, 0), clock: warsaw)  // Friday: next Tuesday
            == ScheduleChange(at: local(2026, 12, 8, 9, 0), then: .blocking))
    }

    @Test func aUsedUpAllowanceComesBackAtTheResetOrEndsWithItsSegment() {
        let b = scheduled([Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60, breakRule: day),
                           Segment(start: 1 * 1440 + 20 * 60, end: 2 * 1440 + 2 * 60, breakRule: day)])  // Tue 20:00 → Wed 02:00
        // The segment ends before midnight: until then.
        #expect(b.nextChange(at: local(2026, 12, 1, 17, 30), usedUp: true, clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 1, 18, 0), then: .inactive))
        // Midnight comes first: a new day's allowance.
        #expect(b.nextChange(at: local(2026, 12, 1, 21, 0), usedUp: true, clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 2, 0, 0), then: .allowance(minutes: 30)))
        // Counting: the allowance runs to the end of the segment.
        #expect(b.nextChange(at: local(2026, 12, 1, 21, 0), clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 2, 2, 0), then: .inactive))
    }

    @Test func aSegmentResetAllowanceEndsWithEachSegment() {
        let b = scheduled([Segment(day: 1, startMinute: 17 * 60, endMinute: 18 * 60, breakRule: perSegment),
                           Segment(day: 1, startMinute: 18 * 60, endMinute: 19 * 60, breakRule: perSegment)])
        #expect(b.nextChange(at: local(2026, 12, 1, 17, 30), usedUp: true, clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 1, 18, 0), then: .allowance(minutes: 30)))
        #expect(b.nextChange(at: local(2026, 12, 1, 17, 30), clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 1, 18, 0), then: .allowance(minutes: 30)))
    }

    @Test func continuousBlocksAndWholeWeekSchedulesHaveNoEnd() {
        #expect(Block(name: "Always").nextChange(at: local(2026, 12, 1, 12, 0), clock: warsaw) == nil)
        let allowance = Block(name: "Daily", continuousBreak: .allowance(minutes: 30, reset: .week))
        #expect(allowance.nextChange(at: local(2026, 12, 1, 12, 0), clock: warsaw) == nil)
        #expect(allowance.nextChange(at: local(2026, 12, 1, 12, 0), usedUp: true, clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 7, 0, 0), then: .allowance(minutes: 30)))
        let perDay = Block(name: "Daily", continuousBreak: perSegment)
        #expect(perDay.nextChange(at: local(2026, 12, 1, 12, 0), usedUp: true, clock: warsaw)
            == ScheduleChange(at: local(2026, 12, 2, 0, 0), then: .allowance(minutes: 30)))
        let week = scheduled((0..<7).map { Segment(day: $0, startMinute: 0, endMinute: 1440) })
        #expect(week.nextChange(at: local(2026, 12, 1, 12, 0), clock: warsaw) == nil)
        var off = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60)])
        off.enabled = false
        #expect(off.nextChange(at: local(2026, 12, 1, 8, 0), clock: warsaw) == nil)
    }

    @Test func daylightSavingDaysCountWallClockTime() {
        // 29 March 2026: 02:00 → 03:00 in Warsaw. Sunday 01:00–05:00 ends at 05:00, 2.5 h after 01:30.
        let spring = scheduled([Segment(day: 6, startMinute: 60, endMinute: 5 * 60)])
        let at = local(2026, 3, 29, 1, 30)
        let change = spring.nextChange(at: at, clock: warsaw)
        #expect(change == ScheduleChange(at: local(2026, 3, 29, 5, 0), then: .inactive))
        #expect(change?.at.timeIntervalSince(at) == 2.5 * 3600)
        // 25 October 2026: 03:00 → 02:00. A Sunday-long block ends at Monday 00:00: 12 h after noon, 24 h after 01:00 (23 h by the clock).
        let autumn = scheduled([Segment(day: 6, startMinute: 0, endMinute: 1440)])
        let noon = local(2026, 10, 25, 12, 0)
        #expect(autumn.nextChange(at: noon, clock: warsaw)?.at.timeIntervalSince(noon) == 12.0 * 3600)
        #expect(autumn.nextChange(at: local(2026, 10, 25, 1, 0), clock: warsaw)?.at.timeIntervalSince(local(2026, 10, 25, 1, 0)) == 24.0 * 3600)
    }

    @Test func aHeldSegmentEndsAsMuchLaterAsItsHoldLags() {
        let b = scheduled([Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60)])
        var clock = warsaw
        clock.holds = [RebootHold(since: local(2026, 12, 1, 16, 0), skipped: 2 * 3600)]
        // 18:30 by the clock, 16:30 held: the segment holds until 17:00 held, 19:00 by the clock.
        #expect(b.nextChange(at: local(2026, 12, 1, 18, 30), clock: clock)
            == ScheduleChange(at: local(2026, 12, 1, 19, 0), then: .inactive))
    }

    @Test func statusDecodesWithoutTheNextChange() throws {
        let old = BlockStatus(id: UUID(), name: "B", activity: .blocking, lock: .none)
        let data = try DaemonWire.encode(old)
        #expect(!String(decoding: data, as: UTF8.self).contains("next"))
        #expect(try DaemonWire.decode(BlockStatus.self, from: data) == old)
        var new = old
        new.next = ScheduleChange(at: local(2026, 12, 1, 17, 0), then: .allowance(minutes: 30))
        #expect(try DaemonWire.decode(BlockStatus.self, from: DaemonWire.encode(new)) == new)
    }

    // MARK: Texts

    let cal = warsaw.calendar
    let now = local(2026, 12, 1, 14, 50)  // Tuesday

    func text(_ activity: BlockStatus.Activity, _ next: ScheduleChange?) -> [String] {
        StatusText.activity(BlockStatus(id: UUID(), name: "B", activity: activity, lock: .none, next: next), now: now, calendar: cal)
    }

    @Test func activityTexts() {
        #expect(text(.blocking, ScheduleChange(at: local(2026, 12, 1, 17, 0), then: .allowance(minutes: 30)))
            == ["blocking until 17:00 · 2 h 10 min left", "from 17:00: 30 min allowance"])
        #expect(text(.blocking, ScheduleChange(at: local(2026, 12, 1, 17, 0), then: .inactive)) == ["blocking until 17:00 · 2 h 10 min left"])
        #expect(text(.blocking, nil) == ["blocking (no end)"])
        #expect(text(.metering(remaining: 22 * 60 + 5), ScheduleChange(at: local(2026, 12, 1, 18, 0), then: .inactive))
            == ["23 min left · until 18:00"])
        #expect(text(.metering(remaining: 600), nil) == ["10 min left"])
        #expect(text(.allowanceUsedUp, ScheduleChange(at: local(2026, 12, 2, 0, 0), then: .allowance(minutes: 30)))
            == ["allowance used up · back at 00:00 (in 9 h 10 min)"])
        #expect(text(.allowanceUsedUp, ScheduleChange(at: local(2026, 12, 1, 18, 0), then: .inactive))
            == ["allowance used up · until 18:00 (in 3 h 10 min)"])
        #expect(text(.inactive, ScheduleChange(at: local(2026, 12, 1, 16, 50), then: .blocking)) == ["starts at 16:50 · in 2 h"])
        #expect(text(.inactive, ScheduleChange(at: local(2026, 12, 7, 8, 0), then: .allowance(minutes: 30)))
            == ["starts at Mon 08:00 · in 5 d 17 h · 30 min allowance"])
        #expect(text(.inactive, nil) == ["not active now"])
        #expect(text(.disabled, nil) == ["off"])
    }

    @Test func lockTextsCountDown() {
        #expect(StatusText.lock(.waiting(until: local(2026, 12, 1, 15, 2)), now: now, calendar: cal) == "unlocks at 15:02 (in 12 min)")
        #expect(StatusText.lock(.unlocked(until: local(2026, 12, 1, 15, 5)), now: now, calendar: cal) == "unlocked until 15:05 (15 min left)")
        #expect(StatusText.lock(.unlocked(until: nil), now: now, calendar: cal) == "unlockable now (lock window)")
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
