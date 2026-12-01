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
    /// Replaces the whole configuration; every changed or removed block goes through the lock rules.
    case importConfiguration(Configuration)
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
    /// Fetches the lists of every filter that is on now, instead of at their next refresh.
    case refreshFilters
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
}

/// Which blocks are in force now and how locked each one is.
public struct StatusReport: Codable, Hashable, Sendable {
    public var at: Date
    public var blocks: [BlockStatus]
    /// The agent sent no usage report for `Metering.silenceLimit`, so every allowance counts as used up.
    public var usageReportsMissing: Bool
    public var filters: [FilterStatus]

    public init(at: Date, blocks: [BlockStatus], usageReportsMissing: Bool = false, filters: [FilterStatus] = []) {
        self.at = at
        self.blocks = blocks
        self.usageReportsMissing = usageReportsMissing
        self.filters = filters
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
        /// Loosening is allowed; `until` is `nil` when a lock window alone allows it right now.
        case unlocked(until: Date?)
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

    public init(id: UUID, name: String, activity: Activity, lock: LockStatus) {
        self.id = id
        self.name = name
        self.activity = activity
        self.lock = lock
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
