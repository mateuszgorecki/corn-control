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
    /// How long a start may follow an exit for an update before the gap counts as an outage after all (launchd
    /// restarts a KeepAlive job at once; a fresh binary's first launch may take a signature check).
    public static let updateRestartGrace: TimeInterval = 120

    /// Trusted time of the write.
    public var at: Date
    /// When the agent's last usage report arrived; `nil` while none ever did.
    public var agentHeardAt: Date?
    /// Bundle IDs of the browsers the agent last reported.
    public var browsers: [String]
    /// The latest outages, oldest first, at most `kept`.
    public var outages: [DaemonOutage]
    /// Set when the daemon exited so launchd starts the new binary of an update; cleared by the next start.
    public var updateExit: Date?
    /// Up to when the daemon that exited for an update had accounted for the agent's use, so the new daemon
    /// credits use the agent counted before the restart. Kept by `started` only for a start within
    /// `updateRestartGrace` of an update exit.
    public var meteredUntil: Date?

    public init(at: Date, agentHeardAt: Date? = nil, browsers: [String] = [], outages: [DaemonOutage] = [],
                updateExit: Date? = nil, meteredUntil: Date? = nil) {
        self.at = at
        self.agentHeardAt = agentHeardAt
        self.browsers = browsers
        self.outages = outages
        self.updateExit = updateExit
        self.meteredUntil = meteredUntil
    }

    enum CodingKeys: String, CodingKey { case at, agentHeardAt, browsers, outages, updateExit, meteredUntil }

    /// Missing parts mean empty ones.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.decode(Date.self, forKey: .at)
        agentHeardAt = try c.decodeIfPresent(Date.self, forKey: .agentHeardAt)
        browsers = try c.decodeIfPresent([String].self, forKey: .browsers) ?? []
        outages = try c.decodeIfPresent([DaemonOutage].self, forKey: .outages) ?? []
        updateExit = try c.decodeIfPresent(Date.self, forKey: .updateExit)
        meteredUntil = try c.decodeIfPresent(Date.self, forKey: .meteredUntil)
    }

    /// The heartbeat of a daemon starting at `now` after `saved`: the gap since `saved.at` is added as an
    /// outage when it is longer than `outageThreshold`, or `updateRestartGrace` after an exit for an update
    /// (`updateExit`). A saved heartbeat from the future (a clock that went back) adds none. The metering
    /// watermark (`meteredUntil`) is handed on only from an update exit within the grace, never from the future.
    public static func started(at now: Date, saved: Heartbeat?) -> Heartbeat {
        guard var beat = saved else { return Heartbeat(at: now) }
        let allowed = beat.updateExit == nil ? outageThreshold : updateRestartGrace
        let gap = now.timeIntervalSince(beat.at)
        if gap > allowed {
            beat.outages.append(DaemonOutage(from: beat.at, to: now))
            beat.outages = Array(beat.outages.suffix(kept))
        }
        let handover = beat.updateExit != nil && gap <= allowed
        beat.meteredUntil = handover ? beat.meteredUntil.flatMap { $0 <= now ? $0 : nil } : nil
        beat.at = now
        beat.updateExit = nil
        return beat
    }
}
