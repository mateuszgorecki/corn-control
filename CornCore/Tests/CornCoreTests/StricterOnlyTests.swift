import Foundation
import Testing
@testable import CornCore

@Suite struct StricterOnlyTests {
    /// Enabled, delay-locked, Monday 09:00–17:00 with 10 minutes a day.
    let saved = Block(
        name: "Focus", mode: .scheduled, web: ["a.example", "b.example"], exceptions: ["a.example/ok"],
        apps: [.bundle(id: "com.example.app", path: "/Applications/Example.app")],
        segments: [.onDay(0, from: 9 * 60, to: 17 * 60, breakRule: .allowance(minutes: 10, reset: .day))],
        lock: .delay(minutes: 5)
    )

    func editor(_ change: (inout BlockDraft) -> Void = { _ in }) -> StricterOnly {
        var draft = BlockDraft(saved)
        change(&draft)
        return StricterOnly(saved: saved, draft: draft)
    }

    @Test func lockStatusesThatNeedAnUnlock() {
        let locked: [BlockStatus.LockStatus] = [.locked, .waiting(until: .now), .challenge, .permanent]
        let open: [BlockStatus.LockStatus] = [.none, .unlocked(until: .now), .unlocked(until: nil)]
        #expect(locked.allSatisfy { $0.isLocked })
        #expect(!open.contains { $0.isLocked })
    }

    @Test func listsAndSwitchOnlyGrowStricter() {
        let e = editor()
        #expect(!e.loosens)
        #expect(!e.offers { $0.web.removeAll { $0 == "a.example" } })
        #expect(e.offers { _ = $0.addRules("c.example") })
        #expect(!e.offers { _ = $0.addRules("b.example/free", exceptions: true) })
        #expect(e.offers { $0.exceptions = [] })
        #expect(!e.offers { $0.apps = [] })
        #expect(e.offers { $0.apps.append(.folder(path: "/Applications/Games")) })
        #expect(!e.offers { $0.enabled = false })
        #expect(e.offers { $0.name = "Deep focus" })
        #expect(!e.offersDeletion)

        // A site added in this edit can be taken back.
        let added = editor { _ = $0.addRules("c.example") }
        #expect(!added.loosens)
        #expect(added.offers { $0.web.removeAll { $0 == "c.example" } })
        #expect(!added.offers { $0.web.removeAll { $0 == "a.example" } })
    }

    @Test func scheduleOffersOnlyWhatKeepsEveryMinute() {
        let e = editor()
        #expect(!e.offers { $0.segments = [] })
        #expect(e.offers { $0.segments.append(SegmentDraft(day: 1)) })
        #expect(!e.offers { $0.segments[0].day = 2 })
        #expect(e.offers { $0.segments[0].endsAfterDays = 1 })
        #expect(e.offers { $0.mode = .continuous })
        #expect(e.offers { $0.segments[0].breakRule.allowance = false })
        // A weekly period started earlier than the day's; a per-segment one starts later and forgets use.
        #expect(e.offers { $0.segments[0].breakRule.reset = .week })
        #expect(!e.offers { $0.segments[0].breakRule.reset = .segment })

        // Typed times and minutes are checked live.
        #expect(editor { $0.segments[0].to = "16:00" }.loosened == [.schedule])
        #expect(editor { $0.segments[0].to = "18:00" }.loosened.isEmpty)
        #expect(editor { $0.segments[0].breakRule.minutes = "20" }.loosened == [.schedule])
        #expect(editor { $0.segments[0].breakRule.minutes = "5" }.loosened.isEmpty)

        // While the schedule loosens, other parts stay guarded; a half-typed time is judged once it reads.
        let shortened = editor { $0.segments[0].to = "16:00" }
        #expect(!shortened.offers { $0.web = [] })
        #expect(shortened.offers { $0.segments[0].to = "17:00" })
        let typing = editor { $0.segments[0].to = "1" }
        #expect(typing.loosened.isEmpty)
        #expect(typing.offers { $0.segments[0].to = "17" })
    }

    @Test func lockOffersOnlyStrongerSettings() {
        let e = editor()
        #expect(!e.offers { $0.lock.kind = .none })
        #expect(!e.offers { $0.lock.kind = .randomText })
        #expect(editor { $0.lock.delayMinutes = "30" }.loosened.isEmpty)
        #expect(editor { $0.lock.delayMinutes = "1" }.loosened == [.lock])
        #expect(e.offers { $0.lock.hasLockWindow = true; $0.lock.window.kind = .lockedDuring })
        #expect(!e.offers { $0.lock.hasLockWindow = true; $0.lock.window.kind = .unlockableOnlyDuring })

        var text = saved
        text.lock = .randomText(length: 20, kind: .characters, hidden: true, clearOnError: false)
        var draft = BlockDraft(text)
        let t = StricterOnly(saved: text, draft: draft)
        #expect(t.offers { $0.lock.textKind = .words })
        #expect(!t.offers { $0.lock.hidden = false })
        #expect(t.offers { $0.lock.clearOnError = true })
        #expect(!t.offers { $0.lock.kind = .delay })
        draft.lock.textLength = "10"
        #expect(StricterOnly(saved: text, draft: draft).loosened == [.lock])
    }

    @Test func aDisabledLockedBlockTakesAnyScheduleAndCanBeDeleted() {
        var off = saved
        off.enabled = false
        let e = StricterOnly(saved: off, draft: BlockDraft(off))
        #expect(e.offersDeletion)
        #expect(e.offers { $0.enabled = true })
        #expect(e.offers { $0.segments = [] })
        #expect(!e.offers { $0.web = [] })
    }

    @Test func partsMatchTheClassifier() {
        var looser = saved
        looser.enabled = false
        looser.web = []
        looser.exceptions.append("b.example/free")
        looser.apps = []
        looser.lock = .none
        looser.segments = []
        #expect(ChangeClassifier.loosenedParts(from: saved, to: looser) == Set(BlockPart.allCases))
        #expect(!ChangeClassifier.isTightening(from: saved, to: looser))
        #expect(ChangeClassifier.loosenedParts(from: saved, to: saved).isEmpty)
        // An unchanged schedule outside the week still can't be compared.
        var outside = saved
        outside.segments = [Segment(start: minutesPerWeek + 5, end: 10)]
        #expect(ChangeClassifier.loosenedParts(from: outside, to: outside) == [.schedule])
    }
}
