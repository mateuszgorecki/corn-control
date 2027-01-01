import Foundation

/// A request from a client (`cornctl`, the app) to `corn-controld`. Blocks are named by name or UUID.
public enum DaemonRequest: Codable, Hashable, Sendable {
    case status
    /// Configuration, lock state and ledger, for `list` and `policy`.
    case snapshot
    case addSite(block: String, rule: String)
    case removeSite(block: String, rule: String)
    case setEnabled(block: String, enabled: Bool)
    /// Starts an unlock, or answers a random-text challenge when `text` is given.
    case unlock(block: String, text: String?)
    /// Locks a block again: ends its unlock or cancels a pending one (always allowed, it tightens).
    case lock(block: String)
    /// Replaces the whole configuration; every changed or removed block goes through the lock rules.
    case importConfiguration(Configuration)
    /// Asks what `importConfiguration` would answer now, and changes nothing. A daemon from before this request
    /// answers `failed`.
    case checkImport(Configuration)
    /// Creates a block, or replaces the block with the same ID through the lock rules.
    case saveBlock(Block)
    /// Deletes a block; deleting a locked block needs an unlock.
    case deleteBlock(String)
    /// The agent's usage since its last report (also its heartbeat); answered with a snapshot.
    case reportUsage(UsageReport)
    /// Creates a filter, or replaces the filter with the same ID through the lock rules.
    case saveFilter(Filter)
    /// Deletes a filter; deleting a locked filter needs an unlock.
    case deleteFilter(String)
    /// Switches a filter on (always allowed) or off (needs an unlock if it is locked).
    case setFilterEnabled(filter: String, enabled: Bool)
    case unlockFilter(filter: String, text: String?)
    /// Locks a filter again, like `lock` for a block.
    case lockFilter(filter: String)
    /// Fetches the lists of every filter that is on now, instead of at their next refresh.
    case refreshFilters
    /// Takes over from `corn-control-macos.sh` (`ScriptMigration`); `status` follows its progress.
    case migrateFromScript
    /// Starts uninstalling (`UninstallPhase`); refused while a block is active, or a filter is on, under a closed lock.
    case requestUninstall
    /// Stops an uninstall that waits, or sets the daemon up again after one that is done.
    case cancelUninstall
    /// Marks an app (bundle ID) as not a browser; refused while any block is locked, since it loosens them all.
    case addNotBrowser(String)
    /// Takes an app off the not-a-browser list (always allowed: it tightens every block).
    case removeNotBrowser(String)
    /// The statistics of the last `days` days (1 is today alone); a daemon that keeps none answers `failed`.
    case stats(days: Int)
    /// Asks the daemon to read its executable now, as an update's file event would (the app sends it when the
    /// daemon is older than itself). It exits only through its usual update check; a daemon from before this
    /// request answers `failed`.
    case checkForUpdate
}

/// The daemon's answer.
public enum DaemonReply: Codable, Hashable, Sendable {
    case done(String)
    /// A lock forbids the change.
    case refused(String)
    /// The request itself is wrong (unknown block, bad rule…).
    case failed(String)
    /// Text the user has to type back with `unlock --text`.
    case challenge(block: String, text: String)
    case status(StatusReport)
    case snapshot(DaemonState)
    case stats(StatsReport)
}

/// Which blocks are in force now and how locked each one is.
public struct StatusReport: Codable, Hashable, Sendable {
    public var at: Date
    public var blocks: [BlockStatus]
    /// The agent sent no usage report for `Metering.silenceLimit`, so every allowance counts as used up.
    public var usageReportsMissing: Bool
    public var filters: [FilterStatus]
    /// What the daemon's resolver is doing; `nil` from a daemon that doesn't say.
    public var resolver: ResolverStatus?
    /// Set while the daemon ignores the system clock (`at` is then the time it trusts instead).
    public var clock: ClockTamper?
    /// Since when the agent has been silent, while `usageReportsMissing`.
    public var agentSilentSince: Date?
    /// The daemon closes browsers: the agent is silent and a blocking block has paths or exceptions.
    public var browsersClosed: Bool
    /// The latest spans when the daemon was not running, oldest first.
    public var outages: [DaemonOutage]
    /// Whether an uninstall is possible, waiting or done; `nil` from a daemon that doesn't say.
    public var uninstall: UninstallStatus?
    /// What is at `/usr/local/bin/cornctl`, as the daemon (which can read its link record) sees it; `nil` from a
    /// daemon that keeps no link (dev mode, outside an app bundle) or doesn't say.
    public var commandLink: CommandLink.State?
    /// The daemon's version; `nil` from a daemon that doesn't say.
    public var daemonVersion: ComponentVersion?
    /// The version the agent sent with its last usage report; `nil` while none did.
    public var agentVersion: ComponentVersion?
    /// Whether an agent reported to this daemon since it started (with a version or without one, as an agent
    /// from before versions does); `nil` from a daemon that doesn't say.
    public var agentReported: Bool?
    /// Why the daemon stays though a new executable is on disk; `nil` when it isn't waiting for that.
    public var updateWait: String?
    /// The browsers the agent last said it sees (the Linux agent); `nil` from a daemon or agent that doesn't say.
    public var agentBrowsers: [AgentBrowser]?
    /// Whether the user is there, as the agent last said (`UsageReport.presence`); `nil` when it didn't.
    public var agentPresence: String?

    public init(at: Date, blocks: [BlockStatus], usageReportsMissing: Bool = false, filters: [FilterStatus] = [],
                resolver: ResolverStatus? = nil, clock: ClockTamper? = nil, agentSilentSince: Date? = nil,
                browsersClosed: Bool = false, outages: [DaemonOutage] = [], uninstall: UninstallStatus? = nil,
                commandLink: CommandLink.State? = nil, daemonVersion: ComponentVersion? = nil,
                agentVersion: ComponentVersion? = nil, agentReported: Bool? = nil, updateWait: String? = nil) {
        self.at = at
        self.blocks = blocks
        self.usageReportsMissing = usageReportsMissing
        self.filters = filters
        self.resolver = resolver
        self.clock = clock
        self.agentSilentSince = agentSilentSince
        self.browsersClosed = browsersClosed
        self.outages = outages
        self.uninstall = uninstall
        self.commandLink = commandLink
        self.daemonVersion = daemonVersion
        self.agentVersion = agentVersion
        self.agentReported = agentReported
        self.updateWait = updateWait
    }

    enum CodingKeys: String, CodingKey {
        case at, blocks, usageReportsMissing, filters, resolver, clock, agentSilentSince, browsersClosed, outages, uninstall,
             commandLink, daemonVersion, agentVersion, agentReported, updateWait, agentBrowsers, agentPresence
    }

    /// A daemon that doesn't report the agent's silence or outages sends none.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.decode(Date.self, forKey: .at)
        blocks = try c.decode([BlockStatus].self, forKey: .blocks)
        usageReportsMissing = try c.decode(Bool.self, forKey: .usageReportsMissing)
        filters = try c.decode([FilterStatus].self, forKey: .filters)
        resolver = try c.decodeIfPresent(ResolverStatus.self, forKey: .resolver)
        clock = try c.decodeIfPresent(ClockTamper.self, forKey: .clock)
        agentSilentSince = try c.decodeIfPresent(Date.self, forKey: .agentSilentSince)
        browsersClosed = try c.decodeIfPresent(Bool.self, forKey: .browsersClosed) ?? false
        outages = try c.decodeIfPresent([DaemonOutage].self, forKey: .outages) ?? []
        uninstall = try c.decodeIfPresent(UninstallStatus.self, forKey: .uninstall)
        commandLink = try c.decodeIfPresent(CommandLink.State.self, forKey: .commandLink)
        daemonVersion = try c.decodeIfPresent(ComponentVersion.self, forKey: .daemonVersion)
        agentVersion = try c.decodeIfPresent(ComponentVersion.self, forKey: .agentVersion)
        agentReported = try c.decodeIfPresent(Bool.self, forKey: .agentReported)
        agentBrowsers = try c.decodeIfPresent([AgentBrowser].self, forKey: .agentBrowsers)
        agentPresence = try c.decodeIfPresent(String.self, forKey: .agentPresence)
        updateWait = try c.decodeIfPresent(String.self, forKey: .updateWait)
    }

    /// The lines about the agent's silence and the daemon's outages, for `cornctl status` and the app.
    public var silenceLines: [String] {
        var lines: [String] = []
        if let since = agentSilentSince {
            var line = "the agent has been silent since \(since.formatted(date: .abbreviated, time: .shortened))"
            if browsersClosed { line += ": browsers are closed while a block with paths or exceptions is active" }
            lines.append(line)
        }
        lines += outages.map(\.summary)
        return lines
    }

    /// The agent's lines from a daemon that reports the browsers it sees (Linux): whether it runs, and each browser
    /// with how its tabs are read; none from a daemon that doesn't say.
    public var agentLines: [String] {
        guard let agentBrowsers else { return [] }
        if agentReported == false { return ["agent: not running (no report since the daemon started)"] }
        guard agentSilentSince == nil else { return [] }
        let head = "agent: running, \(agentBrowsers.count) browser\(agentBrowsers.count == 1 ? "" : "s")"
        return [head + (agentBrowsers.isEmpty ? "" : ":")] + agentBrowsers.map(\.line) + (agentPresence.map { ["  user: \($0)"] } ?? [])
    }

    /// The least allowance left among the active blocks counting one, `nil` when none counts.
    public var leastAllowanceLeft: TimeInterval? {
        blocks.compactMap { if case let .metering(remaining) = $0.activity { remaining } else { nil } }.min()
    }
}

public struct BlockStatus: Codable, Hashable, Sendable {
    public enum Activity: Codable, Hashable, Sendable {
        case disabled
        /// Enabled, but outside its schedule.
        case inactive
        case blocking
        case metering(remaining: TimeInterval)
        /// Blocking because its allowance is used up until the period ends (or the agent went silent).
        case allowanceUsedUp
    }

    public enum LockStatus: Codable, Hashable, Sendable {
        /// No lock and no lock window.
        case none
        case locked
        /// Loosening is allowed. `untilLockedAgain` is true for an unlock with no end, which lasts until the
        /// block is locked again (`until` is then `nil`, so an older app shows it without a time); otherwise
        /// `until` is the end of an older daemon's unlock window, or `nil` when a lock window alone allows
        /// loosening right now.
        case unlocked(until: Date?, untilLockedAgain: Bool? = nil)
        /// A delay unlock is counting down.
        case waiting(until: Date)
        /// A random-text challenge is waiting for an answer.
        case challenge
        /// Can never be unlocked (the Protection filter).
        case permanent
    }

    public var id: UUID
    public var name: String
    public var activity: Activity
    public var lock: LockStatus
    /// When the activity next changes and what follows; `nil` from a daemon that doesn't say (unknown, not
    /// endless).
    public var next: UpcomingChange?

    public init(id: UUID, name: String, activity: Activity, lock: LockStatus, next: UpcomingChange? = nil) {
        self.id = id
        self.name = name
        self.activity = activity
        self.lock = lock
        self.next = next
    }

    public var isActive: Bool {
        switch activity {
        case .blocking, .metering, .allowanceUsedUp: true
        case .disabled, .inactive: false
        }
    }
}

/// One filter's switch and lock.
public struct FilterStatus: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var lock: BlockStatus.LockStatus

    public init(id: UUID, name: String, enabled: Bool, lock: BlockStatus.LockStatus) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.lock = lock
    }
}

/// JSON encoding of requests and replies on the XPC wire.
public enum DaemonWire {
    public static func encode<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder().encode(value) }
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try JSONDecoder().decode(type, from: data) }
}

/// The daemon's resolver: whether it runs, and the loosening filter changes waiting out their cooldown.
public struct ResolverStatus: Codable, Hashable, Sendable {
    public enum State: Codable, Hashable, Sendable {
        /// Dev mode: the files are generated, nothing runs.
        case filesOnly
        /// dnscrypt-proxy is loaded but doesn't answer yet; pf and the DNS settings wait for it.
        case starting
        /// dnscrypt-proxy answers, pf and the DNS settings are in place.
        case running
        /// No filter that is on carries resolver settings, so no resolver runs.
        case noProtection
        /// The resolver of `corn-control-macos.sh` is installed (the evidence); the daemon leaves it alone.
        case scriptInstall(String)
        case failed(String)
        /// `cornctl migrate` is taking over from `corn-control-macos.sh` (the step it is at).
        case migrating(String)
        /// The last migration failed while the script is still installed (why; it says which resolver serves DNS:
        /// the script's after a refusal or rollback, the daemon's after a failure past the handover).
        case migrationFailed(String)
    }

    /// A filter change that loosens it and applies at `at`.
    public struct Waiting: Codable, Hashable, Sendable {
        public var filter: String
        public var at: Date

        public init(filter: String, at: Date) {
            self.filter = filter
            self.at = at
        }
    }

    public var state: State
    public var waiting: [Waiting]
    /// The downloads of the list sources of every filter; a source never tried yet has none.
    public var lists: [ListStatus]
    /// What the browser policies are at (`PolicyGuard.State.summary`); `nil` from a daemon that doesn't say (macOS).
    public var policies: String?

    public init(state: State, waiting: [Waiting] = [], lists: [ListStatus] = [], policies: String? = nil) {
        self.state = state
        self.waiting = waiting
        self.lists = lists
        self.policies = policies
    }

    enum CodingKeys: String, CodingKey { case state, waiting, lists, policies }

    /// A daemon that doesn't report lists sends none.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decode(State.self, forKey: .state)
        waiting = try c.decode([Waiting].self, forKey: .waiting)
        lists = try c.decodeIfPresent([ListStatus].self, forKey: .lists) ?? []
        policies = try c.decodeIfPresent(String.self, forKey: .policies)
    }

    /// The download state of `source`, `nil` when it was never tried.
    public func list(_ source: ListSource) -> ListStatus? { lists.first { $0.source == source } }

    /// One line for `cornctl status`.
    public var summary: String {
        switch state {
        case .filesOnly: "files only (dev mode)"
        case .starting: "starting"
        case .running: "running"
        case .noProtection: "off (no filter with resolver settings is on)"
        #if os(Linux)
        case let .scriptInstall(why): "not started: corn-control-arch.sh's resolver is installed (\(why))"
        #else
        case let .scriptInstall(why): "not started: corn-control-macos.sh's resolver is installed (\(why))"
        #endif
        case let .failed(why): "failed: \(why)"
        case let .migrating(step): "migrating from corn-control-macos.sh: \(step)"
        case let .migrationFailed(why): "migration from corn-control-macos.sh failed: \(why)"
        }
    }
}

/// One list source's downloads, as the daemon's list cache records them.
public struct ListStatus: Codable, Hashable, Sendable {
    public var source: ListSource
    /// When the last good copy was fetched or confirmed unchanged; `nil` while there is none.
    public var fetchedAt: Date?
    public var attemptedAt: Date?
    /// Entries in the last good copy.
    public var entries: Int
    /// Why the last attempt failed; `nil` after a success.
    public var error: String?

    public init(source: ListSource, fetchedAt: Date? = nil, attemptedAt: Date? = nil, entries: Int = 0, error: String? = nil) {
        self.source = source
        self.fetchedAt = fetchedAt
        self.attemptedAt = attemptedAt
        self.entries = entries
        self.error = error
    }

    public init(_ record: ListRecord) {
        self.init(source: record.source, fetchedAt: record.fetchedAt, attemptedAt: record.attemptedAt,
                  entries: record.entries, error: record.error)
    }

    /// One line for `cornctl filters` and the app, e.g. `12,345 entries · refreshed 1 Dec 2026 at 09:30`.
    public var summary: String {
        var parts: [String] = []
        if let fetchedAt {
            parts.append("\(entries.formatted()) entr\(entries == 1 ? "y" : "ies")")
            parts.append("refreshed \(fetchedAt.formatted(date: .abbreviated, time: .shortened))")
        } else {
            parts.append("no copy yet")
        }
        if let error { parts.append("last attempt failed: \(error)") }
        return parts.joined(separator: " · ")
    }
}
