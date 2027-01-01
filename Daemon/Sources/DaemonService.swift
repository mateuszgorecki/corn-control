import CornCore
import CornXPC
import Foundation
import os

let log = Logger(subsystem: "pl.mateusz.corncontrol", category: "daemon")

/// Logs to the unified log and to stdout (the dev daemon's log file).
func say(_ message: String) {
    log.notice("\(message, privacy: .public)")
    print(message)
}

/// Owns the state: serves XPC requests, ticks the schedule and persists every change.
/// All state is touched on `queue` only.
final class DaemonService: NSObject, CornDaemonXPC, NSXPCListenerDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "pl.mateusz.corncontrol.daemon.state")
    private var controller: DaemonController
    private let store: Store
    private let clients: ClientCheck
    private var lastActive: [UUID: String] = [:]
    /// Whether the last status saw the agent silent, so the change is logged once.
    private var reportsMissing = false
    /// Whether the backstop closed browsers at its last pass, so the change is logged once.
    private var closingBrowsers = false
    /// Writes the resolver's files; told about every change.
    var resolver: ResolverService?
    /// Keeps `cornctl` on PATH (production only); synced on every heartbeat and state change.
    var commandLink: CommandLinkKeeper?
    /// The only time the daemon decides with.
    let time: TrustedTime
    /// Watches the executable for an update (when the daemon watches it at all); the app's request reads it now.
    var update: BinaryWatcher?
    /// The version the agent sent with its last usage report.
    private var agentVersion: ComponentVersion?
    /// Whether an agent reported since this daemon started.
    private var agentReported = false
    private let version = ComponentVersion.current

    /// `presets` adds the built-in filters to a store that has no filters (the production daemon); a refused
    /// import is logged and the daemon runs without them.
    init(store: Store, clients: ClientCheck, time: TrustedTime, presets: Bool = false) throws {
        self.store = store
        self.clients = clients
        self.time = time
        // The agent gets `Metering.silenceLimit` from now to send its first usage report.
        let start = time.instant()
        // A gap since the last heartbeat is an outage; written at once, so a crash loop still records it.
        let beat = Heartbeat.started(at: start.date, saved: store.loadHeartbeat())
        if let gap = beat.outages.last, gap.to == start.date { say(gap.summary) }
        // Statistics never decide anything: an unreadable file is logged and the daemon starts them afresh.
        // After an uninstall none are kept (a removal that failed then is tried again here).
        let state = try store.load()
        var stats = BlockStats()
        if state.isTombstone {
            Self.removeStats(store)
        } else {
            do { stats = try store.loadStats() } catch {
                log.error("can't read the statistics, starting them afresh: \(String(describing: error), privacy: .public)")
            }
        }
        controller = DaemonController(state: state, engine: LockEngine(clock: .system(), observed: start.observed),
                                      lastUsageReport: start.date, heartbeat: beat, stats: stats)
        do { try store.saveHeartbeat(beat) } catch {
            log.error("can't save the heartbeat: \(String(describing: error), privacy: .public)")
        }
        self.presets = presets
        super.init()
        if controller.state.isTombstone { say("uninstalled: setting nothing up (`cornctl uninstall --cancel` sets it up again)") }
        // A restart is not silence: the agent gets the whole limit from this start (and is told apart in the log).
        say("daemon just started: waiting for the agent until "
            + start.date.addingTimeInterval(Metering.silenceLimit).formatted(date: .omitted, time: .standard))
        addPresets(at: start.date)
    }

    /// Whether a store without filters gets the built-in ones.
    private let presets: Bool

    /// Adds the built-in filters that are missing (none to the tombstone).
    private func addPresets(at now: Date) {
        let missing = presets ? controller.presetsToAdd : []
        guard !missing.isEmpty else { return }
        // One state change saved at once, so an interrupted start adds all of them or none, and the next
        // start tries again.
        var config = controller.state.configuration
        config.filters += missing
        var rng = SystemRandomNumberGenerator()
        let (reply, _) = controller.handle(.importConfiguration(config), at: now, rng: &rng) { [store] in try store.save($0) }
        if case .done = reply {
            say("added the built-in filters: \(missing.map(\.name).joined(separator: ", "))")
        } else {
            // Better to run without them (and say so) than not to enforce anything at all.
            say("can't add the built-in filters (\(reply)); running without them")
        }
    }

    /// The daemon is uninstalled (its state is the tombstone). Call on `queue`.
    var isUninstalled: Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        return controller.state.isTombstone
    }

    /// The filters and the pure domains of the blocks blocking now, for the resolver. Call on `queue`.
    func resolverInputs() -> (filters: [Filter], blockDomains: Set<String>) {
        dispatchPrecondition(condition: .onQueue(queue))
        // An uninstall aims the resolver at no filter: those that were on wait out their cooldown.
        return (Uninstall.resolverFilters(controller.state.configuration.filters, phase: controller.state.uninstall),
                controller.policy(at: now()).dnsDomains)
    }

    // MARK: XPC

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        switch clients {
        case .anyone: break
        case let .requirement(req): connection.setCodeSigningRequirement(req)
        case .nobody:
            log.error("refused XPC client pid \(connection.processIdentifier): daemon has no Team ID")
            return false
        }
        connection.exportedInterface = NSXPCInterface(with: CornDaemonXPC.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func handle(_ request: Data, withReply reply: @escaping @Sendable (Data) -> Void) {
        queue.async {
            let answer: DaemonReply
            do {
                answer = self.apply(try DaemonWire.decode(DaemonRequest.self, from: request))
            } catch {
                answer = .failed("bad request: \(error)")
            }
            reply((try? DaemonWire.encode(answer)) ?? Data())
        }
    }

    /// Runs one request; a change that can't be saved is rolled back.
    private func apply(_ request: DaemonRequest) -> DaemonReply {
        refreshClock()
        if case .migrateFromScript = request { return migrateFromScript() }
        if case .checkForUpdate = request {
            // Only a reading of the file, after this reply: the exit still needs its two readings and the handoff.
            guard let update else { return .done("not watching my executable (dev mode)") }
            say("asked to check my executable for an update")
            update.checkNow()
            return .done("checking my executable for an update")
        }
        var rng = SystemRandomNumberGenerator()
        let (answer, changed) = controller.handle(request, at: now(), rng: &rng) { state in
            do { try store.save(state) } catch {
                log.error("save failed: \(String(describing: error), privacy: .public)")
                throw error
            }
        }
        if case let .reportUsage(r) = request, case .snapshot = answer {
            if r.agent != agentVersion || !agentReported {
                say("the agent runs " + (r.agent?.summary ?? "a version from before versions"))
            }
            agentVersion = r.agent
            agentReported = true
        }
        if case let .reportUsage(r) = request {
            if r.final == true, case .snapshot = answer { say("the agent's last report before it exits was recorded") }
            if r.showsLiveness, case .snapshot = answer {
                if reportsMissing { say("usage reports from the agent resumed") }
                reportsMissing = false
            }
            saveStats()
        }
        if case .refreshFilters = request { resolver?.sync(refreshAll: true) }
        if case var .status(report) = answer {
            report.resolver = resolver?.status()
            report.clock = time.tamper
            report.commandLink = commandLink?.state
            report.daemonVersion = version
            report.agentVersion = agentVersion
            report.agentReported = agentReported
            report.updateWait = update?.replaced == true ? updateExitPutOff : nil
            if case .waiting(nil) = report.uninstall { report.uninstall = .waiting(until: resolver?.cooldownEnds) }
            return .status(report)
        }
        guard changed else { return answer }
        if case .cancelUninstall = request, controller.state.uninstall == nil {
            addPresets(at: now())
            syncCommandLink()
        }
        resolver?.sync()
        if case .done = answer { say("change: \(request.summary)") }
        report()
        if case .requestUninstall = request { finishUninstallIfReady() }
        return answer
    }

    // MARK: Uninstall

    /// An uninstall that waits is being finished (the resolver is taking everything down).
    private var finishing = false

    /// Finishes a waiting uninstall once the resolver enforces no filter any more and everything is down:
    /// takes the rest down, removes the resolver's side of the store and writes the tombstone. A locked block
    /// that became active meanwhile drops the uninstall instead. Call on `queue`.
    func finishUninstallIfReady() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard case .requested = controller.state.uninstall, !finishing else { return }
        guard controller.uninstallRefusal(at: now()) == nil, let resolver else { return finishUninstall() }
        guard resolver.uninstallReady else { return }
        finishing = true
        say("uninstall: nothing is enforced any more; taking everything down")
        resolver.takeDown { [self] removed in
            finishing = false
            if removed { finishUninstall() }
        }
    }

    private func finishUninstall() {
        if let why = controller.finishUninstall(at: now(), removeStats: { [store] in try store.removeStats() },
                                                persist: { [store] in try store.save($0) }) {
            say(why)
            resolver?.sync()
        } else {
            say("uninstalled: the services can be unregistered")
        }
        syncCommandLink()
        report()
    }

    /// Keeps `cornctl` on PATH, or removes it once the daemon is uninstalled. Call on `queue`.
    func syncCommandLink() {
        dispatchPrecondition(condition: .onQueue(queue))
        commandLink?.sync(uninstalled: controller.state.isTombstone)
    }

    /// Refuses or starts the migration from `corn-control-macos.sh`: imports its names and pages (step 2
    /// of `ScriptMigration`, through the lock rules), then hands the rest to the resolver's queue.
    private func migrateFromScript() -> DaemonReply {
        if controller.state.uninstall != nil {
            return .refused("corn-control is being uninstalled or is uninstalled; it doesn't take over from corn-control-macos.sh")
        }
        guard let resolver, resolver.canMigrate else {
            return .refused("this daemon runs no resolver (dev mode), so it can't take over from corn-control-macos.sh")
        }
        if let why = resolver.migrationReadiness().refusal {
            say("migration refused: \(why)")
            return .refused(why)
        }
        let script = ScriptImport.read(resolver.scriptLayout)
        var notes: [String] = []
        var rng = SystemRandomNumberGenerator()
        let persist: (DaemonState) throws -> Void = { [store] in try store.save($0) }
        var config = script.applied(to: controller.state.configuration)
        var (reply, _) = controller.handle(.importConfiguration(config), at: now(), rng: &rng, persist: persist)
        if case .refused = reply, !script.allowedNames.isEmpty {
            // A locked Adult filter can't take allowed names (they loosen it); it then blocks more than the
            // script did, never less.
            config = script.applied(to: controller.state.configuration, allowlist: false)
            (reply, _) = controller.handle(.importConfiguration(config), at: now(), rng: &rng, persist: persist)
            notes.append("the allowed names were not imported because the Adult filter is locked")
        }
        guard case .done = reply else { return .failed("can't import corn-control-macos.sh's lists: \(reply)") }
        if !script.skipped.isEmpty { notes.append("left out lines that are not domains: \(script.skipped.joined(separator: ", "))") }
        say("migration: imported \(script.extraDomains.count) extra and \(script.allowedNames.count) allowed name(s) "
            + "and \(script.blockedPages.count) blocked page(s) from corn-control-macos.sh")
        report()
        resolver.sync()
        resolver.migrate()
        return .done((["migration from corn-control-macos.sh started; `cornctl status` follows it"] + notes).joined(separator: "; "))
    }

    /// Trusted time now; hands the observed time of the same reading to the lock engine, so waits and
    /// unlocks count it. Call on `queue` before every decision.
    private func now() -> Date {
        let (date, observed) = time.instant()
        controller.engine.observed = observed
        return date
    }

    /// Picks up the current system time zone (cheap; also covers a missed change notification).
    private func refreshClock() {
        var clock = WeekClock.system()
        clock.holds = time.holds
        if clock.calendar.timeZone != controller.engine.clock.calendar.timeZone {
            say("time zone is now \(clock.calendar.timeZone.identifier)")
        }
        controller.engine.clock = clock
    }

    /// How long the agent has gone without a recorded report (since this daemon's start when none came). Call on `queue`.
    func agentQuietFor() -> TimeInterval {
        dispatchPrecondition(condition: .onQueue(queue))
        return controller.lastUsageReport.map { now().timeIntervalSince($0) } ?? .infinity
    }

    /// What the process backstop enforces now: the policy with its own ledger (allowances suspended while
    /// the agent is silent) and the browsers it closes while the agent is silent. Call on `queue`.
    func backstopInputs() -> (policy: EffectivePolicy, browsers: BrowserBackstop?) {
        dispatchPrecondition(condition: .onQueue(queue))
        let now = now()
        // Log the agent going silent when it happens, not only at the next minute tick.
        if controller.usageReportsMissing(at: now) && !reportsMissing { report() }
        let browsers = controller.browserBackstop(at: now)
        if (browsers != nil) != closingBrowsers {
            closingBrowsers = browsers != nil
            say(closingBrowsers
                ? "the agent is silent and \(browsers!.block.name) has paths or exceptions: closing browsers"
                : "no longer closing browsers")
        }
        return (controller.policy(at: now), browsers)
    }

    /// Counts a stop the process backstop performed and saves the statistics. Call on `queue`.
    func recordStop(_ event: StopEvent) {
        dispatchPrecondition(condition: .onQueue(queue))
        if controller.recordStop(event) { saveStats() }
    }

    /// Removes `stats.json`; a failure is logged (a start from the tombstone tries again).
    private static func removeStats(_ store: Store) {
        do { try store.removeStats() } catch {
            log.error("can't remove the statistics: \(String(describing: error), privacy: .public)")
        }
    }

    /// Writes the statistics if they changed; a failure is logged and tried again at the next change, and
    /// never touches blocking. Call on `queue`.
    private func saveStats() {
        guard controller.statsUnsaved else { return }
        do {
            try store.saveStats(controller.stats)
            controller.statsSaved()
        } catch {
            log.error("can't save the statistics: \(String(describing: error), privacy: .public)")
        }
    }

    /// Writes the heartbeat: when the daemon last ran, the agent's last report and its browsers. Call on `queue`.
    func beat() {
        dispatchPrecondition(condition: .onQueue(queue))
        do { try store.saveHeartbeat(controller.heartbeat(at: now())) } catch {
            log.error("can't save the heartbeat: \(String(describing: error), privacy: .public)")
        }
        syncCommandLink()
    }

    /// Why the last update exit was put off, so a repeated reason is logged once.
    private var updateExitPutOff: String?

    /// An update replaced the executable: waits for the resolver's guarded writes in flight and saves the pf
    /// enable reference the guard holds only in memory, saves the clock,
    /// the state and a heartbeat marked as an update exit (with the metering watermark), then exits so launchd's
    /// KeepAlive starts the new binary, which reads all of it. Nothing is torn down: pf, the resolver's
    /// settings and the file flags stay as they are, so blocking has no gap. A save that fails keeps this
    /// daemon running; the next check tries again. Call on `queue`.
    /// `noticed` is how long ago the new executable was first noticed.
    func exitForUpdate(noticed: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(queue))
        // The switch is timed up to the exit itself: the handoff (resolver drain, saves) counts too.
        let called = DispatchTime.now().uptimeNanoseconds
        refreshClock()
        // The exit's time is read after the drain, which can take long (a guard pass downloading the resolver):
        // the new daemon measures its restart, and keeps the metering watermark, from it.
        let outcome = UpdateHandoff.prepare(blocked: resolver?.updateExitBlocked, drain: { try resolver?.drainGuard() },
                                            now: { self.now() }, saves: [
            ("the trusted clock", { _ in try self.time.saveOrThrow() }),
            ("the state", { _ in try self.store.save(self.controller.state) }),
            ("the heartbeat", { try self.store.saveHeartbeat(self.controller.updateExitHeartbeat(at: $0)) }),
        ])
        switch outcome {
        case .exit:
            let switched = noticed + Double(DispatchTime.now().uptimeNanoseconds - called) / 1e9
            say("a new corn-controld is on disk: exiting so launchd starts it (blocking stays in force; "
                + "\(String(format: "%.1f", switched)) s after it was noticed)")
            exit(0)
        case let .stay(why):
            if why != updateExitPutOff { say("a new corn-controld is on disk, staying for now: \(why)") }
            updateExitPutOff = why
        }
    }

    /// Network time ended the reboot holds; `back` is how far trusted time went back. Call on `queue`.
    func timeConfirmed(back: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(queue))
        if back > 0 { controller.clockMovedBack(to: now()) }
        tick(reason: "network time")
    }

    // MARK: Schedule

    /// Advances locks and recomputes which blocks are active. Call on `queue`.
    func tick(reason: String) {
        dispatchPrecondition(condition: .onQueue(queue))
        refreshClock()
        let now = now()
        time.save()
        let advanced = controller.tick(at: now)
        if advanced { say("lock state advanced (\(reason))") }
        if controller.pruneUsage(at: now) || advanced {
            do { try store.save(controller.state) } catch {
                log.error("save after tick failed: \(String(describing: error), privacy: .public)")
            }
        }
        controller.pruneStats(at: now)
        saveStats()
        report(reason: reason)
        resolver?.sync()
        finishUninstallIfReady()
    }

    /// Logs blocks whose activity changed since the last report.
    private func report(reason: String? = nil) {
        let status = controller.status(at: now())
        if status.usageReportsMissing && !reportsMissing {
            say("the agent is silent for \(Int(Metering.silenceLimit)) s"
                + (agentReported ? "" : " (none of its reports reached this daemon since it started)")
                + ": allowances count as used up")
        }
        reportsMissing = status.usageReportsMissing
        let now = Dictionary(status.blocks.map { ($0.id, $0.activity.kind) }, uniquingKeysWith: { a, _ in a })
        for b in status.blocks where lastActive[b.id] != b.activity.kind {
            say("\(b.name): \(b.activity.kind)" + (reason.map { " (\($0))" } ?? ""))
        }
        lastActive = now
    }
}

extension DaemonRequest {
    /// Short log line without the full imported configuration.
    var summary: String {
        switch self {
        case let .importConfiguration(c): "import of \(c.blocks.count) blocks"
        case let .checkImport(c): "check of an import of \(c.blocks.count) blocks"
        case let .unlock(block, text): "unlock \(block)" + (text == nil ? "" : " (answer)")
        case let .saveBlock(block): "save \(block.name)"
        case let .deleteBlock(block): "delete \(block)"
        case let .saveFilter(filter): "save filter \(filter.name)"
        case let .unlockFilter(filter, text): "unlock filter \(filter)" + (text == nil ? "" : " (answer)")
        default: "\(self)"
        }
    }
}

extension BlockStatus.Activity {
    /// The activity without the remaining allowance, for change logs.
    var kind: String {
        switch self {
        case .disabled: "disabled"
        case .inactive: "inactive"
        case .blocking: "blocking"
        case .metering: "counting allowance"
        case .allowanceUsedUp: "allowance used up"
        }
    }
}
