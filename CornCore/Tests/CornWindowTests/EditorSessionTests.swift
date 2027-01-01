import CornCore
@testable import CornWindow
import Foundation
import Testing

@Suite struct EditorSessionTests {
    /// On, delay-locked, Monday 09:00–17:00 with 10 minutes a day.
    let saved = Block(name: "Focus", mode: .scheduled, web: ["a.test", "b.test"], exceptions: ["a.test/ok"],
                      apps: [.binary(path: "/usr/lib/game/game")],
                      segments: [.onDay(0, from: 9 * 60, to: 17 * 60, breakRule: .allowance(minutes: 10, reset: .day))],
                      lock: .delay(minutes: 5))

    func state(_ lock: BlockStatus.LockStatus, block: Block? = nil) -> WindowState {
        Fixture.state([(block ?? saved, lock)])
    }

    @Test func theDraftIsKeptWhileTheStateRefreshes() {
        var editor = EditorSession(editing: saved)
        editor.draft.name = "Deep focus"
        editor.draft.segments[0].from = "08:"
        var state = state(.none)
        // The daemon's copy changes meanwhile (another client): the editor's draft stays as typed.
        var other = saved
        other.name = "Renamed elsewhere"
        other.web = ["z.test"]
        state.refreshed(status: .reply(.status(StatusReport(at: Fixture.t0, blocks: [BlockStatus(id: saved.id, name: other.name, activity: .blocking, lock: .locked)]))),
                        snapshot: .reply(.snapshot(DaemonState(configuration: Configuration(blocks: [other])))), monotonic: 0)
        #expect(editor.draft.name == "Deep focus")
        #expect(editor.draft.web == ["a.test", "b.test"])
        #expect(editor.draft.segments[0].from == "08:")
        // What it offers follows the refresh: the block is locked now.
        #expect(editor.banner(state) == .locked)
        #expect(editor.stricter(state)?.saved.name == "Renamed elsewhere")
    }

    @Test func aLockedBlockOffersOnlyStricterEdits() {
        let locked = state(.locked)
        var editor = EditorSession(editing: saved)
        #expect(editor.banner(locked) == .locked)
        #expect(editor.canSave(locked))
        let switchOff = editor.offers(locked) { $0.enabled = false }
        #expect(!switchOff)
        #expect(!editor.offersRemoving("a.test", exceptions: false, locked))
        #expect(editor.offersRemoving("a.test/ok", exceptions: true, locked))
        #expect(editor.addingExceptionsLocked(locked))
        #expect(!editor.offersRemoving(.binary(path: "/usr/lib/game/game"), locked))
        let always = editor.offers(locked) { $0.mode = .continuous }
        #expect(editor.offersMode(.continuous, locked) == always)
        #expect(editor.offersMode(.scheduled, locked))
        #expect(!editor.offersRemovingSegment(0, locked))
        // A longer delay is stricter, no lock isn't.
        let longer = editor.offersLock(locked) { $0.delayMinutes = "60" }
        let noLock = editor.offersLock(locked) { $0.kind = .none }
        #expect(longer && !noLock)
        // The allowance can only shrink or go.
        let noAllowance = editor.offersBreak(.segment(0), locked) { $0.allowance = false }
        let moreMinutes = editor.offersBreak(.segment(0), locked) { $0.minutes = "20" }
        #expect(noAllowance && !moreMinutes)
        #expect(editor.resetChoices(.segment(0), locked).contains(.day))
        // A loosening typed change is flagged next to its part and Save is off until it is undone.
        editor.draft.lock.delayMinutes = "1"
        #expect(editor.loosened(locked) == [.lock])
        #expect(!editor.canSave(locked))
        editor.draft.lock.delayMinutes = "5"
        #expect(editor.canSave(locked))
        // Deleting an enabled locked block is off; a disabled one can go.
        #expect(!editor.canDelete(locked))
        var off = saved
        off.enabled = false
        #expect(EditorSession(editing: off).canDelete(state(.locked, block: off)))
    }

    @Test func eachKindOfLockSwitchesTheEditor() {
        let editor = EditorSession(editing: saved)
        // No lock status: full editing, no banner.
        #expect(editor.banner(state(.none)) == nil && editor.stricter(state(.none)) == nil)
        for status: BlockStatus.LockStatus in [.locked, .waiting(until: Fixture.t0), .challenge, .permanent] {
            #expect(editor.banner(state(status)) == .locked)
        }
        #expect(editor.banner(state(.unlocked(until: nil, untilLockedAgain: true))) == .unlocked)
        #expect(editor.banner(state(.unlocked(until: Fixture.t0))) == nil)
        let unlockedNoLock = editor.offers(state(.unlocked(until: nil))) { $0.lock.kind = .none }
        #expect(unlockedNoLock)
        // A new block is never locked.
        #expect(EditorSession().banner(state(.locked)) == nil)
    }

    @Test func theDaemonsAnswerClosesOrStays() {
        let locked = state(.locked)
        var editor = EditorSession(editing: saved)
        editor.busy = true
        #expect(!editor.canSave(locked))
        let closes1 = editor.answered(.reply(.refused("Focus is locked")), to: .save)
        #expect(!closes1)
        #expect(editor.daemonError == "Refused: Focus is locked" && editor.refused && !editor.busy)
        let closes2 = editor.answered(.unreachable("gone"), to: .delete)
        #expect(!closes2)
        #expect(editor.daemonError == "gone" && !editor.refused)
        let closes3 = editor.answered(.reply(.done("locked again")), to: .lockAgain)
        #expect(!closes3)
        #expect(editor.daemonError == nil)
        let closes4 = editor.answered(.reply(.done("saved")), to: .save)
        #expect(closes4)
        #expect(editor.saveRequest == .saveBlock(saved))
        #expect(editor.deleteRequest == .deleteBlock(saved.id.uuidString))
        #expect(editor.lockAgainRequest == .lock(block: saved.id.uuidString))
    }

    @Test func theFormWaitsForTheAnswerAndKeepsTheDraft() {
        var editor = EditorSession(editing: saved)
        editor.draft.name = "Deep focus"
        #expect(editor.editable)
        editor.busy = true
        #expect(!editor.editable)
        // A failed answer makes the form editable again, the draft as it was sent.
        _ = editor.answered(.unreachable("gone"), to: .save)
        #expect(editor.editable && editor.draft.name == "Deep focus")
        editor.busy = true
        _ = editor.answered(.reply(.refused("Focus is locked")), to: .delete)
        #expect(editor.editable && editor.draft.name == "Deep focus")
    }

    @Test func closingAsksOnlyWhenSomethingWouldBeLost() {
        var editor = EditorSession(editing: saved)
        #expect(!editor.asksBeforeClosing(typed: [RuleInput(), RuleInput()]))
        var typed = RuleInput()
        typed.typed("pending.test")
        #expect(editor.asksBeforeClosing(typed: [RuleInput(), typed]))
        typed.typed(" \n")
        #expect(!editor.asksBeforeClosing(typed: [typed]))
        editor.draft.name = "Deep focus"
        #expect(editor.asksBeforeClosing(typed: []))
        // Changed back: nothing is lost.
        editor.draft.name = saved.name
        #expect(!editor.asksBeforeClosing(typed: []))
        var new = EditorSession()
        #expect(!new.asksBeforeClosing(typed: []))
        new.draft.name = "N"
        #expect(new.asksBeforeClosing(typed: []))
    }

    @Test func aNewBlockNeedsANameAndValidFields() {
        var editor = EditorSession()
        let s = state(.none)
        #expect(editor.title == "New Block" && editor.saveTitle == "Create")
        #expect(!editor.canSave(s) && !editor.canDelete(s))
        #expect(editor.draft.problems == ["the block needs a name"])
        editor.draft.name = "Evenings"
        editor.draft.lock.kind = .randomText
        editor.draft.lock.textLength = "0"
        #expect(editor.draft.problems == ["text length must be a number from 1 to 500"])
        editor.draft.lock.textLength = "30"
        #expect(editor.canSave(s))
        #expect(editor.saveRequest != nil)
    }

    @Test func rulesAreAddedFromTheBoxWithTheirProblems() {
        var draft = BlockDraft()
        var input = RuleInput()
        input.typed("good.test\nbad test")
        #expect(input.canAdd)
        #expect(!input.shown.isEmpty)
        input.add(to: &draft, exceptions: false)
        #expect(draft.web == ["good.test"])
        #expect(input.text == "good.test\nbad test")
        #expect(!input.problems.isEmpty)
        input.typed("x.test")
        #expect(input.problems.isEmpty)
        input.add(to: &draft, exceptions: true)
        #expect(draft.exceptions == ["x.test"] && input.text == "")
        #expect(!input.canAdd)
    }

    @Test func linuxAppRulesThatCloseNothingAreNamed() {
        let local = LocalApps(system: .linux, exists: { $0 == "/usr/lib/game/game" || $0 == "/usr/bin" }, notEnforced: {
            LinuxAppRules.notEnforced($0, resolve: { $0 }, isScript: { _ in false })
        })
        #expect(EditorSession.appNote(.folder(path: "/usr/bin"), local: local) == "not enforced on Linux: a folder the whole system shares")
        #expect(EditorSession.appNote(.bundle(id: "com.example", path: "/Applications/Example.app"), local: local) == "not enforced on Linux: a macOS app rule")
        #expect(EditorSession.appNote(.binary(path: "/usr/lib/game/game"), local: local) == nil)
        #expect(EditorSession.appNote(.binary(path: "/usr/lib/gone/gone"), local: local) == "closes nothing now: not on this computer")
        var editor = EditorSession()
        editor.add(.binary(path: "/opt/x/x"))
        editor.add(.binary(path: "/opt/x/x"))
        #expect(editor.draft.apps == [.binary(path: "/opt/x/x")])
    }

    @Test func dayNames() {
        #expect(DayNames.endDay(start: 6, after: 1) == "Monday")
        #expect(DayNames.endDay(start: 2, after: 0) == "same day")
        #expect(DayNames.endDay(start: 2, after: 7) == "Wednesday next week")
        #expect(DayNames.today(Fixture.t0, calendar: Fixture.utc) == 4)
    }
}
