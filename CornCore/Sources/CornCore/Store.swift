import Foundation

/// The daemon's files: `configuration.json`, `locks.json` and `usage.json` in one directory,
/// each written atomically, readable by the owner only.
public struct Store: Sendable {
    /// Root-owned store of the production daemon.
    public static let productionDirectory = URL(fileURLWithPath: "/Library/Application Support/corn-control", isDirectory: true)

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    var configurationURL: URL { directory.appendingPathComponent("configuration.json") }
    var locksURL: URL { directory.appendingPathComponent("locks.json") }
    var usageURL: URL { directory.appendingPathComponent("usage.json") }

    /// One ledger line on disk (the in-memory ledger is keyed by `AllowancePeriod`).
    struct UsageEntry: Codable {
        var block: UUID
        var reset: AllowanceReset
        var start: Date
        var seconds: TimeInterval
    }

    /// Reads the state; missing files mean an empty store. A file that can't be decoded is an error.
    public func load() throws -> DaemonState {
        var state = DaemonState()
        if let data = try read(configurationURL) {
            state.configuration = try decoder.decode(Configuration.self, from: data)
        }
        if let data = try read(locksURL) {
            let raw = try decoder.decode([String: LockState].self, from: data)
            for (key, value) in raw {
                guard let id = UUID(uuidString: key) else { throw StoreError.badKey(key) }
                state.locks[id] = value
            }
        }
        if let data = try read(usageURL) {
            for e in try decoder.decode([UsageEntry].self, from: data) {
                state.usage[AllowancePeriod(blockID: e.block, reset: e.reset, start: e.start)] = e.seconds
            }
        }
        return state
    }

    /// Writes all three files, creating the directory (mode 700) if needed.
    public func save(_ state: DaemonState) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try write(encoder.encode(state.configuration), to: configurationURL)
        let locks = Dictionary(uniqueKeysWithValues: state.locks.map { ($0.key.uuidString, $0.value) })
        try write(encoder.encode(locks), to: locksURL)
        let usage = state.usage
            .map { UsageEntry(block: $0.key.blockID, reset: $0.key.reset, start: $0.key.start, seconds: $0.value) }
            .sorted { ($0.start, $0.block.uuidString) < ($1.start, $1.block.uuidString) }
        try write(encoder.encode(usage), to: usageURL)
    }

    public enum StoreError: Error, CustomStringConvertible {
        case badKey(String)
        public var description: String {
            switch self { case let .badKey(k): "locks.json: \(k) is not a block ID" }
        }
    }

    private func read(_ url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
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
