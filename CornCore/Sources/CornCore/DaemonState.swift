import Foundation

/// Everything the daemon persists: configuration, per-block lock state, the usage ledger and the uninstall.
public struct DaemonState: Codable, Hashable, Sendable {
    public var configuration: Configuration
    /// Lock state per block ID; blocks without an entry are in the default `LockState()`.
    public var locks: [UUID: LockState]
    public var usage: UsageLedger
    /// An uninstall asked for or done (the tombstone); `nil` while none is.
    public var uninstall: UninstallPhase?

    public init(configuration: Configuration = Configuration(), locks: [UUID: LockState] = [:], usage: UsageLedger = [:],
                uninstall: UninstallPhase? = nil) {
        self.configuration = configuration
        self.locks = locks
        self.usage = usage
        self.uninstall = uninstall
    }

    enum CodingKeys: String, CodingKey { case configuration, locks, usage, uninstall }

    /// A state from a client that doesn't know about uninstalling has none.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configuration = try c.decode(Configuration.self, forKey: .configuration)
        locks = try c.decode([UUID: LockState].self, forKey: .locks)
        usage = try c.decode(UsageLedger.self, forKey: .usage)
        uninstall = try c.decodeIfPresent(UninstallPhase.self, forKey: .uninstall)
    }

    /// Lock state of one block.
    public func lockState(_ id: UUID) -> LockState { locks[id] ?? LockState() }

    /// The daemon was uninstalled: it sets nothing up from this state.
    public var isTombstone: Bool {
        if case .done = uninstall { true } else { false }
    }
}
