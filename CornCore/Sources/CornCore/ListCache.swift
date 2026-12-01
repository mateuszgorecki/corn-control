import Foundation

/// What the daemon knows about one list source's downloads.
public struct ListRecord: Codable, Hashable, Sendable {
    public var source: ListSource
    /// Validators of the last good copy, sent back so an unchanged list costs no download.
    public var etag: String?
    public var lastModified: String?
    /// When the last good copy was fetched or confirmed unchanged.
    public var fetchedAt: Date?
    public var attemptedAt: Date?
    /// Why the last attempt failed; `nil` after a success.
    public var error: String?
    /// Entries in the last good copy.
    public var entries: Int

    public init(source: ListSource) {
        self.source = source
        entries = 0
    }
}

/// The result of one download.
public enum ListFetch: Sendable {
    /// 304: the last good copy is current.
    case notModified
    case body(Data, etag: String?, lastModified: String?)
    case failed(String)
}

/// The last good copy of every list source, on disk under one directory: the raw download per source
/// and `index.json` with the records. A failed download, or one that doesn't parse into a plausible list,
/// keeps the last good copy.
public struct ListCache: Sendable {
    /// A good copy older than this is fetched again.
    public static let refreshInterval: TimeInterval = 24 * 3600
    /// After a failed attempt, the next one waits this long.
    public static let retryInterval: TimeInterval = 15 * 60
    /// Bigger downloads are refused.
    public static let maxSize = 64 << 20

    public let directory: URL
    public private(set) var records: [ListSource: ListRecord] = [:]

    public init(directory: URL) {
        self.directory = directory
    }

    var indexURL: URL { directory.appendingPathComponent("index.json") }

    /// Where the raw copy of `source` lives.
    public func copyURL(_ source: ListSource) -> URL {
        let key = DaemonKey.fnv1a(source.format.rawValue + " " + source.url)
        return directory.appendingPathComponent("list-\(key).txt")
    }

    /// Reads `index.json`; a missing or unreadable index means no records.
    public mutating func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let list = try? Self.decoder.decode([ListRecord].self, from: data)
        else { return }
        records = Dictionary(list.map { ($0.source, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// Whether `source` should be fetched now: no good copy yet, or an old one, and no failed attempt in the
    /// last `retryInterval`.
    public func isDue(_ source: ListSource, at now: Date) -> Bool {
        guard let r = records[source] else { return true }
        if r.error != nil, let tried = r.attemptedAt, now.timeIntervalSince(tried) < Self.retryInterval { return false }
        guard let fetched = r.fetchedAt else { return true }
        return now.timeIntervalSince(fetched) >= Self.refreshInterval
    }

    /// The entries of the last good copy, `nil` when there is none.
    public func entries(_ source: ListSource) -> [String]? {
        guard records[source]?.fetchedAt != nil, let data = try? Data(contentsOf: copyURL(source)) else { return nil }
        return ListParser.parse(Self.text(data), format: source.format)
    }

    /// What `apply` did with a download.
    public enum Outcome: Equatable, Sendable {
        /// A new good copy with these entries.
        case updated([String])
        case unchanged
        /// The last good copy stays; the reason is in the record.
        case kept(String)
    }

    /// Records a download of `source` and stores a new good copy. A body is accepted when it parses into at
    /// least one entry and not into fewer than half the entries of the last good copy (a truncated or
    /// wrong download). Throws only when the cache can't be written.
    public mutating func apply(_ fetch: ListFetch, for source: ListSource, at now: Date) throws -> Outcome {
        var r = records[source] ?? ListRecord(source: source)
        r.attemptedAt = now
        let outcome: Outcome
        switch fetch {
        case .notModified:
            if r.fetchedAt == nil {
                r.error = "the server answered “not modified” but there is no copy"
                outcome = .kept(r.error!)
            } else {
                r.fetchedAt = now
                r.error = nil
                outcome = .unchanged
            }
        case let .failed(why):
            r.error = why
            outcome = .kept(why)
        case let .body(data, etag, lastModified):
            let entries = ListParser.parse(Self.text(data), format: source.format)
            if data.count > Self.maxSize {
                r.error = "the download is larger than \(Self.maxSize >> 20) MiB"
                outcome = .kept(r.error!)
            } else if entries.isEmpty {
                r.error = "the download holds no \(source.format.rawValue) entries"
                outcome = .kept(r.error!)
            } else if r.fetchedAt != nil, entries.count * 2 < r.entries {
                r.error = "the download has \(entries.count) entries, under half of the last good copy's \(r.entries)"
                outcome = .kept(r.error!)
            } else {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try AtomicFile.write(data, to: copyURL(source), mode: 0o600)
                r.etag = etag
                r.lastModified = lastModified
                r.fetchedAt = now
                r.error = nil
                r.entries = entries.count
                outcome = .updated(entries)
            }
        }
        records[source] = r
        try saveIndex()
        return outcome
    }

    func saveIndex() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let list = records.values.sorted { ($0.source.url, $0.source.format.rawValue) < ($1.source.url, $1.source.format.rawValue) }
        try AtomicFile.write(try Self.encoder.encode(list), to: indexURL, mode: 0o600)
    }

    /// Lists are UTF-8; anything else is read as Latin-1 so one odd byte doesn't lose the list.
    static func text(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }

    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }
}

/// Short stable keys for file names.
enum DaemonKey {
    static func fnv1a(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in s.utf8 { h = (h ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return String(h, radix: 16)
    }
}
