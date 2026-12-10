import Foundation
import Testing
@testable import CornCore

@Suite struct DaemonControllerTests {
    let t0 = local(2026, 12, 1, 18, 0)  // Tuesday

    func controller(_ blocks: [Block]) -> DaemonController {
        DaemonController(
            state: DaemonState(configuration: Configuration(blocks: blocks)),
            engine: LockEngine(clock: warsaw),
            lastUsageReport: t0
        )
    }

    @Test func delayLockRefusesLooseningUntilUnlockedAndWaited() {
        var c = controller([Block(name: "Social", web: ["reddit.com"], lock: .delay(minutes: 30))])
        guard case .refused = c.handle(.removeSite(block: "social", rule: "reddit.com"), at: t0) else {
            Issue.record("remove-site on a locked block must be refused"); return
        }
        #expect(c.handle(.addSite(block: "Social", rule: "x.com"), at: t0) == .done("added x.com to Social"))
        #expect(c.state.configuration.blocks[0].web == ["reddit.com", "x.com"])

        guard case .done = c.handle(.unlock(block: "Social", text: nil), at: t0) else { Issue.record("unlock"); return }
        #expect(c.status(at: t0).blocks[0].lock == .waiting(until: t0.addingTimeInterval(30 * 60)))
        guard case .refused = c.handle(.removeSite(block: "Social", rule: "reddit.com"), at: t0.addingTimeInterval(29 * 60)) else {
            Issue.record("still refused while the delay runs"); return
        }
        let after = t0.addingTimeInterval(30 * 60)
        #expect(c.handle(.removeSite(block: "Social", rule: "reddit.com"), at: after) == .done("removed reddit.com from Social"))
        #expect(c.state.configuration.blocks[0].web == ["x.com"])
        // The unlock has no end: a day later the block is still unlocked, until it is locked again.
        let day = after.addingTimeInterval(24 * 3600)
        c.tick(at: day)
        #expect(c.status(at: day).blocks[0].lock == .unlocked(until: nil, untilLockedAgain: true))
        #expect(c.handle(.lock(block: "social"), at: day) == .done("Social locked again"))
        #expect(c.state.locks.isEmpty)
        #expect(c.status(at: day).blocks[0].lock == .locked)
        guard case .refused = c.handle(.setEnabled(block: "Social", enabled: false), at: day) else {
            Issue.record("disable relocked block"); return
        }
    }

    @Test func lockAgainAnswersForEveryState() {
        let window = LockWindow(kind: .unlockableOnlyDuring, startMinute: 17 * 60, endMinute: 19 * 60)
        var c = DaemonController(
            state: DaemonState(configuration: Configuration(
                blocks: [Block(name: "Social", lock: .delay(minutes: 30)), Block(name: "Free"),
                         Block(name: "Window", lockWindow: window)],
                filters: [Filter.protection, Filter(name: "Adult", extraDomains: ["x.example"], lock: .delay(minutes: 1))])),
            engine: LockEngine(clock: warsaw), lastUsageReport: t0)
        #expect(c.handle(.lock(block: "Social"), at: t0) == .done("Social is already locked"))
        _ = c.handle(.unlock(block: "Social", text: nil), at: t0)
        #expect(c.handle(.lock(block: "Social"), at: t0) == .done("unlock of Social cancelled; it stays locked"))
        #expect(c.state.locks.isEmpty)
        #expect(c.handle(.lock(block: "Free"), at: t0) == .done("Free has no lock"))
        #expect(c.handle(.lock(block: "Nope"), at: t0) == .failed("no block named Nope"))
        // A lock window alone allows changes now: nothing to lock again until it is unlocked.
        #expect(c.status(at: t0).blocks[2].lock == .unlocked(until: nil))
        #expect(c.handle(.lock(block: "Window"), at: t0) == .done("Window is not unlocked; its lock window allows changes now"))
        #expect(c.handle(.unlock(block: "Window", text: nil), at: t0) == .done("Window is already unlocked"))
        let late = t0.addingTimeInterval(3 * 3600)
        #expect(c.status(at: late).blocks[2].lock == .locked)
        #expect(c.handle(.lock(block: "Window"), at: late) == .done("Window is already locked"))
        // Filters lock again the same way; Protection is always locked.
        _ = c.handle(.unlockFilter(filter: "Adult", text: nil), at: t0)
        c.tick(at: late)
        #expect(c.status(at: late).filters[1].lock == .unlocked(until: nil, untilLockedAgain: true))
        #expect(c.handle(.lockFilter(filter: "Adult"), at: late) == .done("Adult locked again"))
        #expect(c.status(at: late).filters[1].lock == .locked)
        #expect(c.handle(.lockFilter(filter: "Protection"), at: late) == .done("Protection is always locked"))
    }

    /// Lock state saved by an older daemon with a window still running reads as unlocked with no end.
    @Test func anOldUnlockWindowStaysUnlockedUntilLockedAgain() {
        var c = controller([Block(name: "Social", lock: .delay(minutes: 30))])
        let id = c.state.configuration.blocks[0].id
        c.state.locks[id] = LockState(unlockedUntil: t0.addingTimeInterval(60))
        c.tick(at: t0)
        #expect(c.state.locks[id] == LockState(unlocked: true))
        let later = t0.addingTimeInterval(3600)
        #expect(c.status(at: later).blocks[0].lock == .unlocked(until: nil, untilLockedAgain: true))
        #expect(c.handle(.lock(block: "Social"), at: later) == .done("Social locked again"))
    }

    /// An app that knows only `unlocked(until:)` reads an unlock with no end as one without a time.
    @Test func anOlderAppDecodesAnUnlockWithNoEnd() throws {
        enum OldLockStatus: Codable, Equatable { case none, locked, unlocked(until: Date?) }
        let new = try JSONEncoder().encode(BlockStatus.LockStatus.unlocked(until: nil, untilLockedAgain: true))
        #expect(try JSONDecoder().decode(OldLockStatus.self, from: new) == .unlocked(until: nil))
        // And the other way round: an older daemon's window still decodes.
        let old = try JSONEncoder().encode(OldLockStatus.unlocked(until: t0))
        #expect(try JSONDecoder().decode(BlockStatus.LockStatus.self, from: old) == .unlocked(until: t0))
    }

    @Test func randomTextUnlockThroughRequests() {
        var c = controller([Block(name: "News", web: ["news.example"], lock: .randomText(length: 8, kind: .characters, hidden: false, clearOnError: false))])
        var rng = SeededRNG(state: 3)
        guard case let .challenge(_, text) = c.handle(.unlock(block: "News", text: nil), at: t0, rng: &rng) else {
            Issue.record("expected a challenge"); return
        }
        #expect(c.status(at: t0).blocks[0].lock == .challenge)
        guard case .refused = c.handle(.unlock(block: "News", text: "wrong"), at: t0) else { Issue.record("wrong text"); return }
        guard case .done = c.handle(.unlock(block: "News", text: text), at: t0) else { Issue.record("right text"); return }
        #expect(c.handle(.setEnabled(block: "News", enabled: false), at: t0) == .done("disabled News"))
    }

    @Test func unlockedBlocksAndUnknownNames() {
        var c = controller([Block(name: "Free", web: ["a.example"])])
        #expect(c.handle(.removeSite(block: "Free", rule: "a.example"), at: t0) == .done("removed a.example from Free"))
        #expect(c.handle(.removeSite(block: "Free", rule: "a.example"), at: t0) == .failed("Free has no site a.example"))
        #expect(c.handle(.addSite(block: "Nope", rule: "b.example"), at: t0) == .failed("no block named Nope"))
        #expect(c.handle(.unlock(block: "Free", text: nil), at: t0) == .done("Free has no lock"))
    }

    @Test func importGoesThroughLocks() {
        let locked = Block(name: "Locked", web: ["a.example"], lock: .delay(minutes: 60))
        let open = Block(name: "Open", web: ["b.example"])
        var c = controller([locked, open])

        var looser = locked
        looser.web = []
        guard case .refused = c.handle(.importConfiguration(Configuration(blocks: [looser, open])), at: t0) else {
            Issue.record("loosening a locked block by import"); return
        }
        guard case .refused = c.handle(.importConfiguration(Configuration(blocks: [open])), at: t0) else {
            Issue.record("dropping a locked block by import"); return
        }
        var stricter = locked
        stricter.web.append("c.example")
        let fresh = Block(name: "Fresh")
        #expect(c.handle(.importConfiguration(Configuration(blocks: [stricter, fresh])), at: t0) == .done("imported 2 blocks"))
        #expect(c.state.configuration.blocks.map(\.name) == ["Locked", "Fresh"])
        guard case .failed = c.handle(.importConfiguration(Configuration(blocks: [fresh, fresh])), at: t0) else {
            Issue.record("duplicate IDs"); return
        }
    }

    @Test func disabledLockedBlockGoesWithoutUnlock() {
        var off = Block(name: "Off", web: ["a.example"], lock: .delay(minutes: 30))
        off.enabled = false
        let on = Block(name: "On", web: ["b.example"], lock: .delay(minutes: 30))
        var c = controller([off, on])
        #expect(c.handle(.importConfiguration(Configuration(blocks: [on])), at: t0) == .done("imported 1 block"))
        #expect(c.state.configuration.blocks.map(\.name) == ["On"])
        guard case .refused = c.handle(.deleteBlock("On"), at: t0) else { Issue.record("enabled locked block"); return }

        var d = controller([off, on])
        #expect(d.handle(.deleteBlock("Off"), at: t0) == .done("deleted Off"))
        // Re-enabling stays allowed: it tightens.
        var e = controller([off])
        #expect(e.handle(.setEnabled(block: "Off", enabled: true), at: t0) == .done("enabled Off"))
    }

    @Test func importRefusalNamesWhenPendingUnlockPasses() {
        let pending = Block(name: "Pending", web: ["a.example"], lock: .delay(minutes: 30))
        let plain = Block(name: "Plain", web: ["b.example"], lock: .delay(minutes: 30))
        var c = controller([pending, plain])
        guard case .done = c.handle(.unlock(block: "Pending", text: nil), at: t0) else { Issue.record("unlock"); return }
        let at = DaemonController.time(t0.addingTimeInterval(30 * 60))
        #expect(c.handle(.importConfiguration(Configuration(blocks: [Block(name: "New")])), at: t0) == .refused(
            "the import loosens locked blocks or filters: Pending (unlock pending, allowed from \(at)), Plain; unlock them first"))
    }

    /// An allowance segment prepended over a locked blocking segment would win in `activation` (first match)
    /// while authorization saw the old rule: overlapping segments are refused outright.
    @Test func importRefusesOverlappingSegments() {
        let evening = Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60)
        let locked = Block(name: "Evening", mode: .scheduled, web: ["video.example"], segments: [evening], lock: .delay(minutes: 60))
        var c = controller([locked])
        #expect(c.status(at: t0).blocks[0].activity == .blocking)

        var sneaky = locked
        sneaky.segments = [Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60, breakRule: .allowance(minutes: 60, reset: .day)), evening]
        guard case let .failed(message) = c.handle(.importConfiguration(Configuration(blocks: [sneaky])), at: t0) else {
            Issue.record("overlapping segments must be refused"); return
        }
        #expect(message.contains("overlapping segments"))
        #expect(c.state.configuration.blocks == [locked])
        #expect(c.status(at: t0).blocks[0].activity == .blocking)

        // Refused even for an unlocked block, and a segment outside the week is refused too.
        var open = controller([])
        guard case .failed = open.handle(.importConfiguration(Configuration(blocks: [sneaky])), at: t0) else {
            Issue.record("overlaps refused without a lock as well"); return
        }
        var outside = locked
        outside.segments = [Segment(start: minutesPerWeek + 5, end: 10)]
        guard case .failed = open.handle(.importConfiguration(Configuration(blocks: [outside])), at: t0) else {
            Issue.record("segment outside the week"); return
        }
    }

    /// Authorization and activation read overlapping segments the same way (first segment wins).
    @Test func classifierAgreesWithActivationOnOverlaps() {
        let blocking = Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60)
        let old = Block(name: "E", mode: .scheduled, segments: [blocking])
        var new = old
        new.segments = [Segment(day: 1, startMinute: 17 * 60, endMinute: 23 * 60, breakRule: .allowance(minutes: 60, reset: .day)), blocking]
        #expect(new.activation(at: t0, clock: warsaw)?.breakRule == .allowance(minutes: 60, reset: .day))
        #expect(!ChangeClassifier.isTightening(from: old, to: new))
    }

    /// Tightening a random-text lock drops the pending challenge, so the old, shorter text no longer unlocks.
    @Test func strongerLockInvalidatesPendingChallenge() {
        let short = Block(name: "News", web: ["news.example"], lock: .randomText(length: 8, kind: .characters, hidden: false, clearOnError: false))
        var c = controller([short])
        var rng = SeededRNG(state: 5)
        guard case let .challenge(_, text) = c.handle(.unlock(block: "News", text: nil), at: t0, rng: &rng) else {
            Issue.record("expected a challenge"); return
        }
        var longer = short
        longer.lock = .randomText(length: 40, kind: .characters, hidden: true, clearOnError: true)
        #expect(c.handle(.importConfiguration(Configuration(blocks: [longer])), at: t0) == .done("imported 1 block"))
        #expect(c.state.lockState(short.id).challenge == nil)
        #expect(c.handle(.unlock(block: "News", text: text), at: t0) == .failed("no challenge pending for News; ask to unlock it first"))
        guard case .refused = c.handle(.setEnabled(block: "News", enabled: false), at: t0) else {
            Issue.record("the strengthened block must stay locked"); return
        }
        // A new challenge has the new length.
        guard case let .challenge(_, fresh) = c.handle(.unlock(block: "News", text: nil), at: t0, rng: &rng) else {
            Issue.record("expected a new challenge"); return
        }
        #expect(fresh.count == 40)
    }

    /// An unchanged lock keeps its pending delay through an unrelated import.
    @Test func unchangedLockKeepsPendingDelay() {
        let s = Block(name: "S", web: ["a.example"], lock: .delay(minutes: 10))
        var c = controller([s])
        _ = c.handle(.unlock(block: "S", text: nil), at: t0)
        var more = s
        more.web.append("b.example")
        #expect(c.handle(.importConfiguration(Configuration(blocks: [more])), at: t0) == .done("imported 1 block"))
        #expect(c.state.lockState(s.id).unlockRequestedAt == t0)
    }

    /// Snapshots sent to clients never carry the challenge text.
    @Test func snapshotLeavesOutChallenge() {
        var c = controller([Block(name: "News", lock: .randomText(length: 8, kind: .characters, hidden: true, clearOnError: false))])
        guard case .challenge = c.handle(.unlock(block: "News", text: nil), at: t0) else { Issue.record("challenge"); return }
        #expect(c.state.locks.values.first?.challenge != nil)
        guard case let .snapshot(state) = c.handle(.snapshot, at: t0) else { Issue.record("snapshot"); return }
        #expect(state.locks.values.allSatisfy { $0.challenge == nil })
        #expect(state.locks.values.first?.unlockRequestedAt == t0)
    }

    /// Repeated names can't be used to pick a block; its ID can.
    @Test func repeatedNamesNeedTheID() {
        let a = Block(name: "Twin", web: ["a.example"]), b = Block(name: "twin", web: ["b.example"])
        var c = controller([a, b])
        #expect(c.handle(.addSite(block: "Twin", rule: "c.example"), at: t0) == .failed("more than one block is named Twin; use its ID"))
        #expect(c.handle(.addSite(block: b.id.uuidString, rule: "c.example"), at: t0) == .done("added c.example to twin"))
        #expect(c.state.configuration.blocks.map(\.web) == [["a.example"], ["b.example", "c.example"]])
    }

    /// A changed clock (time zone) changes which blocks are active.
    @Test func clockChangeAppliesToStatus() {
        let evening = Block(name: "Evening", mode: .scheduled, segments: [Segment(day: 1, startMinute: 17 * 60, endMinute: 19 * 60)])
        var c = controller([evening])
        #expect(c.status(at: t0).blocks[0].activity == .blocking)  // 18:00 in Warsaw
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        c.engine.clock = WeekClock(calendar: tokyo)  // 02:00 Wednesday in Tokyo
        #expect(c.status(at: t0).blocks[0].activity == .inactive)
    }

    /// A save that fails rolls the change back, so memory matches the disk.
    @Test func failedSaveRollsBack() {
        var c = controller([Block(name: "Free", web: ["a.example"])])
        let before = c.state
        struct DiskFull: Error {}
        var rng = SystemRandomNumberGenerator()
        let (reply, changed) = c.handle(.setEnabled(block: "Free", enabled: false), at: t0, rng: &rng) { _ in throw DiskFull() }
        guard case .failed = reply else { Issue.record("a failed save must fail the request"); return }
        #expect(!changed)
        #expect(c.state == before)

        var saved: DaemonState?
        let (ok, changedNow) = c.handle(.setEnabled(block: "Free", enabled: false), at: t0, rng: &rng) { saved = $0 }
        #expect(ok == .done("disabled Free"))
        #expect(changedNow && saved == c.state)
    }

    @Test func statusShowsActiveBlocks() {
        let evening = Block(name: "Evening", mode: .scheduled, web: ["video.example"],
                            segments: (0..<7).map { Segment(day: $0, startMinute: 17 * 60, endMinute: 24 * 60, breakRule: .allowance(minutes: 10, reset: .day)) })
        let always = Block(name: "Always", web: ["a.example"], lock: .delay(minutes: 5))
        let off = Block(name: "Off", enabled: false)
        let c = controller([evening, always, off])

        let night = c.status(at: t0)
        #expect(night.blocks.map(\.activity) == [.metering(remaining: 600), .blocking, .disabled])
        #expect(night.blocks.map(\.lock) == [.none, .locked, .none])
        #expect(night.blocks.map(\.next) == [.change(ScheduleChange(at: local(2026, 12, 2, 0, 0), then: .inactive)), .never, .never])
        let morning = c.status(at: local(2026, 12, 1, 10, 0)).blocks[0]
        #expect(morning.activity == .inactive)
        #expect(morning.next == .change(ScheduleChange(at: local(2026, 12, 1, 17, 0), then: .allowance(minutes: 10))))
    }
}

@Suite struct StoreTests {
    func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("corn-store-\(UUID().uuidString)", isDirectory: true)
    }

    @Test func roundTrip() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let block = Block(name: "Social", mode: .scheduled, web: ["reddit.com", "youtube.com/shorts"], exceptions: ["reddit.com/r/swift"],
                          apps: [.bundle(id: "com.example.app", path: "/Applications/Example.app")],
                          segments: [Segment(day: 0, startMinute: 9 * 60, endMinute: 17 * 60, breakRule: .allowance(minutes: 5, reset: .segment))],
                          lock: .delay(minutes: 60), lockWindow: LockWindow(kind: .lockedDuring, startMinute: 0, endMinute: 360))
        let requested = Date(timeIntervalSince1970: 1_796_000_000.123)
        let period = AllowancePeriod(blockID: block.id, reset: .segment, start: Date(timeIntervalSince1970: 1_795_990_000))
        let state = DaemonState(
            configuration: Configuration(blocks: [block]),
            locks: [block.id: LockState(unlockRequestedAt: requested)],
            usage: [period: 123.5]
        )
        let store = Store(directory: dir)
        try store.save(state)
        #expect(try store.load() == state)

        let mode = try FileManager.default.attributesOfItem(atPath: store.stateURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(!FileManager.default.fileExists(atPath: store.temporaryURL.path))
    }

    @Test func emptyDirectoryLoadsEmptyState() throws {
        #expect(try Store(directory: tempDir()).load() == DaemonState())
    }

    @Test func corruptFileIsAnError() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir)
        try store.save(DaemonState())
        try Data("{".utf8).write(to: store.stateURL)
        #expect(throws: (any Error).self) { try store.load() }
    }

    /// A pending delay survives a daemon restart: save, reload, and the countdown keeps its start.
    @Test func pendingDelaySurvivesRestart() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = LockEngine(clock: warsaw)
        let t0 = local(2026, 12, 1, 18, 0)
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [Block(name: "S", web: ["a.example"], lock: .delay(minutes: 10))])), engine: engine)
        _ = c.handle(.unlock(block: "S", text: nil), at: t0)
        try Store(directory: dir).save(c.state)

        var restarted = DaemonController(state: try Store(directory: dir).load(), engine: engine)
        #expect(restarted.state == c.state)
        #expect(restarted.handle(.removeSite(block: "S", rule: "a.example"), at: t0.addingTimeInterval(600)) == .done("removed a.example from S"))
    }

    /// A save that fails leaves the previous state on disk whole: a disable that failed doesn't
    /// come back after a restart.
    @Test func failedSaveLeavesPreviousStateOnDisk() throws {
        let dir = tempDir()
        let fm = FileManager.default
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? fm.removeItem(at: dir)
        }
        let store = Store(directory: dir)
        let engine = LockEngine(clock: warsaw)
        let t0 = local(2026, 12, 1, 18, 0)
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [Block(name: "Free", web: ["a.example"])])), engine: engine)
        try store.save(c.state)
        let saved = c.state

        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)  // no new files in the store
        var rng = SystemRandomNumberGenerator()
        let (reply, changed) = c.handle(.setEnabled(block: "Free", enabled: false), at: t0, rng: &rng) { try store.save($0) }
        guard case .failed = reply else { Issue.record("save into a read-only store must fail"); return }
        #expect(!changed)
        #expect(c.state == saved)
        #expect(try store.load() == saved)
    }

    @Test func wireRoundTrip() throws {
        let block = Block(name: "x", lock: .delay(minutes: 1))
        let requests: [DaemonRequest] = [.status, .importConfiguration(Configuration(blocks: [block])), .unlock(block: "x", text: nil)]
        for r in requests { #expect(try DaemonWire.decode(DaemonRequest.self, from: DaemonWire.encode(r)) == r) }
        let reply = DaemonReply.snapshot(DaemonState(configuration: Configuration(blocks: [block]), locks: [block.id: LockState(unlockRequestedAt: .now)]))
        #expect(try DaemonWire.decode(DaemonReply.self, from: DaemonWire.encode(reply)) == reply)
    }
}
