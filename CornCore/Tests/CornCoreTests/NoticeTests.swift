import Foundation
import Testing
@testable import CornCore

@Suite struct NoticeTests {
    /// Runs a planner over `times` (one evaluation each) and returns the titles posted at each.
    func run(_ planner: inout NoticePlanner, _ blocks: [Block], usage: UsageLedger = [:], at times: [Date]) -> [[String]] {
        let configuration = Configuration(blocks: blocks)
        return times.map { t in
            let policy = EffectivePolicy(configuration: configuration, at: t, usage: usage, clock: warsaw)
            return planner.due(configuration: configuration, policy: policy, clock: warsaw).map(\.title)
        }
    }

    /// Tuesday 17:00–19:00 blocking, 19:00–20:00 blocking too (one stretch of activity).
    let focus = Block(name: "Focus", mode: .scheduled, web: ["focus.example"],
                      segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 19 * 60),
                                 Segment(day: 1, startMinute: 19 * 60, endMinute: 20 * 60)])

    @Test func warnsBeforeAStartOnceAtTheLeadTime() {
        var p = NoticePlanner(leadMinutes: 5)
        let posted = run(&p, [focus], at: [local(2026, 12, 1, 16, 54), local(2026, 12, 1, 16, 55), local(2026, 12, 1, 16, 55) + 30,
                                           local(2026, 12, 1, 16, 58)])
        #expect(posted == [[], ["Focus starts in 5 min"], [], []])
        // The adjacent segment at 19:00 is not a new start.
        #expect(run(&p, [focus], at: [local(2026, 12, 1, 18, 56)]) == [[]])
        // A longer lead warns earlier.
        var early = NoticePlanner(leadMinutes: 15)
        #expect(run(&early, [focus], at: [local(2026, 12, 1, 16, 44), local(2026, 12, 1, 16, 45)]) == [[], ["Focus starts in 15 min"]])
    }

    @Test func announcesStartAndEndOnce() throws {
        var p = NoticePlanner()
        let posted = run(&p, [focus], at: [local(2026, 12, 1, 17, 0), local(2026, 12, 1, 17, 0) + 1, local(2026, 12, 1, 19, 0),
                                           local(2026, 12, 1, 19, 59), local(2026, 12, 1, 20, 0), local(2026, 12, 1, 20, 1)])
        #expect(posted == [["Focus started"], [], [], [], ["Focus ended"], []])
        var q = NoticePlanner()
        let configuration = Configuration(blocks: [focus])
        let at = local(2026, 12, 1, 17, 0)
        let notice = try #require(q.due(configuration: configuration, policy: EffectivePolicy(configuration: configuration, at: at, clock: warsaw),
                                        clock: warsaw).first)
        #expect(notice.body == "Blocking until 20:00.")
    }

    /// An agent that starts long after a start or end doesn't announce it late; a disabled or continuous block
    /// never starts or ends on its own.
    @Test func staleOrUnscheduledChangesAreNotAnnounced() {
        var p = NoticePlanner()
        #expect(run(&p, [focus], at: [local(2026, 12, 1, 17, 10), local(2026, 12, 1, 20, 3)]) == [[], []])
        var off = focus
        off.enabled = false
        var q = NoticePlanner()
        #expect(run(&q, [off], at: [local(2026, 12, 1, 16, 55), local(2026, 12, 1, 17, 0), local(2026, 12, 1, 20, 0)]) == [[], [], []])
        var r = NoticePlanner()
        #expect(run(&r, [Block(name: "Always", web: ["a.example"])], at: [local(2026, 12, 1, 17, 0)]) == [[]])
    }

    @Test func warnsWhenAnAllowanceRunsLowAndWhenItRunsOut() throws {
        let video = Block(name: "Video", web: ["video.example"], continuousBreak: .allowance(minutes: 30, reset: .day))
        let t = local(2026, 12, 1, 18, 0)
        let period = try #require(video.allowancePeriod(at: t, clock: warsaw)).period
        var p = NoticePlanner(leadMinutes: 5)
        #expect(run(&p, [video], usage: [period: 1400], at: [t]) == [[]])
        #expect(run(&p, [video], usage: [period: 1500], at: [t + 1]) == [["Video: 5 min left"]])
        #expect(run(&p, [video], usage: [period: 1700], at: [t + 2]) == [[]])
        #expect(run(&p, [video], usage: [period: 1800], at: [t + 3]) == [["Video: allowance used up"]])
        #expect(run(&p, [video], usage: [period: 1800], at: [t + 4]) == [[]])
        // The next day is a new period: both may come again.
        let tomorrow = try #require(video.allowancePeriod(at: t + 86400, clock: warsaw)).period
        #expect(run(&p, [video], usage: [tomorrow: 1800], at: [t + 86400]) == [["Video: allowance used up"]])
        // Blocks whose IDs share a prefix each get their own notice.
        let a = Block(id: UUID(uuidString: "0E6C1D8A-0000-4000-8000-0000000000B1")!, name: "A", web: ["a.example"],
                      continuousBreak: .allowance(minutes: 1, reset: .week))
        var b = a
        b.id = UUID(uuidString: "0E6C1D8A-0000-4000-8000-0000000000B2")!
        b.name = "B"
        let used: UsageLedger = [try #require(a.allowancePeriod(at: t, clock: warsaw)).period: 60,
                                 try #require(b.allowancePeriod(at: t, clock: warsaw)).period: 60]
        var both = NoticePlanner()
        #expect(run(&both, [a, b], usage: used, at: [t]) == [["A: allowance used up", "B: allowance used up"]])
        // An allowance no longer than the lead time doesn't warn the moment it starts.
        let short = Block(name: "Short", web: ["s.example"], continuousBreak: .allowance(minutes: 5, reset: .day))
        var q = NoticePlanner(leadMinutes: 5)
        #expect(run(&q, [short], at: [t]) == [[]])
    }

    /// A block whose allowance counts announces its start as counting, and its periods' warnings separately.
    @Test func scheduledAllowanceStartsCounting() throws {
        let evening = Block(name: "Evening", mode: .scheduled, web: ["e.example"],
                            segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60, breakRule: .allowance(minutes: 20, reset: .segment))])
        var p = NoticePlanner()
        let configuration = Configuration(blocks: [evening])
        let at = local(2026, 12, 1, 17, 0)
        let notices = p.due(configuration: configuration, policy: EffectivePolicy(configuration: configuration, at: at, clock: warsaw), clock: warsaw)
        #expect(notices.map(\.body) == ["Counting its allowance until 23:00."])
        // Used up already (a day allowance spent in an earlier segment): the start says it blocks.
        var used = evening
        used.segments[0].breakRule = .allowance(minutes: 20, reset: .day)
        let day = try #require(used.allowancePeriod(at: at, clock: warsaw)).period
        var q = NoticePlanner()
        let spent = Configuration(blocks: [used])
        let blocking = q.due(configuration: spent, policy: EffectivePolicy(configuration: spent, at: at, usage: [day: 1200], clock: warsaw),
                             clock: warsaw)
        #expect(blocking.map(\.body) == ["Blocking until 23:00.", "Its rules block until the allowance resets."])
    }

    /// The posted keys outlive the agent: a planner started from them posts nothing again, and keys older
    /// than the ledger's retention are dropped.
    @Test func restartDoesNotRepeatNotices() {
        var first = NoticePlanner()
        #expect(run(&first, [focus], at: [local(2026, 12, 1, 16, 55), local(2026, 12, 1, 17, 0)]) == [["Focus starts in 5 min"], ["Focus started"]])
        var second = NoticePlanner(posted: first.posted)
        #expect(run(&second, [focus], at: [local(2026, 12, 1, 16, 56), local(2026, 12, 1, 17, 1)]) == [[], []])
        _ = run(&second, [focus], at: [local(2026, 12, 10, 12, 0)])
        #expect(second.posted.isEmpty)
    }

    /// The menu bar shows the least allowance left among the active blocks counting one.
    @Test func menuBarShowsTheLeastAllowanceLeft() {
        func status(_ activities: [BlockStatus.Activity]) -> StatusReport {
            StatusReport(at: .now, blocks: activities.map { BlockStatus(id: UUID(), name: "B", activity: $0, lock: .none) })
        }
        #expect(status([.blocking, .inactive, .allowanceUsedUp]).leastAllowanceLeft == nil)
        #expect(status([.metering(remaining: 600), .blocking, .metering(remaining: 90)]).leastAllowanceLeft == 90)
    }
}
