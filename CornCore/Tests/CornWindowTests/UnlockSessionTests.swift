import CornCore
@testable import CornWindow
import Foundation
import Testing

@Suite struct UnlockSessionTests {
    let id = UUID()
    let text = Lock.randomText(length: 8, kind: .characters, hidden: false, clearOnError: true)

    @Test func randomTextIsTypedAndAWrongEntryClearsTheField() {
        var s = UnlockSession(target: .block(id))
        #expect(s.startRequest == .unlock(block: id.uuidString, text: nil))
        #expect(s.startingLine != nil)
        s.startAnswered(.reply(.challenge(block: id.uuidString, text: "zażółć12")))
        #expect(s.challenge == "zażółć12" && s.startingLine == nil)
        #expect(!s.canSubmit && s.submitRequest == nil)
        s.input = "zazolc12"
        #expect(s.submitRequest == .unlock(block: id.uuidString, text: "zazolc12"))
        s.submitAnswered(.reply(.refused("the text doesn't match")), lock: text)
        #expect(s.input == "" && s.answer == Notice(text: "Refused: the text doesn't match", isError: true))
        #expect(s.challenge == "zażółć12")
        s.input = "zażółć12"
        s.submitAnswered(.reply(.done("Focus is unlocked")), lock: text)
        #expect(s.challenge == nil && s.answer == Notice(text: "Focus is unlocked", isError: false))
    }

    @Test func aWrongEntryKeepsTheFieldWhenTheLockSaysSo() {
        var s = UnlockSession(target: .block(id))
        s.startAnswered(.reply(.challenge(block: id.uuidString, text: "abcd")))
        s.input = "abce"
        let keep = Lock.randomText(length: 4, kind: .characters, hidden: true, clearOnError: false)
        s.submitAnswered(.reply(.refused("no")), lock: keep)
        #expect(s.input == "abce")
        #expect(UnlockSession.hidden(keep))
        #expect(s.typedCount(keep) == "Hidden while you type: 4 of 4 characters")
        #expect(s.typedCount(text) == nil)
    }

    @Test func aPasteIsRefusedWithAWord() {
        var s = UnlockSession(target: .block(id))
        s.pasteRefused()
        #expect(s.answer == Notice(text: "Pasting is disabled; type the text.", isError: true))
    }

    @Test func aDelayCountsDownAndAnUnlockSaysSo() {
        var s = UnlockSession(target: .block(id))
        #expect(s.stateLine(name: "Focus", status: .waiting(until: Fixture.t0), now: Fixture.t0) == nil)
        s.startAnswered(.reply(.done("Focus unlocks at 08:15")))
        #expect(s.answer == Notice(text: "Focus unlocks at 08:15", isError: false))
        #expect(s.stateLine(name: "Focus", status: .waiting(until: Fixture.t0.addingTimeInterval(125)), now: Fixture.t0, calendar: Fixture.utc)
            == "You can loosen Focus in 2:05 (at 08:02)")
        #expect(s.stateLine(name: "Focus", status: .unlocked(until: nil, untilLockedAgain: true), now: Fixture.t0)
            == "Unlocked: you can loosen it now, until you lock it again.")
        #expect(s.stateLine(name: "Focus", status: .unlocked(until: nil), now: Fixture.t0) == "Unlockable now (lock window): you can loosen it now.")
        #expect(s.stateLine(name: "Focus", status: .locked, now: Fixture.t0) == nil)
    }

    @Test func aLockWindowRefusalIsShown() {
        var s = UnlockSession(target: .block(id))
        s.startAnswered(.reply(.refused("unlocking is impossible during the lock window")))
        #expect(s.answer?.isError == true && s.challenge == nil)
        s = UnlockSession(target: .block(id))
        s.startAnswered(.unreachable("gone"))
        #expect(s.answer == Notice(text: "gone", isError: true))
        let block = Block(name: "W", lock: .delay(minutes: 90), lockWindow: LockWindow(kind: .lockedDuring, startMinute: 22 * 60, endMinute: 6 * 60))
        let subject = LockSubject(name: block.name, lock: block.lock, lockWindow: block.lockWindow, status: nil)
        #expect(UnlockSession.lockLine(subject)?.hasPrefix("Lock: delay 90 min · lock window: ") == true)
    }

    @Test func aFilterIsUnlockedWithItsOwnRequests() {
        var s = UnlockSession(target: .filter(id))
        #expect(s.startRequest == .unlockFilter(filter: id.uuidString, text: nil))
        s.startAnswered(.reply(.challenge(block: id.uuidString, text: "abcd")))
        s.input = "abcd"
        #expect(s.submitRequest == .unlockFilter(filter: id.uuidString, text: "abcd"))
        #expect(LockTarget.filter(id).lockAgainRequest == .lockFilter(filter: id.uuidString))
        #expect(LockTarget.block(id).lockAgainRequest == .lock(block: id.uuidString))
    }
}
