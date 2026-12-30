@testable import CornAgent
@testable import CornCore
import Foundation
import Testing

@Suite struct ReadPlanTests {
    let clock = WeekClock(calendar: Calendar(identifier: .gregorian))
    let t0 = Date(timeIntervalSince1970: 1_799_150_400)
    let news = Block(name: "News", web: ["site.test/news"])
    let reading = Block(name: "Reading", web: ["site.test"], continuousBreak: .allowance(minutes: 30, reset: .day))

    func policy(_ blocks: [Block], at: Date) -> EffectivePolicy {
        EffectivePolicy(configuration: Configuration(blocks: blocks), at: at, clock: clock)
    }

    @Test func browsersAreReadAfterAChangeAndOtherwiseOnlyByTheSafetyPoll() {
        var plan = ReadPlan()
        let answered = [Int32(10): ReadPlan.Browser(answered: true, lastRead: t0), 20: ReadPlan.Browser(answered: true, lastRead: t0)]
        // The first tick reads everything.
        #expect(plan.due(at: t0, policy: policy([news], at: t0), browsers: answered, front: 10, away: false).all)
        // Nothing changed: nothing is read until the safety poll.
        for s in 1 ..< Int(ReadPlan.safetyInterval) {
            let due = plan.due(at: t0 + Double(s), policy: policy([news], at: t0 + Double(s)), browsers: answered, front: 10, away: false)
            #expect(!due.all && due.some.isEmpty)
        }
        #expect(plan.due(at: t0 + ReadPlan.safetyInterval, policy: policy([news], at: t0 + 5), browsers: answered, front: 10, away: false).all)
        // A new block (or one starting) is acted on at the next tick.
        #expect(plan.due(at: t0 + 6, policy: policy([news, reading], at: t0 + 6), browsers: answered, front: 10, away: false).all)
        // An event read everything: the poll starts over.
        plan.readAll(at: t0 + 9)
        #expect(!plan.due(at: t0 + 12, policy: policy([news, reading], at: t0 + 12), browsers: answered, front: nil, away: false).all)
    }

    @Test func titleEventsEverySecondNeverPostponeTheLookAtTheProcesses() {
        // A page whose title changes every second (a clock, a counter): every event reads the browsers, and the
        // processes, and with them the desktop entries, are still looked at every safety interval.
        var plan = ReadPlan()
        let answered = [Int32(10): ReadPlan.Browser(answered: true, lastRead: t0)]
        var looked: [Int] = []
        for s in 0 ... 70 {
            let now = t0 + Double(s)
            let due = plan.due(at: now, policy: policy([news], at: now), browsers: answered, front: 10, away: false)
            if due.processes { looked.append(s) }
            if s > 0 { #expect(!due.all) }
            plan.readAll(at: now + 0.05)
        }
        #expect(looked == Array(stride(from: 0, through: 70, by: Int(ReadPlan.safetyInterval))))
        // So the desktop entries' own refresh (every 60 s, `BrowserScanner`) is reached within the 70 s.
        #expect(looked.contains { $0 >= 60 })
    }

    @Test func aBrowserWhoseBusWentIsReadAgainOnceThenAtTheNextPoll() {
        var plan = ReadPlan()
        _ = plan.due(at: t0, policy: policy([news], at: t0), browsers: [:], front: nil, away: false)
        let once = [Int32(10): ReadPlan.Browser(answered: false, lastRead: t0, gone: 1)]
        #expect(plan.due(at: t0 + 1, policy: policy([news], at: t0 + 1), browsers: once, front: nil, away: false).some == [10])
        let twice = [Int32(10): ReadPlan.Browser(answered: false, lastRead: t0 + 1, gone: 2)]
        #expect(plan.due(at: t0 + 2, policy: policy([news], at: t0 + 2), browsers: twice, front: nil, away: false).some.isEmpty)
        #expect(plan.due(at: t0 + 5, policy: policy([news], at: t0 + 5), browsers: twice, front: nil, away: false).all)
    }

    @Test func anUnansweredBrowserIsReadEveryTickAndTheFocusedOneWhileAWebAllowanceCounts() {
        var plan = ReadPlan()
        _ = plan.due(at: t0, policy: policy([news], at: t0), browsers: [:], front: nil, away: false)
        let browsers = [Int32(10): ReadPlan.Browser(answered: false, lastRead: t0), 20: ReadPlan.Browser(answered: true, lastRead: t0)]
        #expect(plan.due(at: t0 + 1, policy: policy([news], at: t0 + 1), browsers: browsers, front: 20, away: false).some == [10])

        var metering = ReadPlan()
        _ = metering.due(at: t0, policy: policy([reading], at: t0), browsers: [:], front: nil, away: false)
        let read = [Int32(20): ReadPlan.Browser(answered: true, lastRead: t0)]
        #expect(metering.due(at: t0 + 1, policy: policy([reading], at: t0 + 1), browsers: read, front: 20, away: false).some.isEmpty)
        #expect(metering.due(at: t0 + 2, policy: policy([reading], at: t0 + 2), browsers: read, front: 20, away: false).some == [20])
        // Away, nothing counts: no reads for the meter.
        #expect(metering.due(at: t0 + 3, policy: policy([reading], at: t0 + 3), browsers: read, front: 20, away: true).some.isEmpty)
    }
}
