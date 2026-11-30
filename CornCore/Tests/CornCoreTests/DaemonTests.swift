import Foundation
import Testing
@testable import CornCore

@Suite struct DaemonControllerTests {
    let t0 = local(2026, 12, 1, 18, 0)  // Tuesday

    func controller(_ blocks: [Block]) -> DaemonController {
        DaemonController(
            state: DaemonState(configuration: Configuration(blocks: blocks)),
            engine: LockEngine(clock: warsaw, unlockedDuration: 15 * 60)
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
        // The unlock expires and the block is locked again.
        c.tick(at: after.addingTimeInterval(15 * 60))
        #expect(c.state.locks.isEmpty)
        guard case .refused = c.handle(.setEnabled(block: "Social", enabled: false), at: after.addingTimeInterval(15 * 60)) else {
            Issue.record("disable relocked block"); return
        }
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

    @Test func statusShowsActiveBlocks() {
        let evening = Block(name: "Evening", mode: .scheduled, web: ["video.example"],
                            segments: (0..<7).map { Segment(day: $0, startMinute: 17 * 60, endMinute: 24 * 60, breakRule: .allowance(minutes: 10, reset: .day)) })
        let always = Block(name: "Always", web: ["a.example"], lock: .delay(minutes: 5))
        let off = Block(name: "Off", enabled: false)
        let c = controller([evening, always, off])

        let night = c.status(at: t0)
        #expect(night.blocks.map(\.activity) == [.metering(remaining: 600), .blocking, .disabled])
        #expect(night.blocks.map(\.lock) == [.none, .locked, .none])
        #expect(c.status(at: local(2026, 12, 1, 10, 0)).blocks[0].activity == .inactive)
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

        let mode = try FileManager.default.attributesOfItem(atPath: store.locksURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func emptyDirectoryLoadsEmptyState() throws {
        #expect(try Store(directory: tempDir()).load() == DaemonState())
    }

    @Test func corruptFileIsAnError() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir)
        try store.save(DaemonState())
        try Data("{".utf8).write(to: store.configurationURL)
        #expect(throws: (any Error).self) { try store.load() }
    }

    /// A pending delay survives a daemon restart: save, reload, and the countdown keeps its start.
    @Test func pendingDelaySurvivesRestart() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let engine = LockEngine(clock: warsaw, unlockedDuration: 15 * 60)
        let t0 = local(2026, 12, 1, 18, 0)
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [Block(name: "S", web: ["a.example"], lock: .delay(minutes: 10))])), engine: engine)
        _ = c.handle(.unlock(block: "S", text: nil), at: t0)
        try Store(directory: dir).save(c.state)

        var restarted = DaemonController(state: try Store(directory: dir).load(), engine: engine)
        #expect(restarted.state == c.state)
        #expect(restarted.handle(.removeSite(block: "S", rule: "a.example"), at: t0.addingTimeInterval(600)) == .done("removed a.example from S"))
    }

    @Test func wireRoundTrip() throws {
        let block = Block(name: "x", lock: .delay(minutes: 1))
        let requests: [DaemonRequest] = [.status, .importConfiguration(Configuration(blocks: [block])), .unlock(block: "x", text: nil)]
        for r in requests { #expect(try DaemonWire.decode(DaemonRequest.self, from: DaemonWire.encode(r)) == r) }
        let reply = DaemonReply.snapshot(DaemonState(configuration: Configuration(blocks: [block]), locks: [block.id: LockState(unlockRequestedAt: .now)]))
        #expect(try DaemonWire.decode(DaemonReply.self, from: DaemonWire.encode(reply)) == reply)
    }
}
