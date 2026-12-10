import Foundation

/// The daemon's files: `state.json` (configuration, lock state, ledger and uninstall as one unit; after an
/// uninstall, the tombstone), `clock.json`
/// (its trusted clock), `heartbeat.json` (outages and the agent's last report) and `stats.json` (block statistics) in one directory, readable by the owner only. A save replaces the whole file at
/// once, so a failed or interrupted save leaves the previous one on disk.
public struct Store: Sendable {
    /// Root-owned store of the production daemon.
    public static let productionDirectory = URL(fileURLWithPath: "/Library/Application Support/corn-control", isDirectory: true)

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    var stateURL: URL { directory.appendingPathComponent("state.json") }
    var temporaryURL: URL { directory.appendingPathComponent(".state.json.tmp") }
    var clockURL: URL { directory.appendingPathComponent("clock.json") }
    var heartbeatURL: URL { directory.appendingPathComponent("heartbeat.json") }
    var statsURL: URL { directory.appendingPathComponent("stats.json") }

    /// One ledger line on disk (the in-memory ledger is keyed by `AllowancePeriod`).
    struct UsageEntry: Codable {
        var block: UUID
        var reset: AllowanceReset
        var start: Date
        var seconds: TimeInterval
    }

    /// The file's layout; a missing part means an empty one.
    struct StoredState: Codable {
        var configuration: Configuration
        var locks: [String: LockState]
        var usage: [UsageEntry]
        /// An uninstall asked for, or done: then the file is the tombstone.
        var uninstall: UninstallPhase?

        init(configuration: Configuration, locks: [String: LockState], usage: [UsageEntry], uninstall: UninstallPhase?) {
            self.configuration = configuration
            self.locks = locks
            self.usage = usage
            self.uninstall = uninstall
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            configuration = try c.decodeIfPresent(Configuration.self, forKey: .configuration) ?? Configuration()
            locks = try c.decodeIfPresent([String: LockState].self, forKey: .locks) ?? [:]
            usage = try c.decodeIfPresent([UsageEntry].self, forKey: .usage) ?? []
            uninstall = try c.decodeIfPresent(UninstallPhase.self, forKey: .uninstall)
        }
    }

    /// Reads the state; a missing file means an empty store. A file that can't be decoded is an error.
    public func load() throws -> DaemonState {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return DaemonState() }
        let stored = try decoder.decode(StoredState.self, from: Data(contentsOf: stateURL))
        var state = DaemonState(configuration: stored.configuration, uninstall: stored.uninstall)
        for (key, value) in stored.locks {
            guard let id = UUID(uuidString: key) else { throw StoreError.badKey(key) }
            state.locks[id] = value
        }
        for e in stored.usage {
            state.usage[AllowancePeriod(blockID: e.block, reset: e.reset, start: e.start)] = e.seconds
        }
        return state
    }

    /// Writes the state to a temporary file (mode 600), flushes it and renames it over `state.json`.
    /// Creates the directory (mode 700) if needed.
    public func save(_ state: DaemonState) throws {
        let usage = state.usage
            .map { UsageEntry(block: $0.key.blockID, reset: $0.key.reset, start: $0.key.start, seconds: $0.value) }
            .sorted { ($0.start, $0.block.uuidString) < ($1.start, $1.block.uuidString) }
        let stored = StoredState(
            configuration: state.configuration,
            locks: Dictionary(uniqueKeysWithValues: state.locks.map { ($0.key.uuidString, $0.value) }),
            usage: usage,
            uninstall: state.uninstall
        )
        try replace(stateURL, with: encoder.encode(stored))
    }

    /// Reads the trusted clock; `nil` if there is none or it can't be decoded (the daemon starts a new one).
    public func loadClock() -> TrustedClock? {
        guard let data = try? Data(contentsOf: clockURL) else { return nil }
        return try? decoder.decode(TrustedClock.self, from: data)
    }

    /// Writes the trusted clock the way `save` writes the state.
    public func saveClock(_ clock: TrustedClock) throws {
        try replace(clockURL, with: encoder.encode(clock))
    }

    /// Reads the heartbeat; `nil` if there is none or it can't be decoded.
    public func loadHeartbeat() -> Heartbeat? {
        guard let data = try? Data(contentsOf: heartbeatURL) else { return nil }
        return try? decoder.decode(Heartbeat.self, from: data)
    }

    /// Writes the heartbeat the way `save` writes the state.
    public func saveHeartbeat(_ beat: Heartbeat) throws {
        try replace(heartbeatURL, with: encoder.encode(beat))
    }

    /// Reads the statistics; empty if there are none. A file that can't be decoded is an error (the daemon
    /// logs it and starts empty).
    public func loadStats() throws -> BlockStats {
        guard FileManager.default.fileExists(atPath: statsURL.path) else { return BlockStats() }
        return try decoder.decode(BlockStats.self, from: Data(contentsOf: statsURL))
    }

    /// Writes the statistics the way `save` writes the state.
    public func saveStats(_ stats: BlockStats) throws {
        try replace(statsURL, with: encoder.encode(stats))
    }

    /// Removes the statistics; nothing to do when there are none.
    public func removeStats() throws {
        guard FileManager.default.fileExists(atPath: statsURL.path) else { return }
        try FileManager.default.removeItem(at: statsURL)
    }

    /// Writes `data` to a temporary file (mode 600), flushes it and renames it over `url`.
    /// Creates the directory (mode 700) if needed.
    func replace(_ url: URL, with data: Data) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = directory.appendingPathComponent(".\(url.lastPathComponent).tmp")
        try? fm.removeItem(at: tmp)
        guard fm.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StoreError.write(tmp.path, errno)
        }
        do {
            let handle = try FileHandle(forWritingTo: tmp)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        guard rename(tmp.path, url.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: tmp)
            throw StoreError.write(url.path, code)
        }
    }

    public enum StoreError: Error, CustomStringConvertible {
        case badKey(String)
        case write(String, Int32)
        public var description: String {
            switch self {
            case let .badKey(k): "state.json: \(k) is not a block ID"
            case let .write(path, code): "can't write \(path): \(String(cString: strerror(code)))"
            }
        }
    }

    private var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }

    private var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }
}
