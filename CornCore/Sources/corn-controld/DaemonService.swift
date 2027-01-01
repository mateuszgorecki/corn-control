import CornCore
import CornSocket
import Foundation

/// Owns the state: serves socket requests, ticks the schedule and persists every change. All state is touched on
/// `queue` only. The Linux counterpart of `Daemon/Sources/DaemonService.swift`, without the migration from the
/// macOS script.
final class DaemonService: @unchecked Sendable {
    let queue = DispatchQueue(label: "pl.mateusz.corncontrol.daemon.state")
    private var controller: DaemonController
    private let store: Store
    /// Who may connect and send what; the owner is read again for every connection.
    private let access: @Sendable () -> PeerPolicy
    /// Each peer's process as read when it connected, for the agent check.
    let peerReads = PeerReads()
    private var lastActive: [UUID: String] = [:]
    /// The only time the daemon decides with.
    let time: TrustedTime
    /// Watches the executable for an update (when the daemon watches it at all).
    var update: BinaryWatcher?
    /// Writes the resolver's files and keeps the resolver up; told about every change.
    var resolver: ResolverService?
    private let version = ComponentVersion.current
    /// Whether a store without filters gets the built-in ones (production).
    private let presets: Bool
    /// What the agent's last usage report said (in memory only), for `status`.
    private var agentReported = false
    private var agentVersion: ComponentVersion?
    private var agentBrowsers: [AgentBrowser]?
    private var agentPresence: String?

    /// `presets` adds the built-in filters a store lacks (the production daemon), as on macOS but switched off: a start
    /// leaves the system's DNS alone until the user switches a filter on.
    init(store: Store, access: @escaping @Sendable () -> PeerPolicy, time: TrustedTime, presets: Bool = false) throws {
        self.store = store
        self.access = access
        self.time = time
        let start = time.instant()
        // A gap since the last heartbeat is an outage; written at once, so a crash loop still records it.
        let beat = Heartbeat.started(at: start.date, saved: store.loadHeartbeat())
        if let gap = beat.outages.last, gap.to == start.date { say(gap.summary) }
        let state = try store.load()
        var stats = BlockStats()
        if state.isTombstone {
            do { try store.removeStats() } catch { logError("can't remove the statistics: \(error)") }
        } else {
            do { stats = try store.loadStats() } catch {
                logError("can't read the statistics, starting them afresh: \(error)")
            }
        }
        controller = DaemonController(state: state, engine: LockEngine(clock: .system(), observed: start.observed),
                                      lastUsageReport: start.date, heartbeat: beat, stats: stats)
        do { try store.saveHeartbeat(beat) } catch {
            logError("can't save the heartbeat: \(error)")
        }
        self.presets = presets
        if state.isTombstone { say("uninstalled: setting nothing up (`cornctl uninstall --cancel` sets it up again)") }
        addPresets(at: start.date)
    }

    /// Adds the built-in filters that are missing (none to the tombstone), in one saved change.
    private func addPresets(at now: Date) {
        let missing = presets ? controller.presetsToAdd(switchedOn: false) : []
        guard !missing.isEmpty else { return }
        var config = controller.state.configuration
        config.filters += missing
        var rng = SystemRandomNumberGenerator()
        let (reply, _) = controller.handle(.importConfiguration(config), at: now, rng: &rng) { [store] in try store.save($0) }
        if case .done = reply {
            say("added the built-in filters: \(missing.map(\.name).joined(separator: ", "))")
        } else {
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

    // MARK: Socket

    /// Why a peer is not served, as the whole encoded reply; `nil` serves it.
    func admit(_ peer: PeerCredentials) -> Data? {
        let policy = access()
        guard let why = policy.refusal(for: peer) else {
            if case .installed = policy.agent { peerReads.record(peer, AgentPeer.read(peer.pid)) }
            return nil
        }
        say("refused a client (uid \(peer.uid), pid \(peer.pid)): \(why)")
        return try? DaemonWire.encode(DaemonReply.refused(why))
    }

    /// Answers one request from a served peer.
    func handle(_ data: Data, from peer: PeerCredentials, reply: @escaping @Sendable (Data) -> Void) {
        queue.async {
            let answer: DaemonReply
            do {
                let request = try DaemonWire.decode(DaemonRequest.self, from: data)
                let atConnect = self.peerReads.take(peer)
                if let why = self.access().refusal(for: request, from: peer, atConnect: atConnect, process: { AgentPeer.read($0) }) {
                    say("refused \(request.summary) from pid \(peer.pid): \(why)")
                    answer = .refused(why)
                } else {
                    answer = self.apply(request)
                }
            } catch {
                answer = .failed("bad request: \(error)")
            }
            reply((try? DaemonWire.encode(answer)) ?? Data())
        }
    }

    /// Runs one request; a change that can't be saved is rolled back.
    private func apply(_ request: DaemonRequest) -> DaemonReply {
        refreshClock()
        if let why = LinuxScope.unavailable(request) { return .failed(why) }
        if case .checkForUpdate = request {
            guard let update else { return .done("not watching my executable (dev mode)") }
            say("asked to check my executable for an update")
            update.checkNow()
            return .done("checking my executable for an update")
        }
        var rng = SystemRandomNumberGenerator()
        let (answer, changed) = controller.handle(request, at: now(), rng: &rng) { state in
            do { try store.save(state) } catch {
                logError("save failed: \(error)")
                throw error
            }
        }
        if case let .reportUsage(report) = request {
            saveStats()
            if case .snapshot = answer {
                agentReported = true
                agentVersion = report.agent
                agentBrowsers = report.seen
                agentPresence = report.presence
            }
        }
        if case .refreshFilters = request { resolver?.sync(refreshAll: true) }
        if case var .status(report) = answer {
            report.resolver = resolver?.status()
            report.clock = time.tamper
            report.daemonVersion = version
            report.agentReported = agentReported
            report.agentVersion = agentVersion
            // Always a list, so `cornctl` says whether the agent runs (empty until it reports).
            report.agentBrowsers = agentBrowsers ?? []
            report.agentPresence = agentPresence
            report.updateWait = update?.replaced == true ? updateExitPutOff : nil
            if case .waiting(nil) = report.uninstall { report.uninstall = .waiting(until: resolver?.cooldownEnds) }
            return .status(report)
        }
        guard changed else { return answer }
        if case .cancelUninstall = request, controller.state.uninstall == nil { addPresets(at: now()) }
        resolver?.sync()
        if case .done = answer { say("change: \(request.summary)") }
        report()
        if case .requestUninstall = request { finishUninstallIfReady() }
        return answer
    }

    // MARK: Uninstall

    /// An uninstall that waits is being finished (the resolver is taking everything down).
    private var finishing = false

    /// Finishes a waiting uninstall once the resolver enforces no filter any more and everything is down: takes the
    /// rest down, removes the resolver's side of the store and writes the tombstone. A locked block that became
    /// active meanwhile drops the uninstall instead. Call on `queue`.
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
            say("uninstalled: the unit can be disabled and the package removed")
        }
        report()
    }

    /// Trusted time now; hands the observed time of the same reading to the lock engine. Call on `queue`.
    private func now() -> Date {
        let (date, observed) = time.instant()
        controller.engine.observed = observed
        return date
    }

    /// Picks up the current system time zone.
    private func refreshClock() {
        var clock = WeekClock.system()
        clock.holds = time.holds
        if clock.calendar.timeZone != controller.engine.clock.calendar.timeZone {
            say("time zone is now \(clock.calendar.timeZone.identifier)")
        }
        controller.engine.clock = clock
    }

    /// What the process backstop enforces now: the policy (allowances suspended while the agent is silent, which on
    /// Linux is always) and the browsers it would close (`LinuxBrowserBackstop`). Call on `queue`.
    func backstopInputs() -> (policy: EffectivePolicy, browsers: BrowserBackstop?) {
        dispatchPrecondition(condition: .onQueue(queue))
        let now = now()
        return (controller.policy(at: now), controller.browserBackstop(at: now))
    }

    /// Counts a stop the process backstop performed and saves the statistics. Call on `queue`.
    func recordStop(_ event: StopEvent) {
        dispatchPrecondition(condition: .onQueue(queue))
        if controller.recordStop(event) { saveStats() }
    }

    private func saveStats() {
        guard controller.statsUnsaved else { return }
        do {
            try store.saveStats(controller.stats)
            controller.statsSaved()
        } catch {
            logError("can't save the statistics: \(error)")
        }
    }

    /// Writes the heartbeat. Call on `queue`.
    func beat() {
        dispatchPrecondition(condition: .onQueue(queue))
        do { try store.saveHeartbeat(controller.heartbeat(at: now())) } catch {
            logError("can't save the heartbeat: \(error)")
        }
    }

    private var updateExitPutOff: String?

    /// An update replaced the executable: saves the clock, the state and a heartbeat marked as an update exit,
    /// then exits so systemd (`Restart=always`) starts the new binary. A save that fails keeps this daemon running;
    /// the next check tries again. Call on `queue`.
    func exitForUpdate(noticed: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(queue))
        refreshClock()
        let outcome = UpdateHandoff.prepare(blocked: nil, drain: { try resolver?.drainGuard() }, now: { self.now() }, saves: [
            ("the trusted clock", { _ in try self.time.saveOrThrow() }),
            ("the state", { _ in try self.store.save(self.controller.state) }),
            ("the heartbeat", { try self.store.saveHeartbeat(self.controller.updateExitHeartbeat(at: $0)) }),
        ])
        switch outcome {
        case .exit:
            say("a new corn-controld is on disk: exiting so systemd starts it (\(String(format: "%.1f", noticed)) s after it was noticed)")
            exit(0)
        case let .stay(why):
            if why != updateExitPutOff { say("a new corn-controld is on disk, staying for now: \(why)") }
            updateExitPutOff = why
        }
    }

    /// Network time ended the reboot holds; `back` is how far trusted time went back. The caller ticks after it
    /// through the ticker, which re-arms for the corrected minutes. Call on `queue`.
    func timeConfirmed(back: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(queue))
        if back > 0 { controller.clockMovedBack(to: now()) }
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
                logError("save after tick failed: \(error)")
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
        let now = Dictionary(status.blocks.map { ($0.id, $0.activity.kind) }, uniquingKeysWith: { a, _ in a })
        for b in status.blocks where lastActive[b.id] != b.activity.kind {
            say("\(b.name): \(b.activity.kind)" + (reason.map { " (\($0))" } ?? ""))
        }
        lastActive = now
    }
}

/// What the Linux daemon doesn't do: taking over from the macOS script. Its request says so instead of pretending
/// to work.
enum LinuxScope {
    static func unavailable(_ request: DaemonRequest) -> String? {
        switch request {
        case .migrateFromScript:
            "taking over from corn-control-macos.sh is macOS only; nothing was changed"
        default:
            nil
        }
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
        case .reportUsage: "usage report"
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
