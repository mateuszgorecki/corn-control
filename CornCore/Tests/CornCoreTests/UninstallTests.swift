import Foundation
import Testing
@testable import CornCore

@Suite struct UninstallTests {
    let t0 = local(2026, 12, 1, 18, 0)  // Tuesday
    /// Tuesday 17:00–19:00: active at `t0`.
    let evening = Segment(day: 1, startMinute: 17 * 60, endMinute: 19 * 60)
    let cooldown = ResolverCooldown.standard

    func controller(_ blocks: [Block], filters: [Filter] = []) -> DaemonController {
        DaemonController(state: DaemonState(configuration: Configuration(blocks: blocks, filters: filters)),
                         engine: LockEngine(clock: warsaw), lastUsageReport: t0)
    }

    func uninstall(_ c: inout DaemonController) -> DaemonReply { c.handle(.requestUninstall, at: t0) }

    @Test func refusedWhileABlockIsActiveUnderAClosedLock() {
        let locked = Block(name: "Evening", mode: .scheduled, web: ["video.example"], segments: [evening], lock: .delay(minutes: 60))
        var c = controller([locked])
        let why = "Evening is active and locked; uninstall once it ends or after unlocking"
        #expect(c.status(at: t0).uninstall == .refused(why))
        #expect(uninstall(&c) == .refused(why))
        #expect(c.state.uninstall == nil)
        // Outside its schedule it doesn't stand in the way.
        let later = t0.addingTimeInterval(2 * 3600)
        #expect(c.status(at: later).uninstall == .available)
        guard case .done = c.handle(.requestUninstall, at: later) else { Issue.record("uninstall after the block ended"); return }
        #expect(c.state.uninstall == .requested(at: later))
    }

    @Test func refusedWhileAFilterIsOnUnderAClosedLockButNotForProtection() {
        let adult = Filter(name: "Adult", extraDomains: ["x.example"], lock: .delay(minutes: 1))
        var c = controller([], filters: [Filter.protection, adult])
        let why = "the Adult filter is on and locked; uninstall after unlocking it"
        #expect(c.status(at: t0).uninstall == .refused(why))
        #expect(uninstall(&c) == .refused(why))
        #expect(c.state.uninstall == nil)
        // Once unlocked it no longer stands in the way; Protection (always locked) never does.
        guard case .done = c.handle(.unlockFilter(filter: "Adult", text: nil), at: t0) else { Issue.record("unlock"); return }
        let later = t0.addingTimeInterval(60)
        #expect(c.handle(.status, at: later) == .status(c.status(at: later)))
        #expect(c.status(at: later).uninstall == .available)
        // A locked filter that is off doesn't either.
        var off = adult
        off.enabled = false
        var d = controller([], filters: [Filter.protection, off])
        guard case .done = uninstall(&d) else { Issue.record("uninstall with the locked filter off"); return }
    }

    @Test func blockAndFilterReasonsAreGivenTogether() {
        let locked = Block(name: "Evening", mode: .scheduled, web: ["video.example"], segments: [evening], lock: .delay(minutes: 60))
        let adult = Filter(name: "Adult", extraDomains: ["x.example"], lock: .delay(minutes: 60))
        let ads = Filter(name: "Ads", extraDomains: ["y.example"], lock: .delay(minutes: 60))
        let c = controller([locked], filters: [adult, ads])
        #expect(c.uninstallRefusal(at: t0) == "Evening is active and locked; uninstall once it ends or after unlocking; "
            + "the Adult, Ads filters are on and locked; uninstall after unlocking them")
    }

    @Test func finishingIsDroppedWhenAFilterIsLockedAgainMeanwhile() {
        let adult = Filter(name: "Adult", extraDomains: ["x.example"], lock: .delay(minutes: 1))
        var c = controller([], filters: [adult])
        guard case .done = c.handle(.unlockFilter(filter: "Adult", text: nil), at: t0) else { Issue.record("unlock"); return }
        let unlocked = t0.addingTimeInterval(60)
        guard case .done = c.handle(.requestUninstall, at: unlocked) else { Issue.record("uninstall while unlocked"); return }
        // The filter is locked again by hand before the cooldown ends.
        #expect(c.handle(.lockFilter(filter: "Adult"), at: unlocked.addingTimeInterval(60)) == .done("Adult locked again"))
        let end = unlocked.addingTimeInterval(ResolverCooldown.standard)
        #expect(c.finishUninstall(at: end) { _ in } == "uninstalling stopped: the Adult filter is on and locked; uninstall after unlocking it")
        #expect(c.state.uninstall == nil)
        #expect(c.state.configuration.filters == [adult])
    }

    @Test func activeBlocksWithoutAClosedLockDontStandInTheWay() {
        let open = Block(name: "Open", web: ["a.example"])
        let unlocked = Block(name: "Unlocked", web: ["b.example"], lock: .delay(minutes: 1))
        let off = Block(name: "Off", enabled: false, web: ["c.example"], lock: .delay(minutes: 60))
        var c = controller([open, unlocked, off])
        guard case .done = c.handle(.unlock(block: "Unlocked", text: nil), at: t0) else { Issue.record("unlock"); return }
        let now = t0.addingTimeInterval(60)
        #expect(c.handle(.status, at: now) == .status(c.status(at: now)))
        #expect(c.status(at: now).uninstall == .available)
        guard case .done = c.handle(.requestUninstall, at: now) else { Issue.record("uninstall"); return }
        #expect(c.status(at: now).uninstall == .waiting(until: nil))
    }

    @Test func immediateWhenNothingLockedRunsAndNoFilterIsOn() throws {
        var c = controller([Block(name: "Open", web: ["a.example"])], filters: [Filter(name: "Off", enabled: false)])
        guard case .done = uninstall(&c) else { Issue.record("uninstall"); return }
        // The resolver aims at nothing; with no filter on, the cooldown has nothing to wait for.
        var resolver = ResolverCooldown()
        resolver.update(desired: c.state.configuration.filters, at: t0, cooldown: cooldown)
        resolver.update(desired: Uninstall.resolverFilters(c.state.configuration.filters, phase: c.state.uninstall),
                        at: t0, cooldown: cooldown)
        #expect(Uninstall.resolverGone(resolver, systemDown: true))
        #expect(!Uninstall.resolverGone(resolver, systemDown: false))
        var saved: DaemonState?
        #expect(c.finishUninstall(at: t0) { saved = $0 } == nil)
        #expect(c.state == DaemonState(uninstall: .done(at: t0)))
        #expect(saved == c.state)
        #expect(c.status(at: t0).uninstall == .done(at: t0))
    }

    @Test func protectionGoesOnlyAfterItsCooldownWhichARestartKeepsAndCancelStops() throws {
        let filters = [Filter.protection, Filter(name: "Adult", sources: [], extraDomains: ["x.example"])]
        var c = controller([], filters: filters)
        var resolver = ResolverCooldown()
        resolver.update(desired: filters, at: t0, observed: 0, cooldown: cooldown)
        guard case .done = uninstall(&c) else { Issue.record("uninstall"); return }
        let aimed = { (c: DaemonController) in Uninstall.resolverFilters(c.state.configuration.filters, phase: c.state.uninstall) }
        resolver.update(desired: aimed(c), at: t0, observed: 0, cooldown: cooldown)
        #expect(resolver.appliesAt(cooldown: cooldown)[Filter.protectionID] == t0.addingTimeInterval(cooldown))
        #expect(resolver.enforced?.contains { $0.id == Filter.protectionID && $0.enabled } == true)
        #expect(!Uninstall.resolverGone(resolver, systemDown: true))

        // A restart: the daemon's state and the cooldown come back from disk, the wait goes on.
        let store = Store(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(c.state)
        c = DaemonController(state: try store.load(), engine: c.engine, lastUsageReport: t0)
        #expect(c.state.uninstall == .requested(at: t0))
        resolver = try JSONDecoder().decode(ResolverCooldown.self, from: JSONEncoder().encode(resolver))
        let almost = t0.addingTimeInterval(cooldown - 60)
        resolver.update(desired: aimed(c), at: almost, observed: cooldown - 60, cooldown: cooldown)
        #expect(!Uninstall.resolverGone(resolver, systemDown: true))
        // Moving the clock forward alone doesn't end it (observed time counts too).
        let skipped = t0.addingTimeInterval(cooldown + 60)
        resolver.update(desired: aimed(c), at: skipped, observed: cooldown - 30, cooldown: cooldown)
        #expect(!Uninstall.resolverGone(resolver, systemDown: true))

        // Cancel: the filters are wanted again and apply at once, nothing waits.
        var cancelled = c
        var back = resolver
        #expect(cancelled.handle(.cancelUninstall, at: almost) == .done("uninstalling cancelled; everything stays as it was"))
        #expect(cancelled.state.uninstall == nil)
        back.update(desired: aimed(cancelled), at: almost, observed: cooldown - 60, cooldown: cooldown)
        #expect(back.pending.isEmpty)
        #expect(back.enforced == filters)

        // Without a cancel it ends after the cooldown, and only then can the uninstall finish.
        let end = t0.addingTimeInterval(cooldown)
        resolver.update(desired: aimed(c), at: end, observed: cooldown, cooldown: cooldown)
        #expect(Uninstall.resolverGone(resolver, systemDown: true))
        #expect(c.finishUninstall(at: end) { _ in } == nil)
        #expect(c.state.isTombstone)
    }

    @Test func finishingIsDroppedWhenALockedBlockBecameActiveMeanwhile() {
        let locked = Block(name: "Evening", mode: .scheduled, web: ["video.example"], segments: [evening], lock: .delay(minutes: 60))
        var c = controller([locked])
        let before = t0.addingTimeInterval(-2 * 3600)  // 16:00, before the block starts
        guard case .done = c.handle(.requestUninstall, at: before) else { Issue.record("uninstall"); return }
        #expect(c.finishUninstall(at: t0) { _ in } == "uninstalling stopped: Evening is active and locked; uninstall once it ends or after unlocking")
        #expect(c.state.uninstall == nil)
        #expect(c.state.configuration.blocks == [locked])
    }

    @Test func aFailedSaveKeepsTheUninstallWaiting() {
        struct Full: Error {}
        var c = controller([Block(name: "Open")])
        guard case .done = uninstall(&c) else { Issue.record("uninstall"); return }
        #expect(c.finishUninstall(at: t0) { _ in throw Full() } != nil)
        #expect(c.state.uninstall == .requested(at: t0))
        #expect(c.state.configuration.blocks.count == 1)
    }

    @Test func finishingRemovesTheStatisticsFirstAndWaitsWhileTheyCantBeRemoved() {
        struct Busy: Error {}
        let open = Block(name: "Open")
        var c = DaemonController(state: DaemonState(configuration: Configuration(blocks: [open])),
                                 engine: LockEngine(clock: warsaw), lastUsageReport: t0)
        let counted = c.recordStop(StopEvent(at: t0, block: open.id, kind: .app, target: "com.example.game"))
        #expect(counted)
        c.statsSaved()
        guard case .done = uninstall(&c) else { Issue.record("uninstall"); return }

        // stats.json can't be removed: nothing is saved, the uninstall still waits (and is tried again).
        var saved: [DaemonState] = []
        let busy = c.finishUninstall(at: t0, removeStats: { throw Busy() }) { saved.append($0) }
        #expect(busy?.hasPrefix("uninstalling waits: the statistics can't be removed") == true)
        #expect(saved.isEmpty && c.state.uninstall == .requested(at: t0))
        #expect(c.status(at: t0).uninstall == .waiting(until: nil))
        #expect(c.stats.recent.count == 1)

        // Removed, but the tombstone can't be saved: still waiting, the statistics are written again.
        var removed = 0
        #expect(c.finishUninstall(at: t0, removeStats: { removed += 1 }) { _ in throw Busy() } != nil)
        #expect(removed == 1 && c.state.uninstall == .requested(at: t0))
        #expect(c.stats.recent.count == 1 && c.statsUnsaved)

        // Removed and saved: done, with nothing left to save.
        #expect(c.finishUninstall(at: t0, removeStats: { removed += 1 }) { saved.append($0) } == nil)
        #expect(removed == 2 && saved == [DaemonState(uninstall: .done(at: t0))])
        #expect(c.stats == BlockStats() && !c.statsUnsaved)
        // The tombstone counts nothing more.
        let late = c.recordStop(StopEvent(at: t0 + 60, block: open.id, kind: .app, target: "com.example.game"))
        #expect(!late)
        #expect(c.stats == BlockStats() && !c.statsUnsaved)
    }

    @Test func aRefusedFinishKeepsTheStatistics() {
        let locked = Block(name: "Evening", mode: .scheduled, web: ["video.example"], segments: [evening], lock: .delay(minutes: 60))
        var c = controller([locked])
        guard case .done = c.handle(.requestUninstall, at: t0 - 2 * 3600) else { Issue.record("uninstall"); return }
        var removed = false
        #expect(c.finishUninstall(at: t0, removeStats: { removed = true }) { _ in } != nil)
        #expect(!removed)
    }

    @Test func theTombstoneStopsReinstallation() throws {
        var c = controller([Block(name: "Open")], filters: Filter.presets)
        guard case .done = uninstall(&c) else { Issue.record("uninstall"); return }
        #expect(c.finishUninstall(at: t0) { _ in } == nil)
        // A restart finds the tombstone: no built-in filters come back.
        let store = Store(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.save(c.state)
        c = DaemonController(state: try store.load(), engine: c.engine, lastUsageReport: t0)
        #expect(c.state.isTombstone)
        #expect(c.presetsToAdd.isEmpty)
        #expect(DaemonController().presetsToAdd == Filter.presets)
        #expect(Uninstall.resolverFilters(Filter.presets, phase: c.state.uninstall).isEmpty)
        // Nothing can be set up through requests either.
        let refusal = DaemonReply.refused("corn-control is uninstalled; `cornctl uninstall --cancel` sets it up again")
        #expect(c.handle(.saveFilter(Filter.protection), at: t0) == refusal)
        #expect(c.handle(.saveBlock(Block(name: "New")), at: t0) == refusal)
        #expect(c.handle(.importConfiguration(Configuration(filters: Filter.presets)), at: t0) == refusal)
        #expect(c.handle(.setFilterEnabled(filter: "Protection", enabled: true), at: t0) == refusal)
        // The agent, still running until the app unregisters it, gets the empty configuration and nothing is recorded.
        let report = c.handle(.reportUsage(UsageReport(seconds: [:], at: t0)), at: t0)
        #expect(report == .snapshot(DaemonState(uninstall: .done(at: t0))))
        #expect(c.handle(.requestUninstall, at: t0) == .done("already uninstalled"))
        // Setting it up again is the user's explicit step.
        #expect(c.handle(.cancelUninstall, at: t0) == .done("set up again"))
        #expect(c.state == DaemonState())
        #expect(c.presetsToAdd == Filter.presets)
    }

    @Test func statusAndStateKeepOlderClientsWorking() throws {
        // A state or status without the uninstall field (an older daemon) decodes with none.
        let state = DaemonState(configuration: Configuration(blocks: [Block(name: "A")]))
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as! [String: Any]
        #expect(json["uninstall"] == nil)
        json["uninstall"] = nil
        #expect(try JSONDecoder().decode(DaemonState.self, from: JSONSerialization.data(withJSONObject: json)) == state)
        let report = StatusReport(at: t0, blocks: [])
        let decoded = try JSONDecoder().decode(StatusReport.self, from: JSONEncoder().encode(report))
        #expect(decoded.uninstall == nil)
        let waiting = StatusReport(at: t0, blocks: [], uninstall: .waiting(until: t0))
        #expect(try JSONDecoder().decode(StatusReport.self, from: JSONEncoder().encode(waiting)) == waiting)
    }

    @Test func theResolverCountsAsDownOnlyWhenServicePfAndItsReferencesAreGone() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corn-control-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let system = FakeResolverSystem()
        system.answers = true
        system.pfOn = false
        let g = ResolverGuard(paths: ResolverPaths(store: dir), system: system)
        #expect(g.isDown)
        g.reconcile(settings: Filter.protection.resolver, at: t0)
        #expect(!g.isDown)
        // A pf reference that can't be released keeps it up, though the service and the anchor went.
        system.releaseFails = true
        g.reconcile(settings: nil, at: t0)
        #expect(!system.loaded && !system.anchor)
        #expect(!g.isDown)
        system.releaseFails = false
        g.reconcile(settings: nil, at: t0)
        #expect(g.isDown)
        #expect(ResolverGuard(paths: ResolverPaths(store: dir), system: nil).isDown)
    }

    @Test func theStoreKeepsOnlyTheTombstoneAndTheClock() throws {
        let fm = FileManager.default
        let store = fm.temporaryDirectory.appendingPathComponent("corn-control-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: store) }
        let paths = ResolverPaths(store: store)
        for dir in [paths.directory, paths.binary.deletingLastPathComponent(), store.appendingPathComponent("lists"),
                    PolicyPaths(store: store).originals] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for file in [paths.config, paths.binary, paths.cooldownState, store.appendingPathComponent("lists/a.txt"),
                     PolicyPaths(store: store).original("org.example"), store.appendingPathComponent("state.json"),
                     store.appendingPathComponent("clock.json")] {
            try Data("x".utf8).write(to: file)
        }
        let flags = FakeFlags()
        try flags.setImmutable(paths.config, true)
        try flags.setImmutable(paths.binary, true)
        try Uninstall.remove(Uninstall.storeItems(store, resolver: paths), flags: flags)
        #expect(flags.immutable.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: store.path).sorted() == ["clock.json", "state.json"])
        // Running it again finds nothing to remove.
        try Uninstall.remove(Uninstall.storeItems(store, resolver: paths), flags: flags)
    }
}
