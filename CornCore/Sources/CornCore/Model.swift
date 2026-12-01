import Foundation

/// Minutes in a week. Schedule positions are minutes of the week, `0` = Monday 00:00.
public let minutesPerWeek = 7 * 24 * 60
public let minutesPerDay = 24 * 60

/// A user-defined block: sites, exceptions and apps, active continuously or on a weekly schedule.
public struct Block: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var mode: BlockMode
    public var web: [WebRule]
    public var exceptions: [WebRule]
    public var apps: [AppRule]
    /// Used when `mode == .scheduled`.
    public var segments: [Segment]
    /// Used when `mode == .continuous`.
    public var continuousBreak: Break
    public var lock: Lock
    public var lockWindow: LockWindow?

    public init(
        id: UUID = UUID(),
        name: String,
        enabled: Bool = true,
        mode: BlockMode = .continuous,
        web: [WebRule] = [],
        exceptions: [WebRule] = [],
        apps: [AppRule] = [],
        segments: [Segment] = [],
        continuousBreak: Break = .none,
        lock: Lock = .none,
        lockWindow: LockWindow? = nil
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.mode = mode
        self.web = web
        self.exceptions = exceptions
        self.apps = apps
        self.segments = segments
        self.continuousBreak = continuousBreak
        self.lock = lock
        self.lockWindow = lockWindow
    }
}

public enum BlockMode: String, Codable, Hashable, Sendable {
    case continuous
    case scheduled
}

/// A weekly time range. `start` and `end` are minutes of the week in `0...minutesPerWeek`.
/// `end <= start` means the segment wraps past Sunday midnight.
public struct Segment: Codable, Hashable, Sendable {
    public var start: Int
    public var end: Int
    public var breakRule: Break

    public init(start: Int, end: Int, breakRule: Break = .none) {
        self.start = start
        self.end = end
        self.breakRule = breakRule
    }

    /// Convenience: `day` 0 = Monday … 6 = Sunday, times in minutes of the day. `endMinute` may be 1440.
    public init(day: Int, startMinute: Int, endMinute: Int, breakRule: Break = .none) {
        self.init(
            start: day * minutesPerDay + startMinute,
            end: (day * minutesPerDay + endMinute) % minutesPerWeek,
            breakRule: breakRule
        )
    }

    public var wraps: Bool { end <= start }

    /// Whether `start` and `end` are minutes of the week; minute maps skip segments that aren't.
    public var isInWeek: Bool { (0..<minutesPerWeek).contains(start) && (0..<minutesPerWeek).contains(end) }

    public var duration: Int { wraps ? minutesPerWeek - start + end : end - start }

    public func contains(minuteOfWeek m: Int) -> Bool {
        wraps ? (m >= start || m < end) : (m >= start && m < end)
    }
}

/// A controlled exception while a block is active.
public enum Break: Codable, Hashable, Sendable {
    case none
    /// `minutes` of use per `reset` period; while some is left, the block counts time instead of blocking.
    case allowance(minutes: Int, reset: AllowanceReset)
}

public enum AllowanceReset: String, Codable, Hashable, Sendable {
    case segment
    case day
    case week
}

/// How hard it is to loosen a block.
public enum Lock: Codable, Hashable, Sendable {
    case none
    /// Type out a random text of `length` characters or words.
    case randomText(length: Int, kind: TextKind, hidden: Bool, clearOnError: Bool)
    /// Wait `minutes` after asking to unlock.
    case delay(minutes: Int)
}

public enum TextKind: String, Codable, Hashable, Sendable {
    case characters
    case words
}

/// Restricts when a block can be unlocked. Minutes of the day, `end` may be 1440.
public struct LockWindow: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        /// Unlocking is impossible inside the window.
        case lockedDuring
        /// Unlocking is only possible inside the window.
        case unlockableOnlyDuring
    }

    public var kind: Kind
    public var startMinute: Int
    public var endMinute: Int
    /// 0 = Monday … 6 = Sunday.
    public var days: Set<Int>

    public init(kind: Kind, startMinute: Int, endMinute: Int, days: Set<Int> = Set(0..<7)) {
        self.kind = kind
        self.startMinute = startMinute
        self.endMinute = endMinute
        self.days = days
    }
}

/// A web pattern, see `WebRule.matches(_:)`.
public struct WebRule: Codable, Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public var pattern: String

    public init(_ pattern: String) { self.pattern = pattern }
    public init(stringLiteral value: String) { self.init(value) }

    public init(from decoder: Decoder) throws {
        pattern = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(pattern)
    }

    public var description: String { pattern }
}

/// An application rule.
public enum AppRule: Codable, Hashable, Sendable {
    /// Matches the bundle ID wherever the app lives, or the exact path.
    case bundle(id: String, path: String)
    /// Matches every executable inside the folder.
    case folder(path: String)
    /// Matches one executable path.
    case binary(path: String)
}

/// The whole user configuration.
public struct Configuration: Codable, Hashable, Sendable {
    public var version: Int
    public var blocks: [Block]
    public var filters: [Filter]
    /// Bundle IDs the user marked as not a browser, on top of `BrowserClassifier.nonBrowsers`.
    public var notBrowsers: [String]

    public init(version: Int = 1, blocks: [Block] = [], filters: [Filter] = [], notBrowsers: [String] = []) {
        self.version = version
        self.blocks = blocks
        self.filters = filters
        self.notBrowsers = notBrowsers
    }

    enum CodingKeys: String, CodingKey { case version, blocks, filters, notBrowsers }

    /// A configuration written before filters or the not-a-browser list existed has none.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        blocks = try c.decode([Block].self, forKey: .blocks)
        filters = try c.decodeIfPresent([Filter].self, forKey: .filters) ?? []
        notBrowsers = try c.decodeIfPresent([String].self, forKey: .notBrowsers) ?? []
    }

    /// An empty not-a-browser list is left out, so a configuration without one is written as before.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(blocks, forKey: .blocks)
        try c.encode(filters, forKey: .filters)
        if !notBrowsers.isEmpty { try c.encode(notBrowsers, forKey: .notBrowsers) }
    }

    /// The not-a-browser list, lowercased for matching.
    var notBrowserIDs: Set<String> { Set(notBrowsers.map { $0.lowercased() }) }
}
