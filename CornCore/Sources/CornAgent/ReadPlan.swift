import CornCore
import Foundation

/// When the agent reads its browsers, so an idle agent costs next to nothing: at once after something changed
/// (a compositor event, a new policy or a block starting or ending, `changed`), else every `safetyInterval`
/// seconds as a safety poll. Between those, only a browser whose last read wasn't answered is read every tick (so
/// `TierTracker` decides as fast as before), and the focused browser every `frontInterval` seconds while a web
/// allowance counts and the user is there (so the meter's front tab never goes stale, `FrontTabRecord.maxAge`).
public struct ReadPlan: Sendable {
    public static let safetyInterval: TimeInterval = 5
    public static let frontInterval: TimeInterval = 2

    /// One browser as the plan needs it.
    public struct Browser: Sendable {
        public var answered: Bool
        public var lastRead: Date
        public init(answered: Bool, lastRead: Date) {
            self.answered = answered
            self.lastRead = lastRead
        }
    }

    private var lastAll = Date.distantPast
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

    /// The browsers to read at this tick: `all` when every one is due, else the pids in `some`.
    public mutating func due(at now: Date, policy: EffectivePolicy, browsers: [Int32: Browser], front: Int32?, away: Bool)
        -> (all: Bool, some: Set<Int32>) {
        let print = Self.fingerprint(policy)
        if print != fingerprint || abs(now.timeIntervalSince(lastAll)) >= Self.safetyInterval {
            fingerprint = print
            lastAll = now
            return (true, [])
        }
        var some = Set(browsers.filter { !$0.value.answered }.keys)
        if let front, let b = browsers[front], !away, Self.meteringWeb(policy), now.timeIntervalSince(b.lastRead) >= Self.frontInterval {
            some.insert(front)
        }
        return (false, some)
    }
}
