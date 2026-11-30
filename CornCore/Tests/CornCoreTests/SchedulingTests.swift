import Foundation
import Testing
@testable import CornCore

let warsaw: WeekClock = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Europe/Warsaw")!
    return WeekClock(calendar: c)
}()

func local(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int = 0) -> Date {
    warsaw.calendar.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
}

@Suite struct SchedulingTests {
    @Test func minuteOfWeekStartsMonday() {
        #expect(warsaw.minuteOfWeek(local(2026, 11, 30, 0, 0)) == 0)  // Monday
        #expect(warsaw.minuteOfWeek(local(2026, 12, 1, 9, 30)) == 1440 + 570)
        #expect(warsaw.minuteOfWeek(local(2026, 12, 6, 23, 59)) == minutesPerWeek - 1)  // Sunday
    }

    @Test func segmentContainsAndWraps() {
        let mon = Segment(day: 0, startMinute: 17 * 60, endMinute: 1440)
        #expect(mon.contains(minuteOfWeek: 17 * 60))
        #expect(!mon.contains(minuteOfWeek: 1440))
        #expect(mon.duration == 7 * 60)
        let sundayNight = Segment(start: 6 * 1440 + 22 * 60, end: 2 * 60)  // Sun 22:00 → Mon 02:00
        #expect(sundayNight.wraps)
        #expect(sundayNight.contains(minuteOfWeek: 6 * 1440 + 23 * 60))
        #expect(sundayNight.contains(minuteOfWeek: 60))
        #expect(!sundayNight.contains(minuteOfWeek: 3 * 60))
        #expect(sundayNight.duration == 4 * 60)
        let sunday = Segment(day: 6, startMinute: 0, endMinute: 1440)
        #expect(sunday.end == 0 && sunday.duration == 1440)
    }

    @Test func activation() {
        let b = Block(name: "Evenings", mode: .scheduled,
                      segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 1440, breakRule: .allowance(minutes: 5, reset: .segment))])
        #expect(b.activation(at: local(2026, 12, 1, 16, 59), clock: warsaw) == nil)
        let a = b.activation(at: local(2026, 12, 1, 18, 0), clock: warsaw)
        #expect(a?.segmentIndex == 0)
        #expect(a?.segmentStart == local(2026, 12, 1, 17, 0))
        var off = b
        off.enabled = false
        #expect(off.activation(at: local(2026, 12, 1, 18, 0), clock: warsaw) == nil)
        #expect(Block(name: "Always").activation(at: .now) != nil)
    }

    @Test func wrappingSegmentStartsLastWeek() {
        let b = Block(name: "Night", mode: .scheduled, segments: [Segment(start: 6 * 1440 + 22 * 60, end: 2 * 60)])
        let a = b.activation(at: local(2026, 11, 30, 1, 0), clock: warsaw)  // Monday 01:00
        #expect(a?.segmentStart == local(2026, 11, 29, 22, 0))
    }

    @Test func allowancePeriods() {
        let id = UUID()
        func block(_ reset: AllowanceReset) -> Block {
            Block(id: id, name: "x", mode: .scheduled,
                  segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 1440, breakRule: .allowance(minutes: 10, reset: reset))])
        }
        let t = local(2026, 12, 1, 20, 0)
        #expect(block(.segment).allowancePeriod(at: t, clock: warsaw)?.period.start == local(2026, 12, 1, 17, 0))
        #expect(block(.day).allowancePeriod(at: t, clock: warsaw)?.period.start == local(2026, 12, 1, 0, 0))
        #expect(block(.week).allowancePeriod(at: t, clock: warsaw)?.period.start == local(2026, 11, 30, 0, 0))
        #expect(block(.day).allowancePeriod(at: t, clock: warsaw)?.minutes == 10)
        let continuous = Block(id: id, name: "c", continuousBreak: .allowance(minutes: 10, reset: .day))
        #expect(continuous.allowancePeriod(at: t, clock: warsaw)?.period.start == local(2026, 12, 1, 0, 0))
    }

    @Test func dstWeekKeepsWallClockTimes() {
        // 2026-10-25 is the end of DST in Poland (Sunday, 03:00 → 02:00).
        let b = Block(name: "Sun", mode: .scheduled, segments: [Segment(day: 6, startMinute: 17 * 60, endMinute: 1440)])
        let a = b.activation(at: local(2026, 10, 25, 18, 0), clock: warsaw)
        #expect(a?.segmentStart == local(2026, 10, 25, 17, 0))
    }

    @Test func overlaps() {
        let b = Block(name: "o", mode: .scheduled, segments: [
            Segment(day: 0, startMinute: 0, endMinute: 600),
            Segment(day: 0, startMinute: 500, endMinute: 700),
            Segment(day: 1, startMinute: 0, endMinute: 60),
        ])
        #expect(b.overlappingSegments == [0, 1])
    }
}
