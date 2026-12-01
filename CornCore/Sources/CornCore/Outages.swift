import Foundation

/// A span when the daemon was not running, found from its heartbeat at the next start.
public struct DaemonOutage: Codable, Hashable, Sendable {
    /// The daemon's last heartbeat before it stopped.
    public var from: Date
    /// When it started again.
    public var to: Date

    public init(from: Date, to: Date) {
        self.from = from
        self.to = to
    }

    /// One line for `cornctl status` and the app, e.g. `the daemon was not running from 1 Dec 2026 at 09:30 to 09:45`.
    public var summary: String {
        let sameDay = Calendar.current.isDate(from, inSameDayAs: to)
        return "the daemon was not running from \(from.formatted(date: .abbreviated, time: .shortened)) to "
            + to.formatted(date: sameDay ? .omitted : .abbreviated, time: .shortened)
    }
}

/// What the daemon writes to `heartbeat.json` every `interval` seconds and reads once at start: when it
/// last ran, when the agent last reported, the browsers the agent last reported and the outages so far.
public struct Heartbeat: Codable, Hashable, Sendable {
    /// How often the daemon writes it.
    public static let interval: TimeInterval = 10
    /// A gap longer than this between the last heartbeat and a start is an outage (a KeepAlive restart is
    /// quicker; a heartbeat may be up to `interval` old when the daemon stops).
    public static let outageThreshold: TimeInterval = 30
    /// How many outages are kept.
    public static let kept = 10

    /// Trusted time of the write.
    public var at: Date
    /// When the agent's last usage report arrived; `nil` while none ever did.
    public var agentHeardAt: Date?
    /// Bundle IDs of the browsers the agent last reported.
    public var browsers: [String]
    /// The latest outages, oldest first, at most `kept`.
    public var outages: [DaemonOutage]

    public init(at: Date, agentHeardAt: Date? = nil, browsers: [String] = [], outages: [DaemonOutage] = []) {
        self.at = at
        self.agentHeardAt = agentHeardAt
        self.browsers = browsers
        self.outages = outages
    }

    enum CodingKeys: String, CodingKey { case at, agentHeardAt, browsers, outages }

    /// Missing parts mean empty ones.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.decode(Date.self, forKey: .at)
        agentHeardAt = try c.decodeIfPresent(Date.self, forKey: .agentHeardAt)
        browsers = try c.decodeIfPresent([String].self, forKey: .browsers) ?? []
        outages = try c.decodeIfPresent([DaemonOutage].self, forKey: .outages) ?? []
    }

    /// The heartbeat of a daemon starting at `now` after `saved`: the gap since `saved.at` is added as an
    /// outage when it is longer than `outageThreshold`. A saved heartbeat from the future (a clock that went
    /// back) adds none.
    public static func started(at now: Date, saved: Heartbeat?) -> Heartbeat {
        guard var beat = saved else { return Heartbeat(at: now) }
        if now.timeIntervalSince(beat.at) > outageThreshold {
            beat.outages.append(DaemonOutage(from: beat.at, to: now))
            beat.outages = Array(beat.outages.suffix(kept))
        }
        beat.at = now
        return beat
    }
}
