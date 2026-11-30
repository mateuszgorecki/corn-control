import Foundation
import Testing
@testable import CornCore

@Suite struct EditingTests {
    let t0 = local(2026, 12, 1, 18, 0)  // Tuesday

    func controller(_ blocks: [Block]) -> DaemonController {
        DaemonController(
            state: DaemonState(configuration: Configuration(blocks: blocks)),
            engine: LockEngine(clock: warsaw, unlockedDuration: 15 * 60)
        )
    }

    @Test func saveCreatesAndTightensButRefusesLooseningALockedBlock() {
        var c = controller([])
        var block = Block(name: "Social", web: ["a.example", "b.example"], exceptions: ["a.example/ok"], lock: .delay(minutes: 1))
        #expect(c.handle(.saveBlock(block), at: t0) == .done("saved Social"))
        #expect(c.state.configuration.blocks == [block])

        block.web.append("c.example")
        #expect(c.handle(.saveBlock(block), at: t0) == .done("saved Social"))

        var looser = block
        looser.web.removeAll { $0 == "a.example" }
        #expect(c.handle(.saveBlock(looser), at: t0) == .refused("Social is locked and this change loosens it; unlock it first"))
        #expect(c.state.configuration.blocks == [block])

        guard case .done = c.handle(.unlock(block: block.id.uuidString, text: nil), at: t0) else { Issue.record("unlock"); return }
        #expect(c.handle(.saveBlock(looser), at: t0.addingTimeInterval(60)) == .done("saved Social"))
        #expect(c.state.configuration.blocks == [looser])
    }

    @Test func saveRefusesBadInput() {
        var c = controller([Block(name: "Social")])
        #expect(c.handle(.saveBlock(Block(name: "  ")), at: t0) == .failed("a block needs a name"))
        #expect(c.handle(.saveBlock(Block(name: "social")), at: t0) == .failed("a block named social already exists"))
        #expect(c.handle(.saveBlock(Block(name: "News", web: ["bad rule"])), at: t0) == .failed("“bad rule” contains a space"))
        let overlapping = Block(name: "News", mode: .scheduled, segments: [
            .onDay(0, from: 8 * 60, to: 12 * 60), .onDay(0, from: 11 * 60, to: 14 * 60),
        ])
        #expect(c.handle(.saveBlock(overlapping), at: t0) == .failed("News has overlapping segments"))
        #expect(c.state.configuration.blocks.count == 1)
    }

    @Test func deleteNeedsAnUnlockWhenLocked() {
        var c = controller([Block(name: "Locked", lock: .delay(minutes: 5)), Block(name: "Free")])
        #expect(c.handle(.deleteBlock("Locked"), at: t0) == .refused("Locked is locked; unlock it before deleting it"))
        #expect(c.handle(.deleteBlock("free"), at: t0) == .done("deleted Free"))
        #expect(c.state.configuration.blocks.map(\.name) == ["Locked"])
    }

    @Test func ruleProblems() {
        #expect(WebRule("reddit.com").problem == nil)
        #expect(WebRule("https://www.youtube.com/shorts").problem == nil)
        #expect(WebRule("*.xxx").problem == nil)
        #expect(WebRule("*unicorn*").problem == nil)
        #expect(WebRule("localhost:8080/admin").problem == nil)
        #expect(WebRule("zażółć.pl").problem == nil)
        #expect(WebRule("").problem == "empty rule")
        #expect(WebRule("a b.com").problem == "“a b.com” contains a space")
        #expect(WebRule("file:///Users").problem == "“file:///Users” is not a web address")
        #expect(WebRule("/path").problem == "“/path” has no domain")
        #expect(WebRule("exa$mple.com").problem == "“exa$mple.com” is not a valid domain")
        #expect(WebRule("a..com").problem == "“a..com” is not a valid domain")
    }

    @Test func pastedLinesBecomeRules() {
        let text = " reddit.com\n\nx.com\r\nreddit.com\n  youtube.com/shorts  \n"
        #expect(WebRule.rules(fromLines: text) == ["reddit.com", "x.com", "youtube.com/shorts"])
    }

    func parts(_ s: Segment) -> [Int] { [s.day, s.fromMinute, s.toMinute] }

    @Test func segmentsByDayRoundTrip() {
        let day = Segment.onDay(1, from: 9 * 60, to: 17 * 60)
        #expect(day == Segment(day: 1, startMinute: 9 * 60, endMinute: 17 * 60))
        #expect(parts(day) == [1, 540, 1020])

        let toMidnight = Segment.onDay(6, from: 20 * 60, to: 1440)
        #expect(toMidnight.end == 0)
        #expect(toMidnight.duration == 240)
        #expect(toMidnight.toMinute == 1440)

        let overnight = Segment.onDay(6, from: 22 * 60, to: 2 * 60)  // Sunday night into Monday
        #expect(overnight.duration == 240)
        #expect(overnight.wraps)
        #expect(parts(overnight) == [6, 1320, 120])
        #expect(Segment.onDay(overnight.day, from: overnight.fromMinute, to: overnight.toMinute) == overnight)

        #expect(Segment.onDay(2, from: 0, to: 0).duration == minutesPerDay)
    }

    @Test func timesOfDay() {
        #expect(TimeOfDay.parse("09:30") == 570)
        #expect(TimeOfDay.parse("0:00") == 0)
        #expect(TimeOfDay.parse("24:00") == 1440)
        #expect(TimeOfDay.parse("24:01") == nil)
        #expect(TimeOfDay.parse("12:60") == nil)
        #expect(TimeOfDay.parse("noon") == nil)
    }

    @Test func newRequestsCrossTheWire() throws {
        for r in [DaemonRequest.saveBlock(Block(name: "X", web: ["a.example"])), .deleteBlock("X")] {
            #expect(try DaemonWire.decode(DaemonRequest.self, from: DaemonWire.encode(r)) == r)
        }
    }
}
