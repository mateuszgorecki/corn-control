import Foundation

/// The daemon's decisions without the system: applies requests to `DaemonState` through the lock rules
/// and advances time-based locks. Time and randomness are passed in.
public struct DaemonController: Sendable {
    public internal(set) var state: DaemonState
    public var engine: LockEngine
    /// When the agent last reported usage (kept in memory only). `nil` means never: allowances count as
    /// used up until the first report. The daemon starts with its start time, a grace period for the agent.
    public private(set) var lastUsageReport: Date?
    /// Up to when reported use has been accounted for: the cap of the next report starts here. Moves with
    /// the ledger, so a report whose save fails leaves it where it was (unlike the heartbeat above).
    private var meteredUntil: Date?
    /// When the agent's last report really arrived, kept across restarts through the heartbeat; `nil`
    /// while none ever did.
    public private(set) var agentHeardAt: Date?
    /// Bundle IDs of the browsers the agent last reported, kept across restarts through the heartbeat.
    public private(set) var reportedBrowsers: Set<String> = []
    /// Spans when the daemon was not running, from the heartbeat.
    public private(set) var outages: [DaemonOutage] = []
    /// At most this many reported browser IDs are kept.
    static let maxBrowsers = 500
    /// The statistics (`stats.json`), kept apart from the state: they never decide anything.
    public private(set) var stats: BlockStats
    /// The statistics changed since `statsSaved()`.
    public internal(set) var statsUnsaved = false

    /// `heartbeat` is the one `Heartbeat.started` made at this start: it gives the outages, the agent's
    /// last report and its browsers.
    public init(state: DaemonState = DaemonState(), engine: LockEngine = LockEngine(), lastUsageReport: Date? = nil,
                heartbeat: Heartbeat? = nil, stats: BlockStats = BlockStats()) {
        self.state = state
        self.stats = stats
        self.engine = engine
        self.lastUsageReport = lastUsageReport
        meteredUntil = lastUsageReport
        if let heartbeat {
            // After an update exit the next report is capped from where the old daemon stopped accounting, so
            // use the agent counted across the restart is credited, not cut to the time since this start.
            if let handed = heartbeat.meteredUntil, let start = lastUsageReport { meteredUntil = min(handed, start) }
            agentHeardAt = heartbeat.agentHeardAt
            reportedBrowsers = Set(heartbeat.browsers.prefix(Self.maxBrowsers))
            outages = heartbeat.outages
        }
    }

    public var clock: WeekClock { engine.clock }

    /// The heartbeat to write at `now`.
    public func heartbeat(at now: Date) -> Heartbeat {
        Heartbeat(at: now, agentHeardAt: agentHeardAt, browsers: reportedBrowsers.sorted(), outages: outages)
    }

    /// The heartbeat to write at `now` just before exiting for an update: marked `updateExit`, with the
    /// metering watermark for the new daemon.
    public func updateExitHeartbeat(at now: Date) -> Heartbeat {
        var beat = heartbeat(at: now)
        beat.updateExit = now
        beat.meteredUntil = meteredUntil.map { min($0, now) }
        return beat
    }

    /// Since when the agent has been silent, while it is (`usageReportsMissing`): its last report, or the
    /// daemon's start when it never reported.
    public func agentSilentSince(at now: Date) -> Date? {
        guard usageReportsMissing(at: now) else { return nil }
        return agentHeardAt ?? lastUsageReport
    }

    /// The browsers the backstop closes at `now`: in force while the agent is silent and a blocking block
    /// needs to see paths or exceptions.
    public func browserBackstop(at now: Date) -> BrowserBackstop? {
        BrowserBackstop(agentSilent: usageReportsMissing(at: now), policy: policy(at: now), reportedIDs: reportedBrowsers,
                        notBrowsers: state.configuration.notBrowsers)
    }

    /// Whether the agent has been silent for longer than `Metering.silenceLimit` (fail closed).
    public func usageReportsMissing(at now: Date) -> Bool {
        guard let last = lastUsageReport else { return true }
        return now.timeIntervalSince(last) > Metering.silenceLimit
    }

    /// The effective policy at `now`, with the stored usage ledger; every allowance counts as used up
    /// while usage reports are missing.
    public func policy(at now: Date) -> EffectivePolicy {
        EffectivePolicy(configuration: state.configuration, at: now, usage: state.usage,
                        allowancesSuspended: usageReportsMissing(at: now), clock: clock)
    }

    /// Advances delay locks and expires unlocks; drops lock state of blocks that no longer exist.
    /// Returns whether the state changed.
    @discardableResult
    public mutating func tick(at now: Date) -> Bool {
        let before = state.locks
        var locks: [UUID: LockState] = [:]
        let items: [any Lockable] = state.configuration.blocks + state.configuration.filters
        for item in items {
            var s = state.lockState(item.id)
            engine.tick(item, state: &s, at: now)
            if s != LockState() { locks[item.id] = s }
        }
        state.locks = locks
        return locks != before
    }

    /// Counts a stop the daemon itself performed (the process backstop); returns whether it was counted.
    @discardableResult
    public mutating func recordStop(_ event: StopEvent) -> Bool {
        guard !state.isTombstone, stats.record(event, clock: clock) else { return false }
        statsUnsaved = true
        return true
    }

    /// Drops statistics past `BlockStats.retentionDays`; returns whether any were dropped.
    @discardableResult
    public mutating func pruneStats(at now: Date) -> Bool {
        guard stats.prune(at: now, clock: clock) else { return false }
        statsUnsaved = true
        return true
    }

    /// The statistics as they are now were written to disk.
    public mutating func statsSaved() { statsUnsaved = false }

    /// Forgets the statistics (an uninstall has removed `stats.json`); nothing is left to save.
    mutating func dropStats() {
        stats = BlockStats()
        statsUnsaved = false
    }

    /// Drops ledger entries past `Metering.retention`; returns whether any were dropped.
    @discardableResult
    public mutating func pruneUsage(at now: Date) -> Bool {
        state.usage.prune(at: now)
    }

    /// Adds the agent's report to the ledger (capped by the time since the previous report) and marks the
    /// agent alive when the report `showsLiveness`: a final report of a terminating agent, or one sent before
    /// its first full tick, records its use but leaves the silence where it was, so an agent killed again and
    /// again before it enforces can't keep the backstop off. Its browser list counts only once the agent
    /// enforces (before that it hasn't listed them). A report from the future is refused as a whole (returns
    /// false): nothing is recorded, the agent isn't marked alive and the next report's cap still starts at
    /// the last recorded one, so the agent keeps the use and sends it again.
    mutating func record(_ report: UsageReport, at now: Date) -> Bool {
        guard report.at <= now.addingTimeInterval(Metering.futureTolerance) else { return false }
        let since = meteredUntil ?? now
        if report.showsLiveness {
            lastUsageReport = now
            agentHeardAt = now
        }
        meteredUntil = now
        if report.enforcing != false, let browsers = report.browsers {
            reportedBrowsers = Set(browsers.prefix(Self.maxBrowsers))
        }
        let before = state.usage
        let blocks = [UUID: Block](state.configuration.blocks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if state.usage.record(report, since: since, at: now, configuration: state.configuration, clock: clock) {
            for (period, seconds) in state.usage {
                let was = before[period] ?? 0
                guard seconds > was else { continue }
                // The use happened between the previous report and now, and not before its period began: a
                // report across midnight charges yesterday's period to yesterday.
                let at = min(max(since, period.start), now)
                stats.addAllowance(seconds - was, block: period.blockID, at: at, clock: clock)
                // The report that fills the period is when its allowance ran out (once a day per block), with
                // the same threshold the policy blocks at: less than a second left. A period that is over by
                // now (yesterday's day, an ended segment) ran out within it, so it is noted at `at`, on its day.
                if let block = blocks[period.blockID],
                   let minutes = block.allowanceMinutes(
                       of: period, from: since.addingTimeInterval(-Metering.futureTolerance), to: now, clock: clock),
                   minutes > 0 {
                    let limit = TimeInterval(minutes * 60)
                    if limit - seconds < 1, limit - was >= 1 {
                        let running = block.runningPeriods(at: now, clock: clock).contains(period)
                        stats.allowanceUsedUp(block: period.blockID, at: running ? now : at, clock: clock)
                    }
                }
            }
            statsUnsaved = true
        }
        // Only blocks the configuration has; a stop stamped ahead of the daemon's time counts at its time.
        for var stop in report.allStops where blocks[stop.block] != nil {
            stop.at = min(stop.at, now)
            stats.record(stop, clock: clock)
            // Even a stop not counted is remembered by its ID, which has to outlive a restart.
            statsUnsaved = true
        }
        return true
    }

    public func status(at now: Date) -> StatusReport {
        let clock = clock
        let suspended = usageReportsMissing(at: now)
        let active = Dictionary(policy(at: now).active.map { ($0.block.id, $0) }, uniquingKeysWith: { a, _ in a })
        let blocks = state.configuration.blocks.map { b in
            let activity: BlockStatus.Activity
            if !b.enabled {
                activity = .disabled
            } else if let a = active[b.id] {
                switch a.state {
                case .blocking: activity = b.allowancePeriod(at: now, clock: clock) == nil ? .blocking : .allowanceUsedUp
                case let .metering(_, remaining): activity = .metering(remaining: remaining)
                }
            } else {
                activity = .inactive
            }
            let next = b.nextChange(at: now, usage: state.usage, allowancesSuspended: suspended, clock: clock)
            return BlockStatus(id: b.id, name: b.name, activity: activity, lock: lockStatus(b, at: now), next: next)
        }
        let filters = state.configuration.filters.map {
            FilterStatus(id: $0.id, name: $0.name, enabled: $0.enabled, lock: lockStatus($0, at: now))
        }
        return StatusReport(at: now, blocks: blocks, usageReportsMissing: usageReportsMissing(at: now), filters: filters,
                            agentSilentSince: agentSilentSince(at: now), browsersClosed: browserBackstop(at: now) != nil,
                            outages: outages, uninstall: uninstallStatus(at: now))
    }

    func lockStatus(_ b: some Lockable, at now: Date) -> BlockStatus.LockStatus {
        if b.alwaysLocked { return .permanent }
        if b.lock == .none && b.lockWindow == nil { return .none }
        let s = state.lockState(b.id)
        if !engine.isLocked(b, state: s, at: now) {
            // `tick` has turned an older daemon's window into an unlock with no end by now.
            return s.isUnlocked(at: now, observed: engine.observed) ? .unlocked(until: nil, untilLockedAgain: true) : .unlocked(until: nil)
        }
        if s.challenge != nil { return .challenge }
        if case let .delay(minutes) = b.lock, let requested = s.unlockRequestedAt {
            return .waiting(until: requested.addingTimeInterval(TimeInterval(minutes * 60)))
        }
        return .locked
    }

    public mutating func handle(_ request: DaemonRequest, at now: Date) -> DaemonReply {
        var rng = SystemRandomNumberGenerator()
        return handle(request, at: now, rng: &rng)
    }

    /// Applies one request and hands a changed state to `persist`. If `persist` throws, the state (and the
    /// metering watermark) is rolled back, so memory keeps matching what was last saved and the agent's
    /// retried report is capped from the last saved one. `changed` tells whether it was saved.
    public mutating func handle<R: RandomNumberGenerator>(
        _ request: DaemonRequest, at now: Date, rng: inout R, persist: (DaemonState) throws -> Void
    ) -> (reply: DaemonReply, changed: Bool) {
        let before = state
        let metered = meteredUntil
        let counted = (stats, statsUnsaved)
        let reply = handle(request, at: now, rng: &rng)
        guard state != before else { return (reply, false) }
        do {
            try persist(state)
        } catch {
            state = before
            meteredUntil = metered
            // The agent sends the report again: its stops and use must not count twice.
            (stats, statsUnsaved) = counted
            return (.failed("the daemon could not save the change: \(error)"), false)
        }
        return (reply, true)
    }

    /// The state as clients may see it: pending random-text challenges are left out, so a hidden
    /// challenge can't be read back.
    public var redactedState: DaemonState {
        var s = state
        for id in s.locks.keys { s.locks[id]?.challenge = nil }
        s.holds = clock.holds.isEmpty ? nil : clock.holds
        return s
    }

    /// Trusted time went back to `now` (network time showed the clock was set forward while the machine
    /// was off): the agent's stamps from ahead of it are brought back, so its next report counts from here
    /// and its silence isn't put off.
    public mutating func clockMovedBack(to now: Date) {
        lastUsageReport = lastUsageReport.map { min($0, now) }
        meteredUntil = meteredUntil.map { min($0, now) }
        agentHeardAt = agentHeardAt.map { min($0, now) }
    }

    /// Applies one request. Locks are advanced to `now` first, so an elapsed delay counts at once.
    public mutating func handle<R: RandomNumberGenerator>(_ request: DaemonRequest, at now: Date, rng: inout R) -> DaemonReply {
        tick(at: now)
        if state.isTombstone {
            switch request {
            case .status, .snapshot, .requestUninstall, .cancelUninstall, .stats: break
            // The agent may still run until the app unregisters it: it gets the empty configuration.
            case .reportUsage: return .snapshot(redactedState)
            default: return .refused("corn-control is uninstalled; `cornctl uninstall --cancel` sets it up again")
            }
        }
        switch request {
        case .status:
            return .status(status(at: now))
        case .snapshot:
            return .snapshot(redactedState)
        case let .addSite(ref, rule):
            let rule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rule.isEmpty else { return .failed("empty rule") }
            return edit(ref, at: now) { b in
                if b.web.contains(WebRule(rule)) { return "\(b.name) already has \(rule)" }
                b.web.append(WebRule(rule))
                return "added \(rule) to \(b.name)"
            }
        case let .removeSite(ref, rule):
            let rule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            return edit(ref, at: now) { b in
                guard b.web.contains(WebRule(rule)) else { return nil }
                b.web.removeAll { $0 == WebRule(rule) }
                return "removed \(rule) from \(b.name)"
            } missing: { "\($0.name) has no site \(rule)" }
        case let .setEnabled(ref, enabled):
            return edit(ref, at: now) { b in
                if b.enabled == enabled { return "\(b.name) is already \(enabled ? "enabled" : "disabled")" }
                b.enabled = enabled
                return "\(enabled ? "enabled" : "disabled") \(b.name)"
            }
        case let .unlock(ref, text):
            return unlock(ref, text: text, at: now, rng: &rng)
        case let .lock(ref):
            switch find(ref) {
            case let .found(i): return lockAgain(state.configuration.blocks[i], at: now)
            case let .failed(reply): return reply
            }
        case let .importConfiguration(new):
            return importConfiguration(new, at: now)
        case let .checkImport(new):
            var copy = self
            let reply = copy.importConfiguration(new, at: now)
            if case .done = reply { return .done("this can be imported; nothing was changed") }
            return reply
        case let .saveBlock(block):
            return save(block, at: now)
        case let .deleteBlock(ref):
            return delete(ref, at: now)
        case let .reportUsage(report):
            guard record(report, at: now) else {
                return .failed("the usage report is ahead of the daemon's time; it was not recorded")
            }
            return .snapshot(redactedState)
        case let .saveFilter(filter):
            return save(filter, at: now)
        case let .deleteFilter(ref):
            return deleteFilter(ref, at: now)
        case let .setFilterEnabled(ref, enabled):
            return editFilter(ref, at: now) { f in
                if f.enabled == enabled { return "\(f.name) is already \(enabled ? "on" : "off")" }
                f.enabled = enabled
                return "switched \(f.name) \(enabled ? "on" : "off")"
            }
        case let .unlockFilter(ref, text):
            switch findFilter(ref) {
            case let .found(i): return unlock(state.configuration.filters[i], text: text, at: now, rng: &rng)
            case let .failed(reply): return reply
            }
        case let .lockFilter(ref):
            switch findFilter(ref) {
            case let .found(i): return lockAgain(state.configuration.filters[i], at: now)
            case let .failed(reply): return reply
            }
        case .refreshFilters:
            let on = state.configuration.filters.filter(\.enabled).count
            return .done("refreshing the lists of \(on) filter\(on == 1 ? " that is" : "s that are") on")
        case .migrateFromScript:
            // The daemon's resolver side runs it (it needs the system); the state alone can't.
            return .failed("this daemon runs no resolver, so it can't take over from corn-control-macos.sh")
        case .requestUninstall:
            return requestUninstall(at: now)
        case .cancelUninstall:
            return cancelUninstall()
        case let .addNotBrowser(id):
            return addNotBrowser(id, at: now)
        case let .removeNotBrowser(id):
            return removeNotBrowser(id, at: now)
        case let .stats(days):
            return .stats(stats.report(days: days, at: now, configuration: state.configuration, clock: clock))
        case .checkForUpdate:
            // The daemon's executable watch runs it (it reads the file system); the state alone can't.
            return .failed("this daemon doesn't watch its executable")
        }
    }

    // MARK: - Requests

    enum Lookup {
        case found(Int)
        case failed(DaemonReply)
    }

    /// Finds a block by UUID or case-insensitive name.
    func find(_ ref: String) -> Lookup {
        let blocks = state.configuration.blocks
        if let id = UUID(uuidString: ref), let i = blocks.firstIndex(where: { $0.id == id }) { return .found(i) }
        let hits = blocks.indices.filter { blocks[$0].name.caseInsensitiveCompare(ref) == .orderedSame }
        switch hits.count {
        case 1: return .found(hits[0])
        case 0: return .failed(.failed("no block named \(ref)"))
        default: return .failed(.failed("more than one block is named \(ref); use its ID"))
        }
    }

    /// Applies `change` to one block if the lock rules allow it. `change` returns the message,
    /// or `nil` when the request doesn't apply (then `missing` gives the error).
    mutating func edit(
        _ ref: String, at now: Date,
        _ change: (inout Block) -> String?,
        missing: (Block) -> String = { "nothing to change in \($0.name)" }
    ) -> DaemonReply {
        let i: Int
        switch find(ref) {
        case let .found(index): i = index
        case let .failed(reply): return reply
        }
        let old = state.configuration.blocks[i]
        var new = old
        guard let message = change(&new) else { return .failed(missing(old)) }
        if new == old { return .done(message) }
        switch engine.authorize(from: old, to: new, state: state.lockState(old.id), at: now) {
        case .allowed:
            var configuration = state.configuration
            configuration.blocks[i] = new
            if let problem = install(configuration, at: now) { return .failed(problem) }
            return .done(message)
        case .needsUnlock:
            return .refused("\(old.name) is locked and this change loosens it; unlock it first")
        }
    }

    mutating func unlock<R: RandomNumberGenerator>(_ ref: String, text: String?, at now: Date, rng: inout R) -> DaemonReply {
        switch find(ref) {
        case let .found(i): return unlock(state.configuration.blocks[i], text: text, at: now, rng: &rng)
        case let .failed(reply): return reply
        }
    }

    /// Starts an unlock of a block or filter, or answers its random-text challenge.
    mutating func unlock<R: RandomNumberGenerator>(_ block: some Lockable, text: String?, at now: Date, rng: inout R) -> DaemonReply {
        if block.alwaysLocked { return .refused("\(block.name) stays locked and can't be unlocked") }
        if block.lock == .none && block.lockWindow == nil { return .done("\(block.name) has no lock") }
        var s = state.lockState(block.id)
        defer { state.locks[block.id] = s == LockState() ? nil : s }
        do {
            if let text {
                try engine.submit(text, for: block, state: &s, at: now)
                return .done(Self.unlockedText(block.name))
            }
            if !engine.isLocked(block, state: s, at: now) {
                return .done("\(block.name) is already unlocked")
            }
            switch try engine.requestUnlock(block, state: &s, at: now, rng: &rng) {
            case .none:
                return .done(Self.unlockedText(block.name))
            case let .wait(until):
                if engine.tick(block, state: &s, at: now) {
                    return .done(Self.unlockedText(block.name))
                }
                return .done("unlock requested; \(block.name) can be loosened from \(Self.time(until))")
            case let .typeText(challenge, _, _):
                return .challenge(block: block.name, text: challenge)
            }
        } catch {
            switch error {
            case .lockWindow: return .refused("\(block.name) can't be unlocked at this time (lock window)")
            case .noChallenge: return .failed("no challenge pending for \(block.name); ask to unlock it first")
            case .wrongText: return .refused("wrong text for \(block.name)")
            case .permanent: return .refused("\(block.name) stays locked and can't be unlocked")
            }
        }
    }

    static func unlockedText(_ name: String) -> String { "\(name) unlocked until you lock it again" }

    /// Locks a block or filter again: ends its unlock or cancels a pending one. Always allowed (it tightens);
    /// the configured lock then holds as it is.
    mutating func lockAgain(_ item: some Lockable, at now: Date) -> DaemonReply {
        if item.alwaysLocked { return .done("\(item.name) is always locked") }
        if item.lock == .none && item.lockWindow == nil { return .done("\(item.name) has no lock") }
        var s = state.lockState(item.id)
        let wasUnlocked = s.isUnlocked(at: now, observed: engine.observed)
        let wasPending = s.unlockRequestedAt != nil || s.challenge != nil
        engine.lockAgain(&s)
        state.locks[item.id] = nil
        if wasUnlocked { return .done("\(item.name) locked again") }
        if wasPending { return .done("unlock of \(item.name) cancelled; it stays locked") }
        if !engine.isLocked(item, state: s, at: now) {
            return .done("\(item.name) is not unlocked; its lock window allows changes now")
        }
        return .done("\(item.name) is already locked")
    }

    /// Creates `block`, or replaces the block with its ID if the lock rules allow the edit.
    mutating func save(_ block: Block, at now: Date) -> DaemonReply {
        var block = block
        block.name = block.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !block.name.isEmpty else { return .failed("a block needs a name") }
        let blocks = state.configuration.blocks
        if blocks.contains(where: { $0.id != block.id && $0.name.caseInsensitiveCompare(block.name) == .orderedSame }) {
            return .failed("a block named \(block.name) already exists")
        }
        if let problem = block.web.lazy.compactMap(\.problem).first ?? block.exceptions.lazy.compactMap(\.problem).first {
            return .failed(problem)
        }
        var configuration = state.configuration
        let existing = blocks.firstIndex(where: { $0.id == block.id })
        if let i = existing { configuration.blocks[i] = block } else { configuration.blocks.append(block) }
        // Validate before the lock rules look at the schedule, as import does.
        if let problem = configuration.problems.first { return .failed(problem) }
        if let i = existing {
            let old = blocks[i]
            if old == block { return .done("\(block.name) is unchanged") }
            if engine.authorize(from: old, to: block, state: state.lockState(old.id), at: now) == .needsUnlock {
                return .refused("\(old.name) is locked and this change loosens it; unlock it first")
            }
        }
        if let problem = install(configuration, at: now) { return .failed(problem) }
        return .done("saved \(block.name)")
    }

    /// Deletes a block if it isn't locked.
    mutating func delete(_ ref: String, at now: Date) -> DaemonReply {
        let i: Int
        switch find(ref) {
        case let .found(index): i = index
        case let .failed(reply): return reply
        }
        let old = state.configuration.blocks[i]
        if engine.authorizeDeletion(of: old, state: state.lockState(old.id), at: now) == .needsUnlock {
            return .refused("\(old.name) is locked; unlock it before deleting it")
        }
        var configuration = state.configuration
        configuration.blocks.remove(at: i)
        if let problem = install(configuration, at: now) { return .failed(problem) }
        return .done("deleted \(old.name)")
    }

    /// Replaces the configuration if no locked block gets looser or disappears.
    /// A configuration without filters keeps the current ones.
    mutating func importConfiguration(_ new: Configuration, at now: Date) -> DaemonReply {
        var new = new
        if new.filters.isEmpty { new.filters = state.configuration.filters }
        if let problem = new.problems.first { return .failed("the imported configuration is invalid: \(problem)") }
        var blocked: [String] = []
        for old in state.configuration.blocks {
            let lock = state.lockState(old.id)
            let decision = new.blocks.first(where: { $0.id == old.id }).map {
                engine.authorize(from: old, to: $0, state: lock, at: now)
            } ?? engine.authorizeDeletion(of: old, state: lock, at: now)
            if decision == .needsUnlock { blocked.append(refusedName(old, at: now)) }
        }
        for old in state.configuration.filters {
            let lock = state.lockState(old.id)
            let decision = new.filters.first(where: { $0.id == old.id }).map {
                engine.authorize(from: old, to: $0, state: lock, at: now)
            } ?? engine.authorizeDeletion(of: old, state: lock, at: now)
            if decision == .needsUnlock { blocked.append(refusedName(old, at: now)) }
        }
        // A new not-a-browser entry spares an app from every block, so it loosens each locked one.
        if !new.notBrowserIDs.isSubset(of: state.configuration.notBrowserIDs) {
            for b in state.configuration.blocks where engine.isLocked(b, state: state.lockState(b.id), at: now) {
                let name = refusedName(b, at: now)
                if !blocked.contains(name) { blocked.append(name) }
            }
        }
        guard blocked.isEmpty else {
            return .refused("the import loosens locked blocks or filters: \(blocked.joined(separator: ", ")); unlock them first")
        }
        if let problem = install(new, at: now) { return .failed(problem) }
        return .done("imported \(new.blocks.count) block\(new.blocks.count == 1 ? "" : "s")")
    }

    /// The item's name for a refusal; a pending delay unlock adds from when the change will pass.
    func refusedName(_ item: some Lockable, at now: Date) -> String {
        guard case let .waiting(until) = lockStatus(item, at: now) else { return item.name }
        return "\(item.name) (unlock pending, allowed from \(Self.time(until)))"
    }

    /// Names of the blocks whose lock is closed at `now`.
    func lockedBlockNames(at now: Date) -> [String] {
        state.configuration.blocks.filter { engine.isLocked($0, state: state.lockState($0.id), at: now) }.map(\.name)
    }

    /// Adds `id` to the not-a-browser list unless a block is locked (the entry spares the app from every block).
    mutating func addNotBrowser(_ id: String, at now: Date) -> DaemonReply {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return .failed("empty bundle ID") }
        if state.configuration.notBrowserIDs.contains(id.lowercased()) { return .done("\(id) is already marked as not a browser") }
        let locked = lockedBlockNames(at: now)
        guard locked.isEmpty else {
            return .refused("marking an app as not a browser loosens locked blocks: \(locked.joined(separator: ", ")); unlock them first")
        }
        var configuration = state.configuration
        configuration.notBrowsers.append(id)
        if let problem = install(configuration, at: now) { return .failed(problem) }
        return .done("marked \(id) as not a browser")
    }

    /// Takes every entry equal to `id` (case-insensitive) off the not-a-browser list.
    mutating func removeNotBrowser(_ id: String, at now: Date) -> DaemonReply {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        var configuration = state.configuration
        configuration.notBrowsers.removeAll { $0.lowercased() == id.lowercased() }
        guard configuration.notBrowsers.count < state.configuration.notBrowsers.count else {
            return .failed("\(id) is not on the not-a-browser list")
        }
        if let problem = install(configuration, at: now) { return .failed(problem) }
        return .done("\(id) counts as a browser again")
    }

    /// Makes an authorized configuration current. Refuses an invalid one (returns why); drops lock state
    /// of removed blocks, and drops a pending unlock (challenge or delay request) of every block whose
    /// lock changed, so it has to be requested again under the new lock. Consumed allowance carries over
    /// to period keys the edit changed, so an edit never resets it.
    mutating func install(_ new: Configuration, at now: Date) -> String? {
        if let problem = new.problems.first { return problem }
        let oldItems: [any Lockable] = state.configuration.blocks + state.configuration.filters
        let newItems: [any Lockable] = new.blocks + new.filters
        let oldLocks = Dictionary(oldItems.map { ($0.id, $0.lock) }, uniquingKeysWith: { a, _ in a })
        var locks: [UUID: LockState] = [:]
        for b in newItems {
            guard var s = state.locks[b.id] else { continue }
            if oldLocks[b.id] != b.lock {
                s.challenge = nil
                s.unlockRequestedAt = nil
                s.unlockRequestedObserved = nil
            }
            if s != LockState() { locks[b.id] = s }
        }
        state.usage.carryOver(from: state.configuration, to: new, at: now, clock: clock)
        state.configuration = new
        state.locks = locks
        return nil
    }

    // MARK: - Filters

    /// Finds a filter by UUID or case-insensitive name.
    func findFilter(_ ref: String) -> Lookup {
        let filters = state.configuration.filters
        if let id = UUID(uuidString: ref), let i = filters.firstIndex(where: { $0.id == id }) { return .found(i) }
        let hits = filters.indices.filter { filters[$0].name.caseInsensitiveCompare(ref) == .orderedSame }
        switch hits.count {
        case 1: return .found(hits[0])
        case 0: return .failed(.failed("no filter named \(ref)"))
        default: return .failed(.failed("more than one filter is named \(ref); use its ID"))
        }
    }

    /// Applies `change` to one filter if the lock rules allow it; `change` returns the message.
    mutating func editFilter(_ ref: String, at now: Date, _ change: (inout Filter) -> String) -> DaemonReply {
        let i: Int
        switch findFilter(ref) {
        case let .found(index): i = index
        case let .failed(reply): return reply
        }
        let old = state.configuration.filters[i]
        var new = old
        let message = change(&new)
        if new == old { return .done(message) }
        if engine.authorize(from: old, to: new, state: state.lockState(old.id), at: now) == .needsUnlock {
            return .refused(Self.lockedMessage(old))
        }
        var configuration = state.configuration
        configuration.filters[i] = new
        if let problem = install(configuration, at: now) { return .failed(problem) }
        return .done(message)
    }

    static func lockedMessage(_ f: Filter) -> String {
        f.alwaysLocked ? "\(f.name) stays locked; this change loosens it"
            : "\(f.name) is locked and this change loosens it; unlock it first"
    }

    /// Creates `filter`, or replaces the filter with its ID if the lock rules allow the edit.
    mutating func save(_ filter: Filter, at now: Date) -> DaemonReply {
        var filter = filter
        filter.name = filter.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var configuration = state.configuration
        let existing = configuration.filters.firstIndex(where: { $0.id == filter.id })
        if let i = existing { configuration.filters[i] = filter } else { configuration.filters.append(filter) }
        if let problem = configuration.problems.first { return .failed(problem) }
        if let i = existing {
            let old = state.configuration.filters[i]
            if old == filter { return .done("\(filter.name) is unchanged") }
            if engine.authorize(from: old, to: filter, state: state.lockState(old.id), at: now) == .needsUnlock {
                return .refused(Self.lockedMessage(old))
            }
        }
        if let problem = install(configuration, at: now) { return .failed(problem) }
        return .done("saved filter \(filter.name)")
    }

    /// Deletes a filter if it isn't locked.
    mutating func deleteFilter(_ ref: String, at now: Date) -> DaemonReply {
        let i: Int
        switch findFilter(ref) {
        case let .found(index): i = index
        case let .failed(reply): return reply
        }
        let old = state.configuration.filters[i]
        if engine.authorizeDeletion(of: old, state: state.lockState(old.id), at: now) == .needsUnlock {
            return .refused(old.alwaysLocked ? "\(old.name) stays locked and can't be deleted"
                : "\(old.name) is locked; unlock it before deleting it")
        }
        var configuration = state.configuration
        configuration.filters.remove(at: i)
        if let problem = install(configuration, at: now) { return .failed(problem) }
        return .done("deleted filter \(old.name)")
    }

    static func time(_ date: Date?) -> String {
        guard let date else { return "now" }
        return date.formatted(date: .omitted, time: .shortened)
    }
}
