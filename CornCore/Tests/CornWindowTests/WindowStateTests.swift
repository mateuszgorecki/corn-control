import CornCore
@testable import CornWindow
import Foundation
import Testing

/// Synthetic blocks and the daemon's words about them.
enum Fixture {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    static func block(_ name: String, enabled: Bool = true, lock: Lock = .none, window: LockWindow? = nil) -> Block {
        Block(name: name, enabled: enabled, web: ["site.test", "other.test"], lock: lock, lockWindow: window)
    }

    static func state(_ blocks: [(Block, BlockStatus.LockStatus)], activity: BlockStatus.Activity = .blocking) -> WindowState {
        var s = WindowState()
        let report = StatusReport(at: t0, blocks: blocks.map { BlockStatus(id: $0.0.id, name: $0.0.name, activity: $0.0.enabled ? activity : .disabled, lock: $0.1, next: .never) },
                                  agentReported: true)
        s.refreshed(status: .reply(.status(report)), snapshot: .reply(.snapshot(DaemonState(configuration: Configuration(blocks: blocks.map(\.0))))),
                    monotonic: 100)
        return s
    }
}

@Suite struct WindowStateTests {
    @Test func everyRowStateShowsItsSwitchAndLockAction() throws {
        let none = Fixture.block("Open")
        let locked = Fixture.block("Locked", lock: .delay(minutes: 15))
        let lockedOff = Fixture.block("Locked off", enabled: false, lock: .delay(minutes: 15))
        let waiting = Fixture.block("Waiting", lock: .delay(minutes: 15))
        let challenge = Fixture.block("Challenge", lock: .randomText(length: 20, kind: .characters, hidden: false, clearOnError: true))
        let unlocked = Fixture.block("Unlocked", lock: .delay(minutes: 15))
        let windowOnly = Fixture.block("Window", window: LockWindow(kind: .lockedDuring, startMinute: 0, endMinute: 60))
        let windowOpen = Fixture.block("Window open", window: LockWindow(kind: .unlockableOnlyDuring, startMinute: 0, endMinute: 60))
        let state = Fixture.state([(none, .none), (locked, .locked), (lockedOff, .locked),
                                   (waiting, .waiting(until: Fixture.t0.addingTimeInterval(90))), (challenge, .challenge),
                                   (unlocked, .unlocked(until: nil, untilLockedAgain: true)), (windowOnly, .locked),
                                   (windowOpen, .unlocked(until: nil))])
        let rows = state.rows(now: Fixture.t0, calendar: Fixture.utc)
        #expect(rows.map(\.name) == ["Open", "Locked", "Locked off", "Waiting", "Challenge", "Unlocked", "Window", "Window open"])
        // A block without a lock: free switch, no lock action.
        #expect(rows[0].switchable && rows[0].lockAction == nil && rows[0].lock == "no lock")
        // Locked and on: the switch can't turn it off; locked and off: it can be switched on.
        #expect(!rows[1].switchable && rows[1].lockAction == .unlock && rows[1].lock == "locked")
        #expect(rows[2].switchable && !rows[2].enabled && rows[2].activity == "off")
        #expect(!rows[3].switchable && rows[3].lock == "unlocks at 08:01 (in 2 min)")
        #expect(!rows[4].switchable && rows[4].lock == "unlock challenge pending" && rows[4].lockAction == .unlock)
        // Unlocked with no end: switchable, "Lock again".
        #expect(rows[5].switchable && rows[5].lockAction == .lockAgain && rows[5].lock == "unlocked · lock again any time")
        // A lock window alone counts as a lock.
        #expect(rows[6].lockAction == .unlock && !rows[6].switchable)
        #expect(rows[7].switchable && rows[7].lock == "unlockable now (lock window)")
        #expect(rows[0].summary == "2 sites · continuous · lock: none")
        #expect(rows[0].activity == "blocking (no end)")
        // What the controls send.
        #expect(rows[2].switchRequest(true) == .setEnabled(block: lockedOff.id.uuidString, enabled: true))
        #expect(rows[5].lockAgainRequest == .lock(block: unlocked.id.uuidString))
    }

    @Test func aRowBeforeTheDaemonsStatusShowsNoActivity() {
        var state = WindowState()
        let block = Fixture.block("Fresh", lock: .delay(minutes: 1))
        state.configuration = Configuration(blocks: [block])
        let row = state.rows(now: Fixture.t0)[0]
        #expect(row.activity == "" && row.lock == "" && row.switchable && row.lockAction == .unlock)
    }

    @Test func refusalsAreShownWithAnUnlockOfferWhileTheBlockExists() {
        let block = Fixture.block("Focus", lock: .delay(minutes: 15))
        var state = Fixture.state([(block, .locked)])
        state.answered(.reply(.refused("Focus is locked")), target: .block(block.id))
        #expect(state.notice == Notice(text: "Refused: Focus is locked", isError: true, refused: .block(block.id)))
        #expect(state.unlockOffer == .block(block.id))
        #expect(state.filterNotice == nil)
        state.answered(.reply(.done("Focus is on")), target: .block(block.id))
        #expect(state.notice == Notice(text: "Focus is on", isError: false))
        #expect(state.unlockOffer == nil)
        // A refused block that is gone offers nothing.
        state.answered(.reply(.refused("locked")), target: .block(UUID()))
        #expect(state.unlockOffer == nil)
        state.answered(.reply(.failed("the store can't be written")), target: .block(block.id))
        #expect(state.notice == Notice(text: "the store can't be written", isError: true))
    }

    @Test func theDaemonLineSaysWhetherItCanBeReachedOrRefusesThisUser() {
        var state = WindowState()
        #expect(state.daemonLine == "Asking corn-controld…")
        #expect(!state.isEmpty)
        state.refreshed(status: .unreachable("can't reach corn-controld at /run/x.sock: it isn't running (No such file or directory)"),
                        snapshot: nil, monotonic: 0)
        #expect(state.daemonLine == "corn-controld can't be reached: can't reach corn-controld at /run/x.sock: it isn't running (No such file or directory). The window keeps trying.")
        state.refreshed(status: .unreachable("can't reach corn-controld at /run/x.sock: Permission denied"), snapshot: nil, monotonic: 0)
        #expect(state.reach == .notAllowed("can't reach corn-controld at /run/x.sock: Permission denied"))
        state.refreshed(status: .reply(.refused("corn-controld answers only root and its owner (uid 1000), not uid 1001")), snapshot: nil, monotonic: 0)
        #expect(state.daemonLine == "This user may not use corn-controld: corn-controld answers only root and its owner (uid 1000), not uid 1001")
        // It comes back by itself: the next refresh that is answered clears the line.
        state.refreshed(status: .reply(.status(StatusReport(at: Fixture.t0, blocks: [], agentReported: true))),
                        snapshot: .reply(.snapshot(DaemonState())), monotonic: 0)
        #expect(state.daemonLine == nil)
        #expect(state.isEmpty)
    }

    @Test func aFailedRefreshKeepsWhatWasKnown() {
        let block = Fixture.block("Kept")
        var state = Fixture.state([(block, .none)])
        state.refreshed(status: .unreachable("gone"), snapshot: nil, monotonic: 200)
        #expect(state.configuration.blocks.map(\.name) == ["Kept"])
        #expect(!state.isEmpty)
    }

    @Test func theAgentLineSaysWhenItIsntReportingUse() {
        var state = Fixture.state([])
        #expect(state.agentLine == nil)
        state.status?.agentReported = false
        #expect(state.agentLine == "The agent isn't reporting use: no report since corn-controld started, so allowances count as used up.")
        state.status?.agentReported = true
        state.status?.agentSilentSince = Fixture.t0
        state.status?.browsersClosed = true
        #expect(state.agentLine?.hasPrefix("The agent isn't reporting use: silent since ") == true)
        #expect(state.agentLine?.hasSuffix("browsers are closed while a block with paths or exceptions is active.") == true)
        // Not while the daemon itself can't be reached.
        state.reach = .unreachable("gone")
        #expect(state.agentLine == nil)
    }

    @Test func countdownsRunOnTheDaemonsTimeCarriedByTheMonotonicClock() {
        let state = Fixture.state([])
        #expect(state.now(monotonic: 130, fallback: .distantPast) == Fixture.t0.addingTimeInterval(30))
        #expect(WindowState().now(monotonic: 130, fallback: Fixture.t0) == Fixture.t0)
    }
}

@Suite struct BlockTextTests {
    @Test func summaryActivityAndCountdown() {
        let block = Block(name: "B", mode: .scheduled, web: ["a.test"], apps: [.binary(path: "/usr/bin/game")],
                          segments: [.onDay(0, from: 9 * 60, to: 17 * 60)], lock: .delay(minutes: 120))
        #expect(BlockText.summary(block) == "1 site · 1 app · Mon 09:00–17:00 · lock: delay 2 h")
        let status = BlockStatus(id: block.id, name: "B", activity: .blocking, lock: .locked)
        #expect(BlockText.activity(status, now: Fixture.t0, updating: true, separator: " · ") == "blocking · next change: finishing the update…")
        #expect(BlockText.countdown(61.2) == "1:02")
        #expect(BlockText.countdown(-5) == "0:00")
    }
}
