import Foundation
import Testing
@testable import CornCore

@Suite struct SettingsGuardTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = WeekClock(calendar: { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }())
    var engine: LockEngine { LockEngine(clock: clock) }

    let ext = SettingsGuard.extensionsDirectory
    var dateAndTime: SessionProcess { SessionProcess(pid: 201, path: ext + "DateAndTime Extension.appex/Contents/MacOS/DateAndTime Extension") }
    var loginItems: SessionProcess { SessionProcess(pid: 202, path: ext + "LoginItems.appex/Contents/MacOS/LoginItems") }
    var network: SessionProcess { SessionProcess(pid: 203, path: ext + "Network.appex/Contents/MacOS/Network") }

    let locked = Block(name: "Focus", web: ["video.example"], lock: .delay(minutes: 60))

    func policy(_ blocks: [Block], filters: [Filter] = [], usage: UsageLedger = [:]) -> EffectivePolicy {
        EffectivePolicy(configuration: Configuration(blocks: blocks, filters: filters), at: now, usage: usage, clock: clock)
    }

    func order(_ processes: [SessionProcess], _ policy: EffectivePolicy, locks: [UUID: LockState] = [:],
               settings: [Int32] = [100]) -> SettingsGuardOrder? {
        SettingsGuard.order(processes: processes, settingsPIDs: settings, policy: policy, locks: locks, engine: engine)
    }

    @Test func panesAreToldApartByTheExtensionPath() {
        #expect(SettingsGuard.pane(executablePath: dateAndTime.path) == .dateAndTime)
        #expect(SettingsGuard.pane(executablePath: loginItems.path) == .loginItems)
        #expect(SettingsGuard.pane(executablePath: network.path) == nil)
        // The panes' intents extensions run for Siri and Shortcuts, not for the pane.
        #expect(SettingsGuard.pane(executablePath: ext + "DateTimeIntentsExtension.appex/Contents/MacOS/DateTimeIntentsExtension") == nil)
        #expect(SettingsGuard.pane(executablePath: ext + "LoginItemsIntentsExtension.appex/Contents/MacOS/LoginItemsIntentsExtension") == nil)
        #expect(SettingsGuard.pane(executablePath: "/System/iOSSupport" + dateAndTime.path) == nil)
        #expect(SettingsGuard.pane(executablePath: "/Applications/DateAndTime Extension.appex/Contents/MacOS/DateAndTime Extension") == nil)
    }

    @Test func aLockedBlockingBlockClosesSettingsAndTheGuardedPanes() throws {
        let o = try #require(order([network, dateAndTime, loginItems], policy([locked]), settings: [100, 101]))
        #expect(o.panes == [.dateAndTime, .loginItems])
        #expect(o.pids == [100, 101, 201, 202])
        #expect(o.block == "Focus")
        #expect(o.message.contains("Date & Time and Login Items & Extensions"))
        #expect(!o.pids.contains(network.pid))
    }

    @Test func networkAndOtherPanesAreNeverTouched() {
        let other = SessionProcess(pid: 204, path: ext + "ScreenTimePreferencesExtension.appex/Contents/MacOS/ScreenTimePreferencesExtension")
        #expect(order([network, other], policy([locked])) == nil)
    }

    @Test func nothingIsClosedWithoutSystemSettings() {
        #expect(order([dateAndTime], policy([locked]), settings: []) == nil)
    }

    @Test func onlyProtectionActiveNeverGuards() {
        #expect(order([dateAndTime, loginItems], policy([], filters: [Filter.protection])) == nil)
    }

    @Test func theGuardNeedsABlockThatIsBothBlockingAndLocked() throws {
        // Unlocked: no lock at all.
        #expect(order([dateAndTime], policy([Block(name: "Open", web: ["video.example"])])) == nil)
        // Locked, but switched off.
        var off = locked
        off.enabled = false
        #expect(order([dateAndTime], policy([off])) == nil)
        // Locked, but unlocked for now.
        let unlocked = [locked.id: LockState(unlockedUntil: now.addingTimeInterval(60))]
        #expect(order([dateAndTime], policy([locked]), locks: unlocked) == nil)
        // The unlock ran out: locked again.
        let expired = [locked.id: LockState(unlockedUntil: now.addingTimeInterval(-60))]
        #expect(order([dateAndTime], policy([locked]), locks: expired) != nil)
        // Locked, but metering with allowance left rather than blocking.
        var metered = locked
        metered.continuousBreak = .allowance(minutes: 30, reset: .day)
        #expect(order([dateAndTime], policy([metered])) == nil)
        // The allowance is used up: blocking.
        let period = try #require(metered.allowancePeriod(at: now, clock: clock)).0
        #expect(order([dateAndTime], policy([metered], usage: [period: 30 * 60])) != nil)
    }

    @Test func aLockWindowCountsOnlyWhileItForbidsUnlocking() {
        // Locked all day, every day, with no lock of its own.
        var windowed = Block(name: "Evenings", web: ["video.example"])
        windowed.lockWindow = LockWindow(kind: .lockedDuring, startMinute: 0, endMinute: minutesPerDay - 1)
        #expect(order([loginItems], policy([windowed]))?.panes == [.loginItems])
        windowed.lockWindow = LockWindow(kind: .unlockableOnlyDuring, startMinute: 0, endMinute: minutesPerDay - 1)
        #expect(order([loginItems], policy([windowed])) == nil)
    }
}
