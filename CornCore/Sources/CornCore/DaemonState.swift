import Foundation

/// Everything the daemon persists: configuration, per-block lock state and the usage ledger.
public struct DaemonState: Codable, Hashable, Sendable {
    public var configuration: Configuration
    /// Lock state per block ID; blocks without an entry are in the default `LockState()`.
    public var locks: [UUID: LockState]
    public var usage: UsageLedger
    /// The daemon's reboot holds (`TrustedClock.holds`), so the agent decides with them too; set only in
    /// snapshots, never saved.
    public var holds: [RebootHold]?

    public init(configuration: Configuration = Configuration(), locks: [UUID: LockState] = [:], usage: UsageLedger = [:]) {
        self.configuration = configuration
        self.locks = locks
        self.usage = usage
    }

    /// Lock state of one block.
    public func lockState(_ id: UUID) -> LockState { locks[id] ?? LockState() }
}
