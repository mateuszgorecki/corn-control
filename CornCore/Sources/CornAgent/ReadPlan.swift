import CornCore
import Foundation

/// When the agent reads its browsers, so an idle agent costs next to nothing: at once after something changed
/// (a compositor event, a new policy or a block starting or ending, `changed`), else every `safetyInterval`
/// seconds as a safety poll. Between those, only a browser whose last read wasn't answered is read every tick (so
/// `TierTracker` decides as fast as before; one whose bus went twice in a row waits for the next poll), and the
/// focused browser every `frontInterval` seconds while a web allowance counts and the user is there (so the
/// meter's front tab never goes stale, `FrontTabRecord.maxAge`). The processes (and through them the `.desktop`
/// entries, `BrowserScanner`) are looked at again with the policy and every `safetyInterval` seconds whatever events
/// come: title and focus events move the reads, not that.
public struct ReadPlan: Sendable {
    public static let safetyInterval: TimeInterval = 5
    public static let frontInterval: TimeInterval = 2

    /// One browser as the plan needs it.
    public struct Browser: Sendable {
        public var answered: Bool
        public var lastRead: Date
        /// Reads in a row that ended because the browser's bus connection went (no outcome, `BrowserScan`).
        public var gone: Int
        public init(answered: Bool, lastRead: Date, gone: Int = 0) {
            self.answered = answered
            self.lastRead = lastRead
            self.gone = gone
        }
    }

    /// What is due at a tick.
    public struct Due: Equatable, Sendable {
        /// Every browser is read.
        public var all: Bool
        /// The processes are looked at again first.
        public var processes: Bool
        /// Else these browsers are read.
        public var some: Set<Int32>
    }

    private var lastAll = Date.distantPast
    private var lastProcesses = Date.distantPast
    private var fingerprint: Int?

    public init() {}

    /// What the policy's enforcement depends on (not the allowance left, which changes every second).
    public static func fingerprint(_ policy: EffectivePolicy) -> Int {
        var h = Hasher()
        for a in policy.active {
            h.combine(a.block)
            h.combine(a.isBlocking)
        }
        h.combine(policy.configuration.notBrowsers)
        return h.finalize()
    }

    /// Whether a web allowance counts now: a block meters its allowance and has web rules.
    public static func meteringWeb(_ policy: EffectivePolicy) -> Bool {
        policy.active.contains { a in
            if case .metering = a.state { !a.block.web.isEmpty } else { false }
        }
    }

    /// Every browser is read now (an event came): the safety poll starts over.
    public mutating func readAll(at now: Date) { lastAll = now }

    /// What to do at this tick: whether to look at the processes, and to read every browser or the pids in `some`.
    public mutating func due(at now: Date, policy: EffectivePolicy, browsers: [Int32: Browser], front: Int32?, away: Bool) -> Due {
        let print = Self.fingerprint(policy)
        let changed = print != fingerprint
        fingerprint = print
        // Events postpone the reads (they read everything), never the look at the processes.
        let processes = changed || abs(now.timeIntervalSince(lastProcesses)) >= Self.safetyInterval
        if processes { lastProcesses = now }
        if changed || abs(now.timeIntervalSince(lastAll)) >= Self.safetyInterval {
            lastAll = now
            return Due(all: true, processes: processes, some: [])
        }
        var some = Set(browsers.filter { !$0.value.answered && $0.value.gone < 2 }.keys)
        if let front, let b = browsers[front], !away, Self.meteringWeb(policy), now.timeIntervalSince(b.lastRead) >= Self.frontInterval {
            some.insert(front)
        }
        return Due(all: false, processes: processes, some: some)
    }
}
