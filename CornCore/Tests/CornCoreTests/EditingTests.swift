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
        #expect(c.handle(.saveBlock(Block(name: "News", web: ["bad rule"])), at: t0) == .failed("“bad rule” has a space in its domain"))
        let overlapping = Block(name: "News", mode: .scheduled, segments: [
            .onDay(0, from: 8 * 60, to: 12 * 60), .onDay(0, from: 11 * 60, to: 14 * 60),
        ])
        #expect(c.handle(.saveBlock(overlapping), at: t0) == .failed("News has overlapping segments"))
        #expect(c.state.configuration.blocks.count == 1)
    }

    @Test func saveValidatesTheScheduleBeforeTheLockRules() {
        // An out-of-range segment on a locked, enabled block must fail, not crash the lock comparison.
        let locked = Block(name: "Locked", mode: .scheduled, web: ["a.example"],
                           segments: [.onDay(0, from: 0, to: 600)], lock: .delay(minutes: 5))
        var c = controller([locked])
        var bad = locked
        bad.segments = [Segment(start: 10085, end: 10)]
        #expect(c.handle(.saveBlock(bad), at: t0) == .failed("Locked has a segment outside the week"))
        #expect(c.state.configuration.blocks == [locked])
        #expect(ChangeClassifier.isTightening(from: locked, to: bad) == false)
        #expect(bad.coverage.allSatisfy { !$0 })
        #expect(bad.overlappingSegments.isEmpty)
    }

    @Test func refusalsDoNotNameTheCLI() {
        var c = controller([Block(name: "Locked", web: ["a.example"], lock: .delay(minutes: 5))])
        #expect(c.handle(.removeSite(block: "Locked", rule: "a.example"), at: t0)
                == .refused("Locked is locked and this change loosens it; unlock it first"))
        #expect(c.handle(.setEnabled(block: "Locked", enabled: false), at: t0)
                == .refused("Locked is locked and this change loosens it; unlock it first"))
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
        #expect(WebRule("a b.com").problem == "“a b.com” has a space in its domain")
        // Paths match percent-decoded URLs, so a space in the path is a valid rule.
        #expect(WebRule("example.com/a b").problem == nil)
        #expect(WebRule("example.com/a b").matches("https://example.com/a%20b/c"))
        #expect(WebRule("file:///Users").problem == "“file:///Users” is not a web address")
        #expect(WebRule("/path").problem == "“/path” has no domain")
        #expect(WebRule("exa$mple.com").problem == "“exa$mple.com” is not a valid domain")
        #expect(WebRule("a..com").problem == "“a..com” is not a valid domain")
    }

    /// Every rule the matcher matches with is one the editor accepts, and URL-wide wildcards keep their own syntax.
    @Test func rulesTheMatcherSupportsAreValid() {
        let cases: [(rule: WebRule, url: String)] = [
            ("reddit.com", "https://www.reddit.com/r/swift"), ("music.youtube.com", "https://music.youtube.com/watch?v=1"),
            ("youtube.com/shorts", "https://m.youtube.com/shorts?feature=share"),
            ("WWW.Example.com/Path", "HTTPS://example.COM:8443/path/x"), ("example.com/a b", "https://example.com/a%20b/c"),
            ("*.xxx", "https://anything.xxx/page"), ("*unicorn*", "https://example.com/my-unicorn-page"),
            ("*.*", "https://a.b/c"), ("google.com/*q=*unicorn*", "https://www.google.com/search?q=pink+unicorn"),
            ("*item=42*", "https://example.com/?item=42"), ("*a b*", "https://example.com/a%20b"),
            ("*", "https://example.com/"),
        ]
        for (rule, url) in cases {
            #expect(rule.matches(url), "\(rule) should match \(url)")
            #expect(rule.problem == nil, "\(rule): \(rule.problem ?? "")")
        }
        for rule: WebRule in ["*item=42*", "*a b*", "*x=1&y=2*"] { #expect(rule.isURLWide) }
        // Domain restrictions still hold where the pattern is a domain, even next to a wildcard.
        for rule: WebRule in ["reddit.com", "*.xxx", "youtube.com/shorts", "google.com/*q=*"] { #expect(!rule.isURLWide) }
        #expect(WebRule("*a b*.com").problem == "“*a b*.com” has a space in its domain")
        #expect(WebRule("a=b.com/x").problem == "“a=b.com/x” is not a valid domain")
        #expect(WebRule("file://*x*").problem == "“file://*x*” is not a web address")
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

@Suite struct BlockDraftTests {
    @Test func unchangedDraftGivesTheSameBlock() {
        let block = Block(
            name: "Evenings", mode: .scheduled, web: ["a.example"], exceptions: ["a.example/ok"],
            apps: [.bundle(id: "com.example.game", path: "/Applications/Game.app"), .folder(path: "/opt/games")],
            segments: [
                Segment(start: 4 * minutesPerDay + 18 * 60, end: 8 * 60),  // Friday 18:00 to Monday 08:00
                .onDay(1, from: 17 * 60, to: 1440, breakRule: .allowance(minutes: 5, reset: .segment)),
            ],
            lock: .randomText(length: 30, kind: .words, hidden: true, clearOnError: false),
            lockWindow: LockWindow(kind: .unlockableOnlyDuring, startMinute: 8 * 60, endMinute: 9 * 60, days: [5, 6])
        )
        #expect(BlockDraft(block).block == block)
        let continuous = Block(name: "All day", continuousBreak: .allowance(minutes: 20, reset: .week), lock: .delay(minutes: 90))
        #expect(BlockDraft(continuous).block == continuous)
    }

    @Test func editedFieldsBecomeTheBlock() {
        var d = BlockDraft()
        d.name = " Work "
        #expect(d.addRules("x.example\nbad rule\n\nx.example\ny.example/path") == ["“bad rule” has a space in its domain"])
        #expect(d.addRules("x.example/allowed", exceptions: true).isEmpty)
        d.mode = .scheduled
        d.segments = [SegmentDraft(day: 0, from: "09:00", to: "17:00"), SegmentDraft(day: 4, from: "22:00", to: "02:00")]
        d.lock.kind = .delay
        d.lock.delayMinutes = "1"
        let b = d.block
        #expect(b?.name == "Work")
        #expect(b?.web == ["x.example", "y.example/path"])
        #expect(b?.exceptions == ["x.example/allowed"])
        #expect(b?.segments == [.onDay(0, from: 540, to: 1020), .onDay(4, from: 1320, to: 120)])
        #expect(b?.lock == .delay(minutes: 1))
    }

    @Test func changingOnlyTheAllowanceKeepsAMultiDaySegment() {
        let weekend = Segment(start: 4 * minutesPerDay + 18 * 60, end: 8 * 60,  // Friday 18:00 to Monday 08:00
                              breakRule: .allowance(minutes: 10, reset: .day))
        let block = Block(name: "Weekend", mode: .scheduled, segments: [weekend], lock: .delay(minutes: 5))
        var d = BlockDraft(block)
        d.segments[0].breakRule.minutes = "5"
        let edited = Segment(start: weekend.start, end: weekend.end, breakRule: .allowance(minutes: 5, reset: .day))
        #expect(d.block?.segments == [edited])
        // A smaller allowance is a tightening, so a locked daemon accepts it.
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [block])),
                                 engine: LockEngine(clock: warsaw))
        #expect(c.handle(.saveBlock(d.block!), at: local(2026, 12, 1, 18, 0)) == .done("saved Weekend"))
    }

    /// Draft → segment is the identity for every segment shape when the row isn't touched.
    @Test func untouchedSegmentsRoundTrip() {
        var shapes: [Segment] = []
        for day in 0..<7 {
            for from in [0, 1, 9 * 60 + 30, 18 * 60, 23 * 60 + 59] {
                let start = day * minutesPerDay + from
                let toMidnights = (1...7).map { $0 * minutesPerDay - from }.filter { $0 <= minutesPerWeek }
                for length in [1, 30, 8 * 60, minutesPerDay - 1, minutesPerDay, minutesPerDay + 1, 2 * minutesPerDay + 360,
                               3240, minutesPerWeek - 1, minutesPerWeek] + toMidnights {
                    shapes.append(Segment(start: start, end: (start + length) % minutesPerWeek,
                                          breakRule: length % 2 == 0 ? .none : .allowance(minutes: 7, reset: .segment)))
                }
            }
        }
        for s in shapes {
            let block = Block(name: "S", mode: .scheduled, segments: [s])
            let draft = BlockDraft(block)
            #expect(draft.block?.segments == [s], "\(s) → \(draft.segments[0])")
        }
    }

    /// Friday 18:00 to Monday 00:00 shows as Friday 18:00 to Sunday 24:00 and survives a rename.
    @Test func multiDaySegmentEndingAtMidnightSurvivesAnEdit() {
        let weekend = Segment(start: 6840, end: 0)
        let block = Block(name: "Weekend", mode: .scheduled, segments: [weekend], lock: .delay(minutes: 5))
        var d = BlockDraft(block)
        #expect(d.segments[0].day == 4)
        #expect(d.segments[0].endsAfterDays == 2)
        #expect([d.segments[0].from, d.segments[0].to] == ["18:00", "24:00"])
        d.name = "Weekend off"
        #expect(d.block?.segments == [weekend])
        // A locked daemon sees no loosening in a rename.
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [block])),
                                 engine: LockEngine(clock: warsaw))
        #expect(c.handle(.saveBlock(d.block!), at: local(2026, 12, 1, 18, 0)) == .done("saved Weekend off"))
        // Editing its times keeps the end-day offset: Friday 20:00 to Sunday 24:00.
        d.segments[0].from = "20:00"
        #expect(d.block?.segments == [Segment(start: 4 * minutesPerDay + 20 * 60, end: 0)])
        // Moving the start day moves the end with it: Saturday 20:00 to Monday 24:00.
        d.segments[0].day = 5
        #expect(d.block?.segments == [Segment(start: 5 * minutesPerDay + 20 * 60, end: minutesPerDay)])
    }

    @Test func endDayOffsets() {
        func built(_ row: SegmentDraft) -> [Segment]? {
            var d = BlockDraft()
            d.name = "S"
            d.mode = .scheduled
            d.segments = [row]
            return d.block?.segments
        }
        #expect(built(SegmentDraft(day: 0, from: "22:00", to: "06:00")) == [Segment(start: 1320, end: 1440 + 360)])
        #expect(built(SegmentDraft(day: 0, from: "22:00", to: "06:00", endsAfterDays: 1)) == [Segment(start: 1320, end: 1440 + 360)])
        #expect(built(SegmentDraft(day: 6, from: "18:00", to: "08:00", endsAfterDays: 3)) == [Segment(start: 6 * 1440 + 1080, end: 2 * 1440 + 480)])
        #expect(built(SegmentDraft(day: 2, from: "09:00", to: "09:00", endsAfterDays: 7)) == [Segment(start: 2 * 1440 + 540, end: 2 * 1440 + 540)])
        var d = BlockDraft()
        d.name = "S"
        d.mode = .scheduled
        d.segments = [SegmentDraft(day: 2, from: "09:00", to: "10:00", endsAfterDays: 7)]
        #expect(d.problems == ["segment 1 is longer than a week"])
        d.segments = [SegmentDraft(day: 2, from: "24:00", to: "10:00")]
        #expect(d.problems == ["segment 1: start must be before 24:00"])
        d.segments = [SegmentDraft(day: 2, from: "08:00", to: "10:00", endsAfterDays: -1)]
        #expect(d.problems == ["segment 1: the end day must be 0 to 7 days after the start"])
    }

    @Test func aLongLockTheDaemonAcceptedIsKeptOnEdit() {
        var d = BlockDraft(Block(name: "Long", web: ["a.example"], lock: .delay(minutes: 20_160)))
        #expect(d.addRules("b.example").isEmpty)
        #expect(d.block?.lock == .delay(minutes: 20_160))
        d.lock.kind = .randomText
        d.lock.textLength = "501"
        #expect(d.problems == ["text length must be a number from 1 to 500"])
    }

    @Test func aLockWindowTheDaemonAcceptedIsKeptOnEdit() {
        let window = LockWindow(kind: .lockedDuring, startMinute: 9 * 60, endMinute: 17 * 60, days: [])
        var d = BlockDraft(Block(name: "Window", web: ["a.example"], lockWindow: window))
        #expect(d.addRules("b.example").isEmpty)
        #expect(d.problems.isEmpty)
        #expect(d.block?.lockWindow == window)
        d.lock.window.to = "18:00"
        #expect(d.problems == ["the lock window needs at least one day"])
        d.lock.window.to = "17:00"
        #expect(d.problems.isEmpty)
    }

    @Test func formProblems() {
        var d = BlockDraft()
        d.mode = .scheduled
        d.segments = [SegmentDraft(day: 0, from: "9", to: "17:00")]
        d.lock.kind = .randomText
        d.lock.textLength = "0"
        d.lock.hasLockWindow = true
        d.lock.window.days = []
        #expect(d.problems == [
            "the block needs a name", "segment 1: start must be a time like 09:30",
            "text length must be a number from 1 to 500", "the lock window needs at least one day",
        ])
        #expect(d.block == nil)

        d = BlockDraft()
        d.name = "Overlap"
        d.mode = .scheduled
        d.segments = [SegmentDraft(day: 0, from: "08:00", to: "12:00"), SegmentDraft(day: 0, from: "11:00", to: "13:00")]
        #expect(d.problems == ["segments 1, 2 overlap"])
    }
}
