import Foundation
import Testing
@testable import CornCore

@Suite struct NoticeTests {
    /// Runs a planner over `times` (one evaluation each) and returns the titles due at each; the notification
    /// centre takes every one unless `refuse` is set.
    func run(_ planner: inout NoticePlanner, _ blocks: [Block], usage: UsageLedger = [:], at times: [Date],
             refuse: Bool = false) -> [[String]] {
        let configuration = Configuration(blocks: blocks)
        return times.map { t in
            let policy = EffectivePolicy(configuration: configuration, at: t, usage: usage, clock: warsaw)
            let due = planner.due(policy: policy, clock: warsaw)
            for n in due { if refuse { planner.refused(n.key, handedOut: t, at: t) } else { planner.delivered(n.key, at: t) } }
            return due.map(\.title)
        }
    }

    /// The start notice's body at `at`.
    func startBody(_ block: Block, at: Date) -> String? {
        var p = NoticePlanner()
        let configuration = Configuration(blocks: [block])
        return p.due(policy: EffectivePolicy(configuration: configuration, at: at, clock: warsaw), clock: warsaw)
            .first { $0.title.hasSuffix(" started") }?.body
    }

    /// With a reboot hold a block can be in two allowance periods: the notice names the one the policy
    /// meters, the one with least left.
    @Test func anAllowanceNoticeNamesThePeriodBeingMetered() {
        let video = Block(name: "Video", mode: .scheduled, web: ["video.example"], segments: [
            Segment(day: 1, startMinute: 15 * 60, endMinute: 17 * 60, breakRule: .allowance(minutes: 10, reset: .segment)),
            Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60, breakRule: .allowance(minutes: 6, reset: .day)),
        ])
        let segment = AllowancePeriod(blockID: video.id, reset: .segment, start: local(2026, 12, 1, 15, 0))
        let day = AllowancePeriod(blockID: video.id, reset: .day, start: local(2026, 12, 1, 0, 0))
        var clock = warsaw
        clock.holds = [RebootHold(since: local(2026, 12, 1, 16, 0), skipped: 2 * 3600)]
        let at = local(2026, 12, 1, 18, 1)
        let policy = EffectivePolicy(configuration: Configuration(blocks: [video]), at: at, usage: [segment: 420, day: 300],
                                     clock: clock)
        guard case let .metering(metered, _) = policy.active.first?.state else { Issue.record("metering"); return }
        #expect(metered == day)
        var p = NoticePlanner()
        let low = p.due(policy: policy, clock: clock).filter { $0.key.hasPrefix("low/") }
        #expect(low.map(\.key) == ["low/\(video.id.uuidString)/day/\(Int(day.start.timeIntervalSince1970))"])
        #expect(low.map(\.title) == ["Video: 1 min left"])
    }

    /// A notice is posted only once the notification centre takes it: while in flight it isn't handed out
    /// again, a refused one comes back after the retry delay while it still applies (e.g. once notifications
    /// are allowed), and only delivered keys survive a restart.
    @Test func refusedNoticesAreRetriedAndOnlyDeliveredOnesCountAsPosted() throws {
        let video = Block(name: "Video", web: ["video.example"], continuousBreak: .allowance(minutes: 30, reset: .day))
        let t = local(2026, 12, 1, 18, 0)
        let period = try #require(video.allowancePeriod(at: t, clock: warsaw)).period
        let used: UsageLedger = [period: 1800]
        let configuration = Configuration(blocks: [video])
        func due(_ p: inout NoticePlanner, _ at: Date) -> [Notice] {
            p.due(policy: EffectivePolicy(configuration: configuration, at: at, usage: used, clock: warsaw), clock: warsaw)
        }
        var p = NoticePlanner()
        let first = due(&p, t)
        #expect(first.map(\.title) == ["Video: allowance used up"])
        #expect(due(&p, t + 1).isEmpty)  // in flight
        #expect(p.posted.isEmpty)
        p.refused(first[0].key, handedOut: t, at: t + 1)
        #expect(due(&p, t + 30).isEmpty)
        #expect(NoticePlanner(posted: p.posted).posted.isEmpty)  // a restart now would try it again
        let retry = due(&p, t + 61)
        #expect(retry.map(\.key) == first.map(\.key))
        p.delivered(retry[0].key, at: t + 62)
        #expect(due(&p, t + 200).isEmpty)
        var restarted = NoticePlanner(posted: p.posted)
        #expect(due(&restarted, t + 300).isEmpty)
        // A refused start notice is retried only while it is fresh.
        var q = NoticePlanner()
        #expect(run(&q, [focus], at: [local(2026, 12, 1, 17, 0)], refuse: true) == [["Focus started"]])
        #expect(run(&q, [focus], at: [local(2026, 12, 1, 17, 1) + 5]) == [["Focus started"]])
        var r = NoticePlanner()
        _ = run(&r, [focus], at: [local(2026, 12, 1, 17, 0)], refuse: true)
        #expect(run(&r, [focus], at: [local(2026, 12, 1, 17, 3)]) == [[]])
    }

    /// A refused notice waits twice as long after every refusal (60 s, 120 s, 240 s… at most an hour), comes
    /// back at once when the notification permission changes, and is forgotten as soon as it no longer applies.
    @Test func refusedNoticesBackOffAndComeBackWhenThePermissionChanges() throws {
        // A week period, so the hours of waiting below stay inside it.
        let video = Block(name: "Video", web: ["video.example"], continuousBreak: .allowance(minutes: 30, reset: .week))
        let t = local(2026, 12, 1, 18, 0)
        let period = try #require(video.allowancePeriod(at: t, clock: warsaw)).period
        let configuration = Configuration(blocks: [video])
        func due(_ p: inout NoticePlanner, _ at: Date, used: TimeInterval = 1800) -> [Notice] {
            p.due(policy: EffectivePolicy(configuration: configuration, at: at, usage: [period: used], clock: warsaw), clock: warsaw)
        }
        var p = NoticePlanner()
        let key = try #require(due(&p, t).first).key
        #expect(p.refusals(of: key) == 0)
        p.refused(key, handedOut: t, at: t)
        #expect(due(&p, t + 59).isEmpty)
        #expect(due(&p, t + 60).map(\.key) == [key])
        #expect(p.refusals(of: key) == 1)
        p.refused(key, handedOut: t + 60, at: t + 60)
        #expect(due(&p, t + 179).isEmpty)
        #expect(due(&p, t + 180).map(\.key) == [key])
        p.refused(key, handedOut: t + 180, at: t + 180)
        #expect(due(&p, t + 419).isEmpty)
        // Allowed in System Settings meanwhile: the next evaluation tries it again.
        p.permissionChanged(at: t + 200)
        #expect(due(&p, t + 201).map(\.key) == [key])
        #expect(p.refusals(of: key) == 3)
        // The wait stops growing at an hour.
        var at = t + 201
        for _ in 0..<10 {
            p.refused(key, handedOut: at, at: at)
            at = try #require(p.attempts[key]).until
            _ = due(&p, at)
        }
        p.refused(key, handedOut: at, at: at)
        #expect(p.attempts[key]?.until == at + NoticeTiming.retryLimit)
        // A notice in flight isn't touched by a permission change.
        _ = due(&p, at + NoticeTiming.retryLimit)
        p.permissionChanged(at: at + NoticeTiming.retryLimit + 1)
        #expect(due(&p, at + NoticeTiming.retryLimit + 2).isEmpty)
        p.refused(key, handedOut: at + NoticeTiming.retryLimit, at: at + NoticeTiming.retryLimit + 2)
        // The allowance has time again (e.g. its use was corrected): the refused notice no longer applies and
        // is dropped; nothing of it is left to retry.
        #expect(due(&p, at + NoticeTiming.retryLimit + 3, used: 0).isEmpty)
        #expect(p.attempts.isEmpty)
        #expect(p.refusals(of: key) == 0)
    }

    /// A notice handed out whose result never comes back (the completion was lost) counts as refused after
    /// `NoticeTiming.answerTimeout`, so it is retried with the backoff instead of staying in flight forever.
    @Test func aNoticeWithoutAnAnswerCountsAsRefused() throws {
        let video = Block(name: "Video", web: ["video.example"], continuousBreak: .allowance(minutes: 30, reset: .week))
        let t = local(2026, 12, 1, 18, 0)
        let period = try #require(video.allowancePeriod(at: t, clock: warsaw)).period
        let configuration = Configuration(blocks: [video])
        func due(_ p: inout NoticePlanner, _ at: Date) -> [Notice] {
            p.due(policy: EffectivePolicy(configuration: configuration, at: at, usage: [period: 1800], clock: warsaw), clock: warsaw)
        }
        var p = NoticePlanner()
        let key = try #require(due(&p, t).first).key
        #expect(due(&p, t + NoticeTiming.answerTimeout - 1).isEmpty)  // still in flight
        #expect(p.attempts[key]?.until == .distantFuture)
        // No answer by the timeout: refused at that moment, so the first retry comes a minute later.
        #expect(due(&p, t + NoticeTiming.answerTimeout).isEmpty)
        #expect(p.refusals(of: key) == 1)
        #expect(due(&p, t + NoticeTiming.answerTimeout + NoticeTiming.retryAfter - 1).isEmpty)
        #expect(due(&p, t + NoticeTiming.answerTimeout + NoticeTiming.retryAfter).map(\.key) == [key])
        // A late answer still counts.
        p.delivered(key, at: t + 200)
        #expect(due(&p, t + 300).isEmpty)
        #expect(p.attempts.isEmpty)
    }

    /// A refusal answers one hand-out: one that comes back after the timeout already counted it, or after the
    /// retry was handed out, changes nothing; the retry's own refusal still counts.
    @Test func aLateRefusalDoesNotOverwriteARetryInFlight() throws {
        let video = Block(name: "Video", web: ["video.example"], continuousBreak: .allowance(minutes: 30, reset: .week))
        let t = local(2026, 12, 1, 18, 0)
        let period = try #require(video.allowancePeriod(at: t, clock: warsaw)).period
        let configuration = Configuration(blocks: [video])
        func due(_ p: inout NoticePlanner, _ at: Date) -> [Notice] {
            p.due(policy: EffectivePolicy(configuration: configuration, at: at, usage: [period: 1800], clock: warsaw), clock: warsaw)
        }
        var p = NoticePlanner()
        let key = try #require(due(&p, t).first).key
        // No answer by the timeout: counted as refused once.
        #expect(due(&p, t + NoticeTiming.answerTimeout).isEmpty)
        #expect(p.refusals(of: key) == 1)
        let retryAt = try #require(p.attempts[key]).until
        // The first post's refusal arrives late, before the retry: already counted.
        p.refused(key, handedOut: t, at: t + NoticeTiming.answerTimeout + 5)
        #expect(p.refusals(of: key) == 1)
        #expect(p.attempts[key]?.until == retryAt)
        // The retry is handed out; the first post's refusal arrives again, later still: the retry stays in flight.
        #expect(due(&p, retryAt).map(\.key) == [key])
        p.refused(key, handedOut: t, at: retryAt + 5)
        #expect(p.attempts[key]?.until == .distantFuture)
        #expect(p.refusals(of: key) == 1)
        #expect(due(&p, retryAt + 10).isEmpty)
        // The retry's own refusal counts.
        p.refused(key, handedOut: retryAt, at: retryAt + 10)
        #expect(p.refusals(of: key) == 2)
        #expect(p.attempts[key]?.until == retryAt + 10 + 2 * NoticeTiming.retryAfter)
        // After a delivery a refusal of an older hand-out changes nothing.
        #expect(due(&p, retryAt + 10 + 2 * NoticeTiming.retryAfter).map(\.key) == [key])
        p.delivered(key, at: retryAt + 300)
        p.refused(key, handedOut: retryAt + 10 + 2 * NoticeTiming.retryAfter, at: retryAt + 301)
        #expect(p.attempts.isEmpty)
        #expect(due(&p, retryAt + 400).isEmpty)
    }

    /// The exact trace of a configuration edit landing between two reads: an unlocked continuous block blocks
    /// without an allowance, then a 30-minute allowance is added. The agent's policy and the configuration the
    /// planner reads come from one daemon state, so no "allowance used up" goes out with all 30 minutes left,
    /// and the real one goes out once the allowance is spent.
    @Test func noticesReadTheConfigurationThePolicyCameFrom() throws {
        let t = local(2026, 12, 1, 18, 0)
        let plain = Block(name: "Video", web: ["video.example"])
        var edited = plain
        edited.continuousBreak = .allowance(minutes: 30, reset: .day)
        var account = UsageAccount()
        var p = NoticePlanner()
        account.update(DaemonState(configuration: Configuration(blocks: [plain])))
        // The tick reads its policy; then, before the notices are worked out, the feed installs the edit.
        let before = try #require(account.policy(at: t, clock: warsaw))
        #expect(before.active.first?.isBlocking == true)
        account.update(DaemonState(configuration: Configuration(blocks: [edited])))
        // The retained old policy still carries the configuration it was worked out from, not the edit: no
        // false "allowance used up" with all 30 minutes left.
        #expect(account.state?.configuration.blocks == [edited])
        #expect(before.configuration.blocks == [plain])
        #expect(p.due(policy: before, clock: warsaw).isEmpty)
        // The next tick's single snapshot pairs the new policy with its own configuration.
        let after = try #require(account.policy(at: t + 1, clock: warsaw))
        #expect(after.configuration.blocks == [edited])
        #expect(p.due(policy: after, clock: warsaw).isEmpty)
        #expect(p.posted.isEmpty)
        // The allowance is spent: the genuine notice goes out, as it isn't suppressed by a false one.
        let period = try #require(edited.allowancePeriod(at: t, clock: warsaw)).period
        account.update(DaemonState(configuration: Configuration(blocks: [edited]), usage: [period: 1800]))
        let spent = try #require(account.policy(at: t + 1800, clock: warsaw))
        let out = p.due(policy: spent, clock: warsaw)
        #expect(out.map(\.title) == ["Video: allowance used up"])
    }

    /// End times across DST in Europe/Warsaw: Sunday 01:00–04:00 ends at 04:00 local on the spring day
    /// (29 March 2026, two hours after it starts) and on the autumn day (25 October 2026, four hours after).
    @Test func endTimesFollowTheCalendarAcrossDST() throws {
        let night = Block(name: "Night", mode: .scheduled, web: ["n.example"],
                          segments: [Segment(day: 6, startMinute: 60, endMinute: 4 * 60)])
        let spring = local(2026, 3, 29, 1, 0), autumn = local(2026, 10, 25, 1, 0)
        #expect(startBody(night, at: spring) == "Blocking until 04:00.")
        #expect(night.runEnd(at: spring, clock: warsaw) == spring + 2 * 3600)
        #expect(startBody(night, at: autumn) == "Blocking until 04:00.")
        #expect(night.runEnd(at: autumn, clock: warsaw) == autumn + 4 * 3600)
        var p = NoticePlanner()
        #expect(run(&p, [night], at: [autumn + 4 * 3600 - 60, autumn + 4 * 3600]) == [[], ["Night ended"]])
    }

    /// Sunday 02:00–02:30 on 25 October 2026 in Europe/Warsaw runs twice: 02:00 CEST and, after the clocks go
    /// back, 02:00 CET. Each run gets its warning, start and end.
    @Test func aRepeatedHourGivesEachRunItsNotices() {
        let block = Block(name: "Twice", mode: .scheduled, web: ["t.example"],
                          segments: [Segment(day: 6, startMinute: 2 * 60, endMinute: 2 * 60 + 30)])
        let midnight = local(2026, 10, 25, 0, 0)  // 00:00 CEST
        func at(_ hours: Double) -> Date { midnight + hours * 3600 }
        var p = NoticePlanner(leadMinutes: 5)
        let times = [at(2) - 300, at(2), at(2.5), at(3) - 300, at(3), at(3.5)]
        #expect(run(&p, [block], at: times) == [["Twice starts in 5 min"], ["Twice started"], ["Twice ended"],
                                                 ["Twice starts in 5 min"], ["Twice started"], ["Twice ended"]])
        #expect(warsaw.hourMinute(at(3)) == "02:00")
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
        let notice = try #require(q.due(policy: EffectivePolicy(configuration: configuration, at: at, clock: warsaw),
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
        let notices = p.due(policy: EffectivePolicy(configuration: configuration, at: at, clock: warsaw), clock: warsaw)
        #expect(notices.map(\.body) == ["Counting its allowance until 23:00."])
        // Used up already (a day allowance spent in an earlier segment): the start says it blocks.
        var used = evening
        used.segments[0].breakRule = .allowance(minutes: 20, reset: .day)
        let day = try #require(used.allowancePeriod(at: at, clock: warsaw)).period
        var q = NoticePlanner()
        let spent = Configuration(blocks: [used])
        let blocking = q.due(policy: EffectivePolicy(configuration: spent, at: at, usage: [day: 1200], clock: warsaw), clock: warsaw)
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
