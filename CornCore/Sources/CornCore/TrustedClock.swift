import Foundation

/// The daemon's time: the wall clock checked against a monotonic clock that keeps running through sleep.
///
/// Trusted time advances with the monotonic clock. It follows the wall clock only by a slew of at most
/// `slewRate` of the elapsed time, and only while the two agree within `tamperThreshold`: a clock set
/// further away doesn't change its pace at all. Across a reboot (the monotonic clock restarts) the wall
/// clock is taken to have kept the offset it had at the last save, and trusted time never goes below the
/// saved trusted time. A change made while the machine is off can't be told from downtime: waits count
/// `observed` time instead, which leaves downtime out, and each reboot leaves a `RebootHold` that keeps
/// what was in force at shutdown until network time confirms the downtime (`confirm`).
public struct TrustedClock: Codable, Hashable, Sendable {
    /// One reading of the system clocks.
    public struct Reading: Hashable, Sendable {
        /// The wall clock (`Date()`).
        public var wall: Date
        /// Seconds of a clock that keeps running through sleep and restarts at boot.
        public var monotonic: TimeInterval
        /// The boot the monotonic clock belongs to; `nil` if unknown (then only a monotonic clock that went
        /// back tells a reboot).
        public var boot: String?

        public init(wall: Date, monotonic: TimeInterval, boot: String?) {
            self.wall = wall
            self.monotonic = monotonic
            self.boot = boot
        }
    }

    /// How far the wall clock may be from trusted time before it counts as tampering. NTP corrections are
    /// sub-second to a few seconds and sleep is measured by the monotonic clock, so a minute is far above
    /// honest noise yet shows any deliberate change of the clock.
    public static let tamperThreshold: TimeInterval = 60
    /// The largest share of elapsed time trusted time may move towards the wall clock (200 ppm, about
    /// 17 s a day): above the drift of a crystal against NTP, too slow to matter as a way out.
    public static let slewRate = 0.0002

    /// Trusted time at the last reading.
    public private(set) var trusted: Date
    /// The wall clock at the last reading.
    public private(set) var wall: Date
    /// The monotonic clock at the last reading.
    public private(set) var monotonic: TimeInterval
    /// Observed time: seconds of monotonic time the daemon has seen pass, summed over boots. Time the
    /// machine was off never counts, so waits measured in it can't be shortened by a reboot.
    public private(set) var observed: TimeInterval = 0
    public private(set) var boot: String?
    /// Trusted time when the wall clock last moved away beyond `tamperThreshold`; `nil` while it agrees.
    public private(set) var tamperedSince: Date?
    /// Downtime of reboots since the last confirmation, oldest first; empty while time is confirmed.
    public private(set) var holds: [RebootHold] = []

    /// At most this many holds are kept. Holds normally go only when they expire (`RebootHold.lifetime`);
    /// past this many (hundreds of reboots within a week), the second oldest goes, so the oldest, which
    /// holds across the most downtime, always stays.
    public static let maxHolds = 256

    enum CodingKeys: String, CodingKey {
        case trusted, wall, monotonic, observed, boot, tamperedSince, holds
    }

    /// Reads a saved clock; one saved before holds existed has none.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trusted = try c.decode(Date.self, forKey: .trusted)
        wall = try c.decode(Date.self, forKey: .wall)
        monotonic = try c.decode(TimeInterval.self, forKey: .monotonic)
        observed = try c.decode(TimeInterval.self, forKey: .observed)
        boot = try c.decodeIfPresent(String.self, forKey: .boot)
        tamperedSince = try c.decodeIfPresent(Date.self, forKey: .tamperedSince)
        holds = try c.decodeIfPresent([RebootHold].self, forKey: .holds) ?? []
    }

    /// Starts from `reading`, or continues `saved` (the clock as the daemon last stored it).
    public init(_ reading: Reading, saved: TrustedClock? = nil) {
        guard var clock = saved else {
            trusted = reading.wall
            wall = reading.wall
            monotonic = reading.monotonic
            boot = reading.boot
            return
        }
        clock.observe(reading)
        self = clock
    }

    /// The wall clock minus trusted time at the last reading (positive: the clock is ahead).
    public var offset: TimeInterval { wall.timeIntervalSince(trusted) }

    /// Whether the wall clock is ignored because it moved away from trusted time.
    public var isTampered: Bool { tamperedSince != nil }

    /// Takes a reading and returns the trusted time for it.
    @discardableResult
    public mutating func observe(_ reading: Reading) -> Date {
        if reading.boot != boot || reading.monotonic < monotonic {
            // A new boot: the clock has kept its offset while the machine was off, at best. Never earlier
            // than the last trusted time.
            let before = trusted
            trusted = max(reading.wall.addingTimeInterval(-offset), trusted)
            // The downtime may be a clock set forward: hold what was in force until it is confirmed.
            let gap = trusted.timeIntervalSince(before)
            if gap > 0 {
                for i in holds.indices { holds[i].skipped += gap }
                holds.append(RebootHold(since: before, skipped: gap))
                if holds.count > Self.maxHolds { holds.removeSubrange(1...(holds.count - Self.maxHolds)) }
            }
        } else {
            let elapsed = reading.monotonic - monotonic
            let expected = trusted.addingTimeInterval(elapsed)
            let drift = reading.wall.timeIntervalSince(expected)
            // Only while the clocks agree: a clock set away from trusted time never changes its pace.
            let step = abs(drift) <= Self.tamperThreshold ? Self.slewRate * elapsed : 0
            trusted = expected.addingTimeInterval(min(max(drift, -step), step))
            observed += elapsed
        }
        wall = reading.wall
        monotonic = reading.monotonic
        boot = reading.boot
        holds.removeAll { trusted.timeIntervalSince($0.since) - $0.skipped > RebootHold.lifetime }
        updateTamper()
        return trusted
    }

    /// Checks trusted time against `network` (a trusted source's time at `reading`) while holds wait for it.
    /// Network time within `tamperThreshold` of trusted time, or ahead of it, confirms the downtime. Network
    /// time behind it means the clock was set forward while the machine was off: trusted time goes back to
    /// it, but never below the oldest hold's held time (its shutdown plus all the time seen since, which
    /// leaves out every unconfirmed downtime). Either way the holds go. Returns how far trusted time went
    /// back (0 when it didn't).
    @discardableResult
    public mutating func confirm(network: Date, at reading: Reading) -> TimeInterval {
        observe(reading)
        guard let oldest = holds.first else { return 0 }
        let before = trusted
        if network < trusted.addingTimeInterval(-Self.tamperThreshold) {
            trusted = max(network, trusted.addingTimeInterval(-oldest.skipped))
        }
        holds = []
        updateTamper()
        return before.timeIntervalSince(trusted)
    }

    private mutating func updateTamper() {
        if abs(offset) > Self.tamperThreshold {
            if tamperedSince == nil { tamperedSince = trusted }
        } else {
            tamperedSince = nil
        }
    }

    /// What `status` shows while the clock is ignored; `nil` while it is trusted.
    public var tamper: ClockTamper? {
        tamperedSince.map { ClockTamper(offset: offset, since: $0) }
    }
}

/// The system clock disagrees with the daemon's trusted time, so the daemon ignores it.
public struct ClockTamper: Codable, Hashable, Sendable {
    /// The system clock minus trusted time (positive: set ahead).
    public var offset: TimeInterval
    /// Trusted time when the disagreement was first seen.
    public var since: Date

    public init(offset: TimeInterval, since: Date) {
        self.offset = offset
        self.since = since
    }

    /// One line for `cornctl status` and the daemon log.
    public var summary: String {
        let direction = offset > 0 ? "ahead of" : "behind"
        return "the system clock is \(Self.duration(abs(offset))) \(direction) the time the daemon trusts; "
            + "blocks, locks and allowances keep running on trusted time"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 120 { return "\(s) s" }
        if s < 7200 { return "\(s / 60) min" }
        if s < 172_800 { return "\(s / 3600) h \(s % 3600 / 60) min" }
        return "\(s / 86400) days"
    }
}

/// The daemon's trusted time as a client follows it: one reading of it carried forward by the client's own
/// monotonic clock, so the client's wall clock plays no part.
public struct TimeAnchor: Hashable, Sendable {
    /// The daemon's trusted time when it was read.
    public var time: Date
    /// The client's monotonic clock then.
    public var monotonic: TimeInterval

    public init(time: Date, monotonic: TimeInterval) {
        self.time = time
        self.monotonic = monotonic
    }

    /// How long a reading is used before it is read again, in the client's monotonic time (which counts
    /// sleep, so the first use after a wake reads it again).
    public static let refresh: TimeInterval = 30

    /// Whether the reading should be taken again before it is used at `monotonic`.
    public func isStale(monotonic now: TimeInterval) -> Bool {
        now < monotonic || now - monotonic >= Self.refresh
    }

    /// The daemon's trusted time at `monotonic` (a monotonic clock that went back, a new boot, keeps `time`).
    public func now(monotonic now: TimeInterval) -> Date {
        time.addingTimeInterval(max(0, now - monotonic))
    }
}
